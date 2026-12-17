-- repair (0.5.0): repair one own building at a point, or every damaged own
-- entity within a radius (worst first), with repair packs from the
-- character's main inventory, walking within reach of each like a player.
-- One-shot: ends when everything in scope is at full health, the packs run
-- out, or the rest can't be reached. Numbers: scripts/repair.lua.
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local approach = require("scripts.actions.approach")
local repair = require("scripts.repair")

local M = {}

M.MAX_RADIUS = 32
M.MAX_TARGETS = 200
M.POINT_RADIUS = 1.5     -- radius 0: entities this close to the point are candidates
M.HEAL_BUDGET = 3        -- give up on an entity after healing this many times its max health
M.LIST_MAX = 20          -- entities named per report group

local function dist_sq(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

local function pos_text(p)
  return string.format("(%.1f, %.1f)", p.x, p.y)
end

function M.start(task)
  local c = companion.require_companion()
  local t = task.target
  if type(t) ~= "table" or type(t.x) ~= "number" or type(t.y) ~= "number" then
    error("repair takes target = {x, y}")
  end
  local r = task.radius == nil and 0 or tonumber(task.radius)
  if not r or r < 0 or r > M.MAX_RADIUS then
    error(string.format("repair radius must be between 0 and %d tiles", M.MAX_RADIUS))
  end
  if c.vehicle then
    error("repairing is done on foot: get out of the " .. tostring(c.vehicle.name) .. " first (exit_vehicle)")
  end
  task._rp = { center = { x = t.x, y = t.y }, radius = r, entries = nil, used = 0 }
end

-- An entry per entity in scope: name, position (at scan), hp before, state.
local function entry(e)
  local hp, max = repair.health_of(e)
  return { e = e, name = e.name, pos = { x = e.position.x, y = e.position.y }, before = hp, max = max,
    healed = 0, state = "todo" }
end

-- Scope for radius 0: the own entity at the point. Returns entries or a
-- terminal result.
local function scope_point(task, c, rp)
  local cands = vision.filter_known(c.surface.find_entities_filtered({
    position = rp.center, radius = M.POINT_RADIUS, force = c.force,
  }), c.surface, c.force)
  local e, note = approach.pick_on_rails(cands, rp.center, function(x)
    -- never a proxy, ghost, corpse or character standing on the point
    -- (repair.SKIP_TYPES); other own entities are picked and then checked
    -- with can_repair, so a refusal names the real reason
    return x ~= c and not repair.SKIP_TYPES[x.type]
  end)
  if note then task._pick_note = note end
  if not e then
    return { status = "failed", detail = "nothing of ours to repair at " .. pos_text(rp.center) }
  end
  -- health first: at full health nothing is to be done, whatever else
  -- can't be read (as in the radius scope)
  local hp, max = repair.health_of(e)
  local ok, why = true, nil
  if not (hp and repair.is_full(hp, max)) then ok, why = repair.can_repair(e, c.force) end
  if not ok then
    return { status = "failed", detail = string.format("can't repair the %s at %s: %s", e.name,
      pos_text(e.position), why) }
  end
  if repair.is_full(hp, max) then
    return { status = "done", detail = string.format("nothing to repair: the %s at %s is at full health (%d/%d)",
      e.name, pos_text(e.position), math.floor(hp + 0.5), math.floor(max + 0.5)) }
  end
  return { entry(e) }
end

-- Scope for radius > 0: every damaged own entity on known ground, worst
-- first. An entity whose damage can't be judged (unreadable prototype,
-- health or repair speed) is kept as skipped with the reason, after the
-- damaged ones: never silently left out of the report.
local function scope_area(c, rp)
  local list, unknown = {}, {}
  for _, e in ipairs(vision.filter_known(c.surface.find_entities_filtered({
    position = rp.center, radius = rp.radius, force = c.force,
  }), c.surface, c.force)) do
    if e ~= c then
      local damaged, why = repair.is_damaged(e, c.force)
      if damaged then
        list[#list + 1] = entry(e)
      elseif why then
        unknown[#unknown + 1] = { e = e, name = e.name, pos = { x = e.position.x, y = e.position.y }, healed = 0,
          state = "skipped", why = why }
      end
    end
  end
  if #list == 0 and #unknown == 0 then
    return { status = "done", detail = string.format("nothing damaged of ours within %g tiles of %s",
      rp.radius, pos_text(rp.center)) }
  end
  table.sort(list, function(a, b)
    local fa, fb = a.before / a.max, b.before / b.max
    if fa ~= fb then return fa < fb end
    return dist_sq(a.pos, rp.center) < dist_sq(b.pos, rp.center)
  end)
  rp.omitted = 0
  while #list > M.MAX_TARGETS do
    table.remove(list)
    rp.omitted = rp.omitted + 1
  end
  for _, u in ipairs(unknown) do list[#list + 1] = u end
  return list
end

local function hp_text(n) return tostring(math.floor(n + 0.5)) end

local function list_text(items, fmt)
  local parts = {}
  for i, x in ipairs(items) do
    if i > M.LIST_MAX then
      parts[#parts + 1] = string.format("+%d more", #items - M.LIST_MAX)
      break
    end
    parts[#parts + 1] = fmt(x)
  end
  return table.concat(parts, ", ")
end

-- The final report; status done when anything was repaired (PARTIAL when
-- something is left, skipped, gone or lost), failed when nothing was. Every
-- entry is judged as it is now: one destroyed after it was repaired to full
-- stays repaired, noted "(lost afterwards)"; any other destroyed one is gone.
local function finish(rp, c, why_stopped)
  local repaired, left, skipped = {}, {}, {}
  local lost = 0
  for _, en in ipairs(rp.entries) do
    local valid = en.e.valid
    local hp = valid and repair.health_of(en.e) or nil
    en.after = hp
    if not valid and en.state == "done" and en.healed > 0 then
      en.after, en.lost = en.max, true
      lost = lost + 1
      repaired[#repaired + 1] = en
    elseif not valid then
      en.state, en.why = "gone", "it is gone"
      skipped[#skipped + 1] = en
    elseif en.state == "skipped" then
      skipped[#skipped + 1] = en
    elseif not hp then
      en.state, en.why = "skipped", "its health can't be read"
      skipped[#skipped + 1] = en
    elseif not repair.is_full(hp, en.max) then
      left[#left + 1] = en
    elseif en.healed > 0 then
      repaired[#repaired + 1] = en
    end
  end
  local parts = {}
  local healed_total = 0
  for _, en in ipairs(rp.entries) do healed_total = healed_total + en.healed end
  if #repaired > 0 then
    parts[#parts + 1] = string.format("repaired %d: %s", #repaired, list_text(repaired, function(en)
      return string.format("%s@%s %s→%s%s", en.name, pos_text(en.pos), hp_text(en.before), hp_text(en.after),
        en.lost and " (lost afterwards)" or "")
    end))
  end
  parts[#parts + 1] = string.format("restored %s HP with %s", hp_text(healed_total),
    repair.packs_text(rp.used, rp.pack_durability))
  if #left > 0 then
    parts[#parts + 1] = string.format("still damaged %d%s: %s", #left, why_stopped and (" (" .. why_stopped .. ")") or "",
      list_text(left, function(en)
        local from = en.healed > 0 and (hp_text(en.before) .. "→") or ""
        return string.format("%s@%s %s%s/%s", en.name, pos_text(en.pos), from, hp_text(en.after), hp_text(en.max))
      end))
  end
  if #skipped > 0 then
    parts[#parts + 1] = string.format("skipped %d: %s", #skipped, list_text(skipped, function(en)
      return string.format("%s@%s (%s)", en.name, pos_text(en.pos), en.why or "skipped")
    end))
  end
  if (rp.omitted or 0) > 0 then
    parts[#parts + 1] = string.format("%d more damaged beyond the first %d were not in this job",
      rp.omitted, M.MAX_TARGETS)
  end
  local partial = #left > 0 or #skipped > 0 or lost > 0 or (rp.omitted or 0) > 0
  local detail = ((partial and healed_total > 0) and "PARTIAL: " or "") .. table.concat(parts, "; ")
  if healed_total <= 0 and partial then return { status = "failed", detail = detail } end
  return { status = "done", detail = detail }
end

-- What was repaired so far, for a job ended from outside its tick (the
-- step-out guard). finish settles its entries, so it works on copies: the
-- task state is only read. nil before anything was healed.
function M.progress(task)
  local rp = task._rp
  if not (rp and rp.entries) then return nil end
  local healed, copy = 0, {}
  for k, v in pairs(rp) do copy[k] = v end
  copy.entries = {}
  for i, en in ipairs(rp.entries) do
    healed = healed + (en.healed or 0)
    local e2 = {}
    for k, v in pairs(en) do e2[k] = v end
    copy.entries[i] = e2
  end
  if healed <= 0 then return nil end
  return finish(copy, nil, nil).detail
end

-- Next entry to work on: the worst (by current health fraction) still
-- damaged; entries that are gone or got repaired meanwhile are settled here.
local function next_entry(rp, c)
  local best, best_f
  for _, en in ipairs(rp.entries) do
    if en.state == "todo" then
      if not en.e.valid then
        en.state, en.why = "gone", "it is gone"
      else
        local hp, max = repair.health_of(en.e)
        if not hp then
          en.state, en.why = "skipped", "its health can't be read"
        elseif repair.is_full(hp, max) then
          en.state = "done"
        else
          local f = hp / max
          if not best or f < best_f then best, best_f = en, f end
        end
      end
    end
  end
  return best
end

function M.tick(task)
  local c = companion.get()
  local rp = task._rp
  if not c then
    -- keep what was done: failed, with the summary once something was scanned
    local detail = "the companion character is gone"
    if rp and rp.entries then detail = detail .. "; " .. finish(rp, nil, "the companion character is gone").detail end
    return { status = "failed", detail = detail }
  end

  if not rp.entries then
    local scope = rp.radius > 0 and scope_area(c, rp) or scope_point(task, c, rp)
    if scope.status then return scope end
    rp.entries = scope
    rp.pack_durability = repair.pack_durability()
    local todo = 0
    for _, en in ipairs(scope) do if en.state == "todo" then todo = todo + 1 end end
    -- only entities whose damage can't be judged: report them
    if todo == 0 then return finish(rp, c, nil) end
    if repair.pack_count(c) == 0 then
      local damaged, unknown = {}, {}
      for _, en in ipairs(scope) do
        if en.state == "todo" then damaged[#damaged + 1] = en else unknown[#unknown + 1] = en end
      end
      local detail = string.format("I carry no repair packs; damaged: %s", list_text(damaged, function(en)
        return string.format("%s@%s %s/%s", en.name, pos_text(en.pos), hp_text(en.before), hp_text(en.max))
      end))
      if #unknown > 0 then
        detail = detail .. "; can't check: " .. list_text(unknown, function(en)
          return string.format("%s@%s (%s)", en.name, pos_text(en.pos), en.why)
        end)
      end
      return { status = "failed", detail = detail }
    end
  end

  -- A player repairs on foot; a character put into a vehicle meanwhile stops.
  if c.vehicle then
    return finish(rp, c, "I'm in a vehicle — repairing is done on foot")
  end

  local en = rp.cur
  if not (en and en.state == "todo") then
    en = next_entry(rp, c)
    rp.cur = en
    task._approach = nil
    if not en then return finish(rp, c, nil) end
  end

  -- destroyed or mined since it was picked: settle it and take the next one
  if not en.e.valid then
    en.state, en.why = "gone", "it is gone"
    rp.cur = nil
    task._approach = nil
    return nil
  end
  -- moved to another surface (a teleported car): the coordinates mean nothing
  if not repair.same_surface(c, en.e) then
    en.state, en.why = "skipped", "it is on another surface"
    rp.cur = nil
    task._approach = nil
    return nil
  end
  -- repaired meanwhile (another player, a robot): settled, no walk needed
  local now_hp, now_max = repair.health_of(en.e)
  if now_hp and repair.is_full(now_hp, now_max) then
    en.state = "done"
    rp.cur = nil
    task._approach = nil
    return nil
  end
  local reached = approach.ensure(task, c, en.e.position, c.reach_distance)
  if type(reached) == "table" then
    en.state, en.why = "skipped", reached.detail or "couldn't get in range"
    rp.cur = nil
    return nil
  end
  if reached ~= "ok" then return nil end

  local heal, res, why = repair.heal_tick(c, en.e, c.force, (repair.numbers(en.e)))
  if heal then
    en.healed = en.healed + heal
    rp.used = rp.used + res
    -- full first: the heal that crosses the budget may be the one that fills it
    local hp, max = repair.health_of(en.e)
    if hp and repair.is_full(hp, max) then
      en.state = "done"
      rp.cur = nil
    elseif en.healed > M.HEAL_BUDGET * en.max then
      en.state, en.why = "skipped", "it keeps taking damage faster than I repair"
      rp.cur = nil
    end
    return nil
  end
  if res == "full" then
    en.state = "done"
    rp.cur = nil
    return nil
  end
  if res == "no_packs" then
    return finish(rp, c, "out of repair packs")
  end
  if res == "unreadable" then
    local r = finish(rp, c, "the repair pack's durability can't be read")
    r.status = "failed"
    return r
  end
  -- "cant": it changed under us (another force, gone...)
  en.state, en.why = "skipped", why or "can't be repaired"
  rp.cur = nil
  return nil
end

return M
