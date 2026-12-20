-- distribute: one job that spreads one item over the character's own
-- buildings matching a name or type in an area (#58). The plan (targets,
-- shares, shortfall) is computed from the character's MAIN inventory when the
-- job starts; the character then walks nearest-next from target to target
-- with the shared approach logic (walking, reach), rechecks each target right
-- before inserting, re-splits what is still undelivered over the targets not
-- yet visited, and ends with one report: what went where, what was skipped
-- and why, and what was missing.
--
-- M.plan(params) is the same planning as plain data (the plan_distribution
-- query): the MCP server shows it before queueing and refuses up front. With
-- earlier jobs pending it only previews (the job re-plans at start).
local companion = require("scripts.companion")
local compat = require("scripts.compat")
local vision = require("scripts.vision")
local items = require("scripts.items")
local approach = require("scripts.actions.approach")

local M = {}

M.MAX_TARGETS = 100      -- more matching buildings than this: refused
M.MAX_RADIUS = 100       -- tiles, circle area (any radius above 0)
M.MAX_SIDE = 200         -- tiles, rectangle area
M.MAX_AMOUNT = 10000     -- count / fill_to
M.APPROACH_ATTEMPTS = 2  -- walks to one target before it is skipped as unreachable
-- Ticks one target's approach may take in all (a moving target restarts the
-- walker every tick, so the walker's own deadline can't end it): this base
-- plus four times the straight walk from where the approach began.
M.APPROACH_BASE_TICKS = 60 * 60
local RUN_TILES_PER_TICK = 0.15

-- skip reasons, in report order ("occupied" carries the item: "occupied (wood)")
local REASONS = { "wrong fuel category", "does not accept", "full", "occupied", "already at fill_to", "gone",
  "not ours", "unreachable", "out of items" }
local RANK = {}
for i, r in ipairs(REASONS) do RANK[r] = i end

