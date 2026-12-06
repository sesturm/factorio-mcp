-- distribute: one job that spreads one item over the character's own
-- buildings matching a name or type in an area (#58). The plan (targets,
-- shares, shortfall) is computed from the character's inventory when the job
-- starts; the character then walks nearest-next from target to target with
-- the shared approach logic (walking, reach), rechecks each target right
-- before inserting, and ends with one report: what went where, what was
-- skipped and why, and what was missing.
--
-- M.plan(params) is the same planning as plain data (the plan_distribution
-- query): the MCP server shows it before queueing and refuses up front.
local companion = require("scripts.companion")
local compat = require("scripts.compat")
local vision = require("scripts.vision")
local items = require("scripts.items")
local approach = require("scripts.actions.approach")

local M = {}

M.MAX_TARGETS = 100      -- more matching buildings than this: refused
M.MAX_RADIUS = 100       -- tiles, circle area
M.MAX_SIDE = 200         -- tiles, rectangle area
M.APPROACH_ATTEMPTS = 2  -- walks to one target before it is skipped as unreachable

-- skip reasons, in report order
local REASONS = { "wrong fuel category", "does not accept", "full", "already at fill_to", "gone", "not ours",
  "unreachable", "out of items" }

local function dist_sq(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

local function pos_text(p) return string.format("(%.1f, %.1f)", p.x, p.y) end

local function whole(v)
  return type(v) == "number" and v >= 1 and v == math.floor(v)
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
  if p.count ~= nil and not whole(p.count) then error("count must be a whole number >= 1") end
  if p.fill_to ~= nil and not whole(p.fill_to) then error("fill_to must be a whole number >= 1") end

  local a = p.area
  if type(a) ~= "table" then
    error("distribute needs an area: {center?, radius} or {x1, y1, x2, y2}")
  end
  local filter = { force = c.force }
  if by_name then filter.name = p.entity_name else filter.type = p.entity_type end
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
    item = p.item, item_name = name, filter = filter,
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

-- Why an inventory that could hold the item refuses it right now.
local function why_not(inv, key)
  local ok, reason = pcall(function()
    if items.count(inv, key) > 0 then return "full" end
    if not inv.is_empty() and inv.count_empty_stacks() == 0 then return "full" end
    return "does not accept"
  end)
  return ok and reason or "does not accept"
end

-- The inventory of e that takes the item, read fresh every time (never a
-- cached verdict): the fuel slot for a fuel the building burns, the ammo slot
-- of a turret, else the building's input. Returns inv, or nil and a reason.
local function select_slot(e, key, item_name)
  local proto = prototypes.item[item_name]
  local is_fuel, is_ammo = false, false
  pcall(function() is_fuel = (proto.fuel_value or 0) > 0 end)
  pcall(function() is_ammo = proto.type == "ammo" end)

  local wrong_fuel, refused = false, nil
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
        end
      else
        wrong_fuel = true -- unreadable categories count as not burnable (fail safe)
      end
    end
  end
  for _, inv in ipairs(other_inventories(e, is_ammo)) do
    if can_take(inv, key) then return inv end
    refused = refused or why_not(inv, key)
  end
  if refused == "full" then return nil, "full" end
  if wrong_fuel then return nil, "wrong fuel category" end
  return nil, refused or "does not accept"
end

-- ---------------------------------------------------------------- planning

-- n split evenly over list (in place: field `f`); the remainder one by one to
-- the entries holding the least (ties: visiting order).
local function split_even(list, n, f)
  if #list == 0 then return end
  local base = math.floor(n / #list)
  local rem = n - base * #list
  for _, t in ipairs(list) do t[f] = base end
  local by_least = {}
  for i, t in ipairs(list) do by_least[i] = t end
  table.sort(by_least, function(a, b)
    if a.holds ~= b.holds then return a.holds < b.holds end
    return a.order < b.order
  end)
  for i = 1, rem do by_least[i][f] = by_least[i][f] + 1 end
end

-- fill_to with too little: equal portions capped by each one's need, what is
-- left over goes round again; the last pieces to the least-filled.
local function split_capped(list, n)
  for _, t in ipairs(list) do t.share = 0 end
  local open = {}
  for _, t in ipairs(list) do if t.want > 0 then open[#open + 1] = t end end
  local left = n
  while left > 0 and #open > 0 do
    local per = math.floor(left / #open)
    if per == 0 then
      table.sort(open, function(a, b)
        if a.holds ~= b.holds then return a.holds < b.holds end
        return a.order < b.order
      end)
      for i = 1, left do open[i].share = open[i].share + 1 end
      left = 0
    else
      local still = {}
      for _, t in ipairs(open) do
        local give = math.min(per, t.want - t.share)
        t.share = t.share + give
        left = left - give
        if t.share < t.want then still[#still + 1] = t end
      end
      open = still
    end
  end
end

local function skip_entry(reason, e, pos)
  local name = "?"
  pcall(function() name = e.name end)
  return { reason = reason, name = name, position = { x = pos.x, y = pos.y } }
end

-- Shared by the plan query and the job. Errors are the up-front refusals.
local function make_plan(c, p)
  local v = validate(p, c)
  local ok, found = pcall(c.surface.find_entities_filtered, v.filter)
  if not ok then
    -- the game rejects an unknown entity type in the filter
    error("no entity type called '" .. tostring(p.entity_type or p.entity_name) .. "'")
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
  local held = items.count(c, v.item)
  if held <= 0 then error("you hold no " .. v.item) end

  -- nearest-next visiting order from where the character stands
  local order, left, from = {}, {}, c.position
  for i, e in ipairs(mine) do left[i] = e end
  while #left > 0 do
    local bi, bd = 1, math.huge
    for i, e in ipairs(left) do
      local d = dist_sq(from, e.position)
      if d < bd then bi, bd = i, d end
    end
    local e = table.remove(left, bi)
    order[#order + 1] = e
    from = e.position
  end

  local targets, skipped = {}, {}
  for _, e in ipairs(order) do
    local pos = { x = e.position.x, y = e.position.y }
    local inv, reason = select_slot(e, v.item, v.item_name)
    if not inv then
      skipped[#skipped + 1] = skip_entry(reason, e, pos)
    else
      local h = items.count(inv, v.item)
      if v.fill_to and h >= v.fill_to then
        skipped[#skipped + 1] = skip_entry("already at fill_to", e, pos)
      else
        targets[#targets + 1] = { entity = e, name = e.name, position = pos, holds = h, order = #targets + 1 }
      end
    end
  end
  local at_level = false
  for _, s in ipairs(skipped) do if s.reason == "already at fill_to" then at_level = true end end
  if #targets == 0 and not at_level then
    local groups = {}
    for _, s in ipairs(skipped) do groups[s.reason] = true end
    local why = {}
    for _, r in ipairs(REASONS) do if groups[r] then why[#why + 1] = r end end
    error(string.format("none of the %d matching %s accepts %s (%s)", #order, v.label, v.item,
      table.concat(why, ", ")))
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
      requested = requested + t.want
    end
    if requested <= held then
      for _, t in ipairs(targets) do t.share = t.want end
    else
      split_capped(targets, held)
    end
  end
  local planned = 0
  for _, t in ipairs(targets) do planned = planned + t.share end
  return {
    item = v.item, item_name = v.item_name, label = v.label, count = v.count, fill_to = v.fill_to,
    held = held, requested = requested, planned = planned, matched = #order,
    targets = targets, skipped = skipped,
  }
end

-- The plan as plain data (no entities): the plan_distribution query.
function M.plan(params)
  local c = companion.require_companion()
  local plan = make_plan(c, params or {})
  local out = {
    item = plan.item, label = plan.label, count = plan.count, fill_to = plan.fill_to,
    held = plan.held, requested = plan.requested, planned = plan.planned,
    shortfall = plan.requested - plan.planned, matched = plan.matched, targets = {}, skipped = {},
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
  local plan = make_plan(c, task)
  plan.idx, plan.attempts, plan.inserted = 1, 0, 0
  -- fill_to with enough in hand: each target gets what it misses at the visit
  plan.scarce = plan.planned < plan.requested
  task._d = plan
end

local function skip(d, t, reason)
  d.skipped[#d.skipped + 1] = { reason = reason, name = t.name, position = t.position }
end

local function report(d)
  if d.fill_to then
    -- the need as counted at each visit (plan-time need where never visited)
    d.requested = 0
    for _, t in ipairs(d.targets) do d.requested = d.requested + t.want end
  end
  local short = d.requested - d.inserted
  local served = 0
  local done, less = {}, {}
  for _, t in ipairs(d.targets) do
    local got = t.got or 0
    if got > 0 then
      served = served + 1
      done[#done + 1] = string.format("%s %s %d", t.name, pos_text(t.position), got)
    end
    if got < t.want then
      less[#less + 1] = string.format("%s %s got %d of %d", t.name, pos_text(t.position), got, t.want)
    end
  end
  local parts = {}
  local asked = d.fill_to and string.format("missing up to fill_to %d (counted at each visit)", d.fill_to)
    or "requested"
  local head = string.format("inserted %d of %d %s %s into %d of %d %s target(s); you held %d at the start",
    d.inserted, d.requested, d.item, asked, served, d.matched, d.label, d.held)
  parts[1] = ((short > 0) and "PARTIAL: " or "") .. head
  if #done > 0 then parts[#parts + 1] = "Inserted: " .. table.concat(done, "; ") end
  if #d.skipped > 0 then
    local by = {}
    for _, s in ipairs(d.skipped) do
      by[s.reason] = by[s.reason] or {}
      table.insert(by[s.reason], s.name .. " " .. pos_text(s.position))
    end
    local groups = {}
    for _, r in ipairs(REASONS) do
      if by[r] then groups[#groups + 1] = string.format("%s (%d): %s", r, #by[r], table.concat(by[r], ", ")) end
    end
    parts[#parts + 1] = "Skipped: " .. table.concat(groups, "; ")
  end
  if short > 0 then
    parts[#parts + 1] = string.format("Short by %d", short)
      .. (#less > 0 and (": " .. table.concat(less, "; ")) or "")
  end
  local detail = table.concat(parts, ". ")
  if d.inserted == 0 and d.requested > 0 then return { status = "failed", detail = detail } end
  return { status = "done", detail = detail }
end

-- What the target holds and takes right now; nil + reason when not.
local function recheck(d, t, c)
  local e = t.entity
  if not (e and e.valid) then return nil, "gone" end
  if not same_force(e, c) then return nil, "not ours" end
  return select_slot(e, d.item, d.item_name)
end

function M.tick(task)
  local c = companion.get()
  if not c then return { status = "failed", detail = "the companion character is gone" } end
  local d = task._d

  -- at most MAX_TARGETS cheap skips per tick, then one walk step or insert
  while d.idx <= #d.targets do
    local t = d.targets[d.idx]
    local inv, reason = recheck(d, t, c)
    if inv and d.fill_to and items.count(inv, d.item) >= d.fill_to then
      inv, reason = nil, "already at fill_to"
      t.want = 0
    end
    -- nothing left for it: a share of 0 (held less than targets) or empty hands
    if inv and (t.share <= 0 or items.count(c, d.item) <= 0) then inv, reason = nil, "out of items" end
    if not inv then
      skip(d, t, reason)
      d.idx, d.attempts = d.idx + 1, 0
      task._approach = nil
    else
      local reached = approach.ensure(task, c, t.position, c.reach_distance)
      if type(reached) == "table" then
        task._approach = nil
        d.attempts = d.attempts + 1
        if d.attempts >= M.APPROACH_ATTEMPTS then
          skip(d, t, "unreachable")
          d.idx, d.attempts = d.idx + 1, 0
        end
        return nil
      end
      if reached ~= "ok" then return nil end

      -- in reach: check again right now, then insert what the game takes
      inv, reason = recheck(d, t, c)
      local n = t.share
      if inv and d.fill_to then
        -- what it misses right now (inserters and burning change it meanwhile)
        local need = d.fill_to - items.count(inv, d.item)
        t.want = math.max(need, 0)
        n = d.scarce and math.min(n, need) or need
        if n <= 0 then inv, reason = nil, "already at fill_to" end
      end
      local have = items.count(c, d.item)
      if inv and have <= 0 then inv, reason = nil, "out of items" end
      if not inv then
        skip(d, t, reason)
      else
        n = math.min(n, have)
        local put = 0
        if n > 0 then put = items.move_from_character(c, inv, d.item, n) end
        t.got = put
        d.inserted = d.inserted + put
        if put == 0 and n > 0 then skip(d, t, why_not(inv, d.item)) end
      end
      d.idx, d.attempts = d.idx + 1, 0
      return nil
    end
  end
  return report(d)
end

return M