local function dist_sq(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

local function pos_text(p) return string.format("(%.1f, %.1f)", p.x, p.y) end

local function whole(v, max)
  return type(v) == "number" and v >= 1 and v <= max and v == math.floor(v)
end

-- The character's main inventory: the only one items are handed out from
-- (never the gun's ammo, the armor or the trash slots).
local function main_inv(c)
  local ok, inv = pcall(function() return c.get_main_inventory() end)
  return ok and inv or nil
end

local function held_count(c, key)
  local inv = main_inv(c)
  if not inv then return 0 end
  local ok, n = pcall(items.count, inv, key)
  return ok and n or 0
end

-- ------------------------------------------------------------ validation

local function validate(p, c)
  if type(p) ~= "table" then error("distribute needs parameters") end
  if type(p.item) ~= "string" or p.item == "" then error("distribute needs item = \"item-name\"") end
  local name, quality = items.parse(p.item)
  if not prototypes.item[name] then error("no item called '" .. name .. "'") end
  if not prototypes.quality[quality] then error("no quality called '" .. quality .. "'") end

  local by_name, by_type = p.entity_name ~= nil, p.entity_type ~= nil
  if by_name == by_type then
    error("give exactly one building filter: entity_name or entity_type")
  end
  if by_name and (type(p.entity_name) ~= "string" or not prototypes.entity[p.entity_name]) then
    error("no entity called '" .. tostring(p.entity_name) .. "'")
  end
  if by_type and (type(p.entity_type) ~= "string" or p.entity_type == "") then
    error("entity_type must be an entity type name, e.g. \"furnace\"")
  end

  if (p.count == nil) == (p.fill_to == nil) then
    error("give exactly one of count or fill_to")
  end
  if p.count ~= nil and not whole(p.count, M.MAX_AMOUNT) then
    error(string.format("count must be a whole number from 1 to %d", M.MAX_AMOUNT))
  end
  if p.fill_to ~= nil and not whole(p.fill_to, M.MAX_AMOUNT) then
    error(string.format("fill_to must be a whole number from 1 to %d", M.MAX_AMOUNT))
  end

  local a = p.area
  if type(a) ~= "table" then
    error("distribute needs an area: {center?, radius} or {x1, y1, x2, y2}")
  end
  local filter = { force = c.force }
  if by_name then filter.name = p.entity_name else filter.type = p.entity_type end
  if a.radius ~= nil and (a.x1 ~= nil or a.y1 ~= nil or a.x2 ~= nil or a.y2 ~= nil) then
    error("give the area as {center?, radius} or as {x1, y1, x2, y2}, not both")
  end
  if a.radius ~= nil then
    if type(a.radius) ~= "number" or a.radius <= 0 or a.radius > M.MAX_RADIUS then
      error(string.format("area radius must be above 0 and at most %d tiles", M.MAX_RADIUS))
    end
    local center = a.center
    if center ~= nil and (type(center.x) ~= "number" or type(center.y) ~= "number") then
      error("area center must be {x, y}")
    end
    center = center or c.position
    filter.position = { x = center.x, y = center.y }
    filter.radius = a.radius
  elseif type(a.x1) == "number" and type(a.y1) == "number" and type(a.x2) == "number" and type(a.y2) == "number" then
    local x1, x2 = math.min(a.x1, a.x2), math.max(a.x1, a.x2)
    local y1, y2 = math.min(a.y1, a.y2), math.max(a.y1, a.y2)
    if x2 - x1 > M.MAX_SIDE or y2 - y1 > M.MAX_SIDE then
      error(string.format("area rectangle side must be at most %d tiles", M.MAX_SIDE))
    end
    filter.area = { { x1, y1 }, { x2, y2 } }
  else
    error("distribute needs an area: {center?, radius} or {x1, y1, x2, y2}")
  end
  return {
    item = p.item, item_name = name, filter = filter, entity_type = p.entity_type,
    label = by_name and p.entity_name or ("building of type " .. p.entity_type),
    count = p.count, fill_to = p.fill_to,
  }
end

-- ----------------------------------------------------------- slot choice

local function same_force(e, c)
  local ok, same = pcall(function() return e.force.name == c.force.name end)
  return ok and same
end

local function inv_at(e, idx_name)
  local idx = defines.inventory[idx_name]
  if not idx then return nil end
  local ok, inv = pcall(function() return e.get_inventory(idx) end)
  return ok and inv or nil
end

-- Where a player would put the item, per entity type. Inventory indices are
-- numbers shared between entity kinds (an assembler's inventory 1 is not an
-- ammo slot), so only the type's own inventories are ever read.
local AMMO_INVS = {
  ["ammo-turret"] = { "turret_ammo" },
  ["artillery-turret"] = { "artillery_turret_ammo" },
  ["artillery-wagon"] = { "artillery_wagon_ammo" },
  car = { "car_ammo" },
  ["spider-vehicle"] = { "spider_ammo" },
}
local CRAFTERS = { furnace = true, ["assembling-machine"] = true, ["rocket-silo"] = true }
local INPUT_INVS = {
  lab = { "lab_input" },
  container = { "chest" },
  ["logistic-container"] = { "chest" },
  car = { "car_trunk" },
  ["cargo-wagon"] = { "cargo_wagon" },
  ["spider-vehicle"] = { "spider_trunk" },
}

-- The inventories of e (its type's own) that may take a non-fuel item.
local function other_inventories(e, is_ammo)
  local etype
  pcall(function() etype = e.type end)
  local out = {}
  if is_ammo then
    for _, n in ipairs(AMMO_INVS[etype] or {}) do out[#out + 1] = inv_at(e, n) end
  end
  if CRAFTERS[etype] then
    out[#out + 1] = compat.crafter_input(e) -- 2.1 crafter_input, 2.0 furnace_source / assembling_machine_input
  end
  for _, n in ipairs(INPUT_INVS[etype] or {}) do out[#out + 1] = inv_at(e, n) end
  return out
end

local function can_take(inv, key)
  local ok, yes = pcall(function() return inv.can_insert(items.spec(key, 1)) end)
  return ok and yes == true
end

-- Why an inventory that could hold the item refuses it right now: "full"
-- (holds the item, no room), "occupied (<item>)" (its slots hold something
-- else) or "does not accept".
local function why_not(inv, key)
  local ok, reason = pcall(function()
    if items.count(inv, key) > 0 then return "full" end
    if not inv.is_empty() and inv.count_empty_stacks() == 0 then
      local other
      pcall(function()
        for k in pairs(items.inventory_map(inv)) do
          if not other or k < other then other = k end
        end
      end)
      return other and ("occupied (" .. other .. ")") or "full"
    end
    return "does not accept"
  end)
  return ok and reason or "does not accept"
end

-- The inventory of e that takes the item, read fresh every time (never a
-- cached verdict): the fuel slot for a fuel the building burns, the ammo slot
-- of a turret, else the building's input. Returns inv, or nil, a reason and
-- (when "full") the full slot.
local function select_slot(e, key, item_name)
  local proto = prototypes.item[item_name]
  local is_fuel, is_ammo = false, false
  pcall(function() is_fuel = (proto.fuel_value or 0) > 0 end)
  pcall(function() is_ammo = proto.type == "ammo" end)

  local wrong_fuel, refused, full_inv = false, nil, nil
  if is_fuel then
    local ok, burner = pcall(function() return e.burner end)
    if ok and burner then
      local cats
      pcall(function() cats = burner.fuel_categories end)
      if cats and compat.burner_accepts(cats, proto) then
        local inv
        pcall(function() inv = e.get_fuel_inventory() end)
        if not inv then pcall(function() inv = burner.inventory end) end
        if inv then
          if can_take(inv, key) then return inv end
          refused = why_not(inv, key)
          if refused == "full" then full_inv = inv end
        end
      else
        wrong_fuel = true -- unreadable categories count as not burnable (fail safe)
      end
    end
  end
  for _, inv in ipairs(other_inventories(e, is_ammo)) do
    if can_take(inv, key) then return inv end
    local why = why_not(inv, key)
    if why == "full" and not full_inv then full_inv = inv end
    refused = refused or why
  end
  -- the third value: the slot that holds the item but has no room (it may
  -- already meet fill_to)
  if refused and refused ~= "does not accept" then return nil, refused, full_inv end
  if wrong_fuel then return nil, "wrong fuel category" end
  return nil, refused or "does not accept"
end

-- One target, read now: its slot and what it holds, or nil and a reason.
-- With fill_to, a slot that already holds enough is "already at fill_to"
-- even when it has no room left.
local function check_slot(e, key, item_name, fill_to)
  local inv, reason, full_inv = select_slot(e, key, item_name)
  local slot = inv or full_inv
  if fill_to and slot then
    local ok, h = pcall(items.count, slot, key)
    if not ok then return nil, "does not accept" end
    if h >= fill_to then return nil, "already at fill_to", h end
    if inv then return inv, nil, h end
    return nil, reason
  end
  if not inv then return nil, reason end
  local ok, h = pcall(items.count, inv, key)
  if not ok then return nil, "does not accept" end
  return inv, nil, h
end

-- ---------------------------------------------------------------- planning

-- One tie-break everywhere: the target holding the least first, then
-- visiting order.
local function least_first(a, b)
  if a.holds ~= b.holds then return a.holds < b.holds end
  return a.order < b.order
end

-- n split evenly over list (field `f`); the remainder one by one to the
-- least-filled.
local function split_even(list, n, f)
  if #list == 0 then return end
  local base = math.floor(n / #list)
  local rem = n - base * #list
  for _, t in ipairs(list) do t[f] = base end
  local by_least = {}
  for i, t in ipairs(list) do by_least[i] = t end
  table.sort(by_least, least_first)
  for i = 1, rem do by_least[i][f] = by_least[i][f] + 1 end
end

-- fill_to with too little: equal portions capped by each one's allocation
-- cap (`cap`: what it can take now; its reported need `want` is kept apart),
-- what is left over goes round again; the last pieces to the least-filled.
local function split_capped(list, n)
  for _, t in ipairs(list) do t.share = 0 end
  local open = {}
  for _, t in ipairs(list) do if t.cap > 0 then open[#open + 1] = t end end
  local left = n
  while left > 0 and #open > 0 do
    local per = math.floor(left / #open)
    if per == 0 then
      table.sort(open, least_first)
      for i = 1, left do open[i].share = open[i].share + 1 end
      left = 0
    else
      local still = {}
      for _, t in ipairs(open) do
        local give = math.min(per, t.cap - t.share)
        t.share = t.share + give
        left = left - give
        if t.share < t.cap then still[#still + 1] = t end
      end
      open = still
    end
  end
end

-- One skip record shape for the plan and the job.
local function skip_record(reason, name, pos)
  return { reason = reason, name = name, position = { x = pos.x, y = pos.y } }
end

-- Skips grouped by reason in REASONS order: { {reason, list of "name (x, y)"}, ... }
local function group_skips(skipped)
  local by, order = {}, {}
  for _, s in ipairs(skipped) do
    if not by[s.reason] then
      by[s.reason] = {}
      order[#order + 1] = s.reason
    end
    table.insert(by[s.reason], s.name .. " " .. pos_text(s.position))
  end
  local function rank(r) return RANK[r] or RANK[(r:match("^(%a+) %(") or "")] or #REASONS + 1 end
  table.sort(order, function(a, b)
    if rank(a) ~= rank(b) then return rank(a) < rank(b) end
    return a < b
  end)
  local out = {}
  for _, r in ipairs(order) do out[#out + 1] = { reason = r, entries = by[r] } end
  return out
end

local function groups_text(skipped, with_entries)
  local parts = {}
  for _, g in ipairs(group_skips(skipped)) do
    parts[#parts + 1] = with_entries and string.format("%s (%d): %s", g.reason, #g.entries, table.concat(g.entries, ", "))
      or g.reason
  end
  return parts
end

-- Shared by the plan query and the job. Errors are refusals; `soft` turns
-- the inventory-bound ones into `issues` (held: nothing held now; accepts:
-- no target takes the item now).
local function make_plan(c, p, soft)
  soft = soft or {}
  local v = validate(p, c)
  local ok, found = pcall(c.surface.find_entities_filtered, v.filter)
  if not ok then
    local msg = tostring(found):gsub("^__[%w%-_]+__/[%w%-_/%.]+:%d+: ", "")
    if v.entity_type and msg:lower():find("type", 1, true) and msg:find(v.entity_type, 1, true) then
      error("no entity type called '" .. v.entity_type .. "'")
    end
    error("couldn't search the area: " .. msg)
  end
  found = vision.filter_known(found, c.surface, c.force)
  local mine = {}
  for _, e in ipairs(found) do
    -- the filter asked for our force; checked again on every entity
    if e.valid and e ~= c and same_force(e, c) then mine[#mine + 1] = e end
  end
  if #mine == 0 then
    error(string.format("no %s of your force on explored ground in that area", v.label))
  end
  if #mine > M.MAX_TARGETS then
    error(string.format("%d matching %s in that area; distribute takes at most %d per call — use a smaller area",
      #mine, v.label, M.MAX_TARGETS))
  end
  local issues = {}
  local held = held_count(c, v.item)
  if held <= 0 then
    local msg = "you hold no " .. v.item .. " (main inventory)"
    if not soft.held then error(msg) end
    issues[#issues + 1] = msg
  end

  -- classify first: only accepting targets take part in the route
  local accepting, skipped, at_level = {}, {}, false
  for _, e in ipairs(mine) do
    local pos = { x = e.position.x, y = e.position.y }
    local inv, reason, h = check_slot(e, v.item, v.item_name, v.fill_to)
    if inv then
      accepting[#accepting + 1] = { entity = e, name = e.name, position = pos, holds = h }
    else
      skipped[#skipped + 1] = skip_record(reason, e.name, pos)
      if reason == "already at fill_to" then at_level = true end
    end
  end

  -- nearest-next visiting order over the accepting targets
  local targets, from = {}, c.position
  while #accepting > 0 do
    local bi, bd = 1, math.huge
    for i, t in ipairs(accepting) do
      local d = dist_sq(from, t.position)
      if d < bd then bi, bd = i, d end
    end
    local t = table.remove(accepting, bi)
    t.order = #targets + 1
    targets[#targets + 1] = t
    from = t.position
  end
  local matched = #mine
  if #targets == 0 and not at_level then
    local msg = string.format("none of the %d matching %s accepts %s (%s)", matched, v.label, v.item,
      table.concat(groups_text(skipped, false), ", "))
    if not soft.accepts then error(msg) end
    issues[#issues + 1] = msg
  end

  local requested
  if v.count then
    requested = v.count
    split_even(targets, v.count, "want")
    split_even(targets, math.min(v.count, held), "share")
  else
    requested = 0
    for _, t in ipairs(targets) do
      t.want = v.fill_to - t.holds
      t.cap = t.want
      requested = requested + t.want
    end
    if requested <= held then
      for _, t in ipairs(targets) do t.share = t.want end
    else
      split_capped(targets, held)
    end
  end
  local planned = 0
  for _, t in ipairs(targets) do
    t.planned = t.share
    planned = planned + t.share
  end
  return {
    item = v.item, item_name = v.item_name, label = v.label, count = v.count, fill_to = v.fill_to,
    held = held, requested = requested, planned = planned, matched = matched,
    targets = targets, skipped = skipped, issues = issues,
  }
end

-- Earlier jobs in this character's lane (the plan then only previews).
local function jobs_pending()
  local ok, busy = pcall(function()
    local l = storage.tasks.by_companion[companion.context()]
    return l ~= nil and (l.active ~= nil or #l.queue > 0)
  end)
  return ok and busy == true
end

-- The plan as plain data (no entities): the plan_distribution query.
-- `replace` = the queue is about to be dropped, so nothing is pending.
function M.plan(params)
  local c = companion.require_companion()
  params = params or {}
  local preview = jobs_pending() and not params.replace
  local plan = make_plan(c, params, preview and { held = true, accepts = true } or nil)
  local out = {
    item = plan.item, label = plan.label, count = plan.count, fill_to = plan.fill_to,
    held = plan.held, requested = plan.requested, planned = plan.planned,
    shortfall = plan.requested - plan.planned, matched = plan.matched, targets = {}, skipped = {},
    preview = preview or nil, issues = (#plan.issues > 0) and plan.issues or nil,
  }
  for i, t in ipairs(plan.targets) do
    out.targets[i] = { name = t.name, x = t.position.x, y = t.position.y, holds = t.holds, want = t.want,
      share = t.share }
  end
  for i, s in ipairs(plan.skipped) do
    out.skipped[i] = { reason = s.reason, name = s.name, x = s.position.x, y = s.position.y }
  end
  return out
end

-- ---------------------------------------------------------------- the job

function M.start(task)
  local c = companion.require_companion()
  -- a job that finds no accepting target ends with its report (tick), it
  -- doesn't refuse; nothing held is still refused
  local plan = make_plan(c, task, { accepts = true })
  plan.idx, plan.attempts, plan.inserted = 1, 0, 0
  -- fill_to with too little in hand: visits stay capped at their share
  plan.scarce = plan.fill_to ~= nil and plan.planned < plan.requested
  task._d = plan
end

-- What the target holds and takes right now; nil + reason when not (also
-- "already at fill_to"). Third value: what it holds.
local function recheck(d, t, c)
  local e = t.entity
  if not (e and e.valid) then return nil, "gone" end
  if not same_force(e, c) then return nil, "not ours" end
  -- moved to another surface (a teleported car): out of reach for good
  local ok_s, same_surface = pcall(function() return e.surface.index == c.surface.index end)
  if not (ok_s and same_surface) then return nil, "gone" end
  -- the live position (wagons and cars move); reports name it too
  local ok, pos = pcall(function() return { x = e.position.x, y = e.position.y } end)
  if not ok then return nil, "gone" end
  t.position = pos
  return check_slot(e, d.item, d.item_name, d.fill_to)
end

-- Re-split what is still undelivered over the targets not yet visited
-- (count mode, and fill_to when short), with the same tie-break. A short
-- fill_to reads each one's live deficit first; one that can't be read or
-- needs nothing gets no share (its visit then names the reason).
local function resplit(d, c)
  if not (d.count or d.scarce) then return end
  local rest = {}
  for i = d.idx, #d.targets do rest[#rest + 1] = d.targets[i] end
  local left = math.max(d.planned - d.inserted, 0)
  if d.count then
    split_even(rest, left, "share")
  else
    for _, t in ipairs(rest) do
      local inv, reason, h = recheck(d, t, c)
      if inv then
        t.cap = math.max(d.fill_to - h, 0)
        t.want = t.cap
      elseif reason == "already at fill_to" then
        t.cap, t.want = 0, 0 -- a live count at fill_to clears its need
      else
        t.cap = 0 -- refused right now: no share, but its unmet need stays reported
      end
    end
    split_capped(rest, left)
  end
end

local function advance(task, d, c)
  d.idx, d.attempts = d.idx + 1, 0
  d.approach_ticks, d.approach_limit = nil, nil
  task._approach = nil
  resplit(d, c)
end

local function report(d, interrupted)
  local requested = d.requested
  local unvisited = 0
  if d.fill_to then
    -- the need as counted at each visit (plan-time need where never visited)
    requested = 0
    for _, t in ipairs(d.targets) do
      requested = requested + t.want
      if not (t.counted or t.got ~= nil) and t.want > 0 then unvisited = unvisited + 1 end
    end
  end
  local short = requested - d.inserted
  local served, no_share = 0, 0
  local done, less = {}, {}
  for _, t in ipairs(d.targets) do
    local got = t.got or 0
    if got > 0 then
      served = served + 1
      done[#done + 1] = string.format("%s %s %d", t.name, pos_text(t.position), got)
    end
    if t.no_share then no_share = no_share + 1 end
    -- below its planned share (only targets that were served; skips are named
    -- under Skipped; a fill_to target that reached fill_to isn't below)
    if t.got and got < t.planned and not (d.fill_to and t.after and t.after >= d.fill_to) then
      less[#less + 1] = string.format("%s %s got %d of %d", t.name, pos_text(t.position), got, t.planned)
    end
  end
  local parts = {}
  local asked = d.fill_to and string.format("missing up to fill_to %d (counted at each visit%s)", d.fill_to,
    unvisited > 0 and string.format("; %d target(s) not visited%s: their need is an estimate from the plan",
      unvisited, interrupted and " yet" or "") or "")
    or "requested"
  local head = string.format("inserted %d of %d %s %s into %d of %d %s target(s); you held %d at the start",
    d.inserted, requested, d.item, asked, served, d.matched, d.label, d.held)
  parts[1] = ((short > 0) and "PARTIAL: " or "") .. head
  if #done > 0 then parts[#parts + 1] = "Inserted: " .. table.concat(done, "; ") end
  if no_share > 0 then parts[#parts + 1] = string.format("%d target(s) got no share (count < targets)", no_share) end
  if #d.skipped > 0 then parts[#parts + 1] = "Skipped: " .. table.concat(groups_text(d.skipped, true), "; ") end
  if short > 0 then
    local why = {}
    if d.held < requested then why[#why + 1] = string.format("you held only %d", d.held) end
    -- what could have gone out (what was asked, at most what I held) but didn't
    local left = math.min(requested, d.held) - d.inserted
    if left > 0 then why[#why + 1] = string.format("%d not delivered", left) end
    parts[#parts + 1] = string.format("Short by %d", short) .. (#why > 0 and (": " .. table.concat(why, "; ")) or "")
  end
  if #less > 0 then parts[#parts + 1] = "Got less than planned: " .. table.concat(less, "; ") end
  local detail = table.concat(parts, ". ")
  -- failed when nothing went in although something was needed (not merely
  -- every target already at fill_to)
  local needed = requested > 0
  for _, s in ipairs(d.skipped) do if s.reason ~= "already at fill_to" then needed = true end end
  if d.inserted == 0 and needed then return { status = "failed", detail = detail } end
  return { status = "done", detail = detail }
end

-- What went out so far, for a job ended from outside its tick (the
-- step-out guard); reads only. nil while nothing went in.
function M.progress(task)
  local d = task._d
  if d and d.inserted > 0 then return report(d, true).detail end
  return nil
end

local function skip(d, t, reason)
  d.skipped[#d.skipped + 1] = skip_record(reason, t.name, t.position)
end

function M.tick(task)
  local d = task._d
  local c = companion.get()
  if not c then
    -- still say what moved before the character was lost
    local detail = "the companion character is gone"
    if d and d.inserted > 0 then detail = detail .. "; " .. report(d).detail end
    return { status = "failed", detail = detail }
  end

  -- at most MAX_TARGETS cheap skips per tick, then one walk step or insert
  while d.idx <= #d.targets do
    local t = d.targets[d.idx]
    local inv, reason = recheck(d, t, c)
    if reason == "already at fill_to" then t.want = 0 end
    -- short fill_to: a share re-split to 0 earlier (full then) is refreshed
    -- from live deficits before it could be refused
    if inv and d.scarce and t.share <= 0 then resplit(d, c) end
    if inv and t.share <= 0 and d.count and t.want <= 0 then
      -- count < targets: this one never had a share; no walk, no skip
      t.no_share = true
      advance(task, d, c)
    else
      if inv and (t.share <= 0 or held_count(c, d.item) <= 0) then inv, reason = nil, "out of items" end
      if not inv then
        skip(d, t, reason)
        advance(task, d, c)
      else
        -- one bound per target over all its approaches: a target that keeps
        -- moving restarts the walker (and its deadline) every tick
        if not d.approach_limit then
          d.approach_ticks = 0
          d.approach_limit = M.APPROACH_BASE_TICKS
            + math.ceil(4 * math.sqrt(dist_sq(c.position, t.position)) / RUN_TILES_PER_TICK)
        end
        d.approach_ticks = d.approach_ticks + 1
        if d.approach_ticks > d.approach_limit then
          skip(d, t, "unreachable")
          advance(task, d, c)
          return nil
        end
        local reached = approach.ensure(task, c, t.position, c.reach_distance)
        if type(reached) == "table" then
          task._approach = nil
          d.attempts = d.attempts + 1
          if d.attempts >= M.APPROACH_ATTEMPTS then
            skip(d, t, "unreachable")
            advance(task, d, c)
          end
          return nil
        end
        if reached ~= "ok" then return nil end

        -- in reach: check again right now, then insert what the game takes
        local h
        inv, reason, h = recheck(d, t, c)
        t.counted = true
        if reason == "already at fill_to" then t.want = 0 end
        local n = t.share
        if inv and d.fill_to then
          -- what it misses right now (inserters and burning change it meanwhile)
          local need = d.fill_to - h
          t.want = math.max(need, 0)
          n = d.scarce and math.min(n, need) or need
        end
        local main = main_inv(c)
        local have = held_count(c, d.item)
        if inv and (not main or have <= 0) then inv, reason = nil, "out of items" end
        if not inv then
          skip(d, t, reason)
        else
          n = math.min(n, have)
          local put = 0
          if n > 0 then put = items.move(main, inv, d.item, n) end -- main inventory only, stack by stack
          t.got = put
          d.inserted = d.inserted + put
          pcall(function() t.after = items.count(inv, d.item) end)
          if put == 0 and n > 0 then skip(d, t, why_not(inv, d.item)) end
        end
        advance(task, d, c)
        return nil
      end
    end
  end
  return report(d)
end

return M
