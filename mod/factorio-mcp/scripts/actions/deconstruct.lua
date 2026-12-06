-- deconstruct: mine the force's own buildings back into the character's
-- inventory, taking vanilla hand-mining time. Characters are never targets;
-- trees/rocks/ore go through the plain mine task instead.
local companion = require("scripts.companion")
local approach = require("scripts.actions.approach")
local vision = require("scripts.vision")

-- Vanilla hand-mining time: mining_time / (character mining speed x (1 +
-- force bonus + character bonus)). The character prototype's mining_speed is
-- 0.5, so 1 s of mining_time takes 2 s (measured live: 0.496 iron ore/s).
local function hand_mining_ticks(c, mining_time)
  local base = 0.5
  pcall(function() base = c.prototype.mining_speed or 0.5 end)
  local bonus = 1
  pcall(function() bonus = 1 + (c.force.manual_mining_speed_modifier or 0) + (c.character_mining_speed_modifier or 0) end)
  return math.max(1, math.ceil((mining_time or 1) * 60 / (base * bonus)))
end

local M = {}

-- ------------------------------------------------------------ power guard
-- Taking down a pole that carries the line (a bridge in the copper-wire
-- graph) or that is the only pole powering a building cuts power behind it.
-- 29.11.2026 this blacked out a whole science block. The guard names what
-- would go dark; allow_power_cut=true overrides it.

local function key(e) return e.unit_number or string.format("%s@%.2f,%.2f", e.name, e.position.x, e.position.y) end
M.key = key

-- gone (optional): set of key(e) for entities that go away with this one
-- (robot orders mark a whole selection at once); they don't count.
local function copper_neighbours(p, gone)
  local out = {}
  local ok = pcall(function()
    local wc = p.get_wire_connector(defines.wire_connector_id.pole_copper, false)
    if wc then
      for _, conn in pairs(wc.connections) do
        local o = conn.target and conn.target.owner
        if o and o.valid and o.type == "electric-pole" then out[#out + 1] = o end
      end
    end
  end)
  if not ok or #out == 0 then
    pcall(function()
      for _, o in pairs((p.neighbours or {}).copper or {}) do out[#out + 1] = o end
    end)
  end
  if gone then
    local kept = {}
    for _, o in ipairs(out) do if not gone[key(o)] then kept[#kept + 1] = o end end
    out = kept
  end
  return out
end

-- Is `to` reachable from `from` without passing `without`? Bounded BFS.
local function reachable(from, to, without, limit, gone)
  local seen = { [key(without)] = true, [key(from)] = true }
  local queue, head = { from }, 1
  local tk = key(to)
  while head <= #queue do
    local p = queue[head]; head = head + 1
    if key(p) == tk then return true end
    if head > limit then return true end -- huge network: assume another path exists
    for _, n in ipairs(copper_neighbours(p, gone)) do
      local k = key(n)
      if not seen[k] then seen[k] = true; queue[#queue + 1] = n end
    end
  end
  return false
end

local function supply_reach(proto)
  local r = 0
  pcall(function() r = proto.get_supply_area_distance() end)
  if not r or r == 0 then pcall(function() r = proto.supply_area_distance end) end
  return r or 0
end

local function covers(pole, e)
  local r = supply_reach(pole.prototype)
  local bb = e.bounding_box
  local px, py = pole.position.x, pole.position.y
  return bb.left_top.x < px + r and bb.right_bottom.x > px - r and bb.left_top.y < py + r and bb.right_bottom.y > py - r
end

local function is_electric(e)
  local yes = false
  pcall(function() yes = e.electric_buffer_size ~= nil and e.electric_buffer_size > 0 end)
  return yes
end

-- nil when safe, else a sentence naming the damage. gone: see copper_neighbours.
function M.power_cut_reason(pole, gone)
  if not (pole and pole.valid and pole.type == "electric-pole") then return nil end
  local reasons = {}
  local nbs = copper_neighbours(pole, gone)
  if #nbs >= 2 then
    for i = 2, #nbs do
      if not reachable(nbs[1], nbs[i], pole, 5000, gone) then
        reasons[#reasons + 1] = string.format("it is the only wire link between the poles at (%.1f, %.1f) and (%.1f, %.1f) — the network would split",
          nbs[1].position.x, nbs[1].position.y, nbs[i].position.x, nbs[i].position.y)
        break
      end
    end
  end
  local r = supply_reach(pole.prototype)
  if r > 0 then
    local px, py = pole.position.x, pole.position.y
    local lonely, example = 0, nil
    for _, e in ipairs(pole.surface.find_entities_filtered({ area = { { px - r, py - r }, { px + r, py + r } }, force = pole.force })) do
      if e ~= pole and e.type ~= "electric-pole" and is_electric(e) and not (gone and gone[key(e)]) then
        local other = false
        for _, q in ipairs(e.surface.find_entities_filtered({ type = "electric-pole", force = e.force,
          area = { { e.position.x - 12, e.position.y - 12 }, { e.position.x + 12, e.position.y + 12 } } })) do
          if q ~= pole and not (gone and gone[key(q)]) and covers(q, e) then other = true; break end
        end
        if not other then
          lonely = lonely + 1
          example = example or string.format("%s at (%.1f, %.1f)", e.name, e.position.x, e.position.y)
        end
      end
    end
    if lonely > 0 then
      reasons[#reasons + 1] = string.format("%d building(s) would lose power (e.g. %s)", lonely, example)
    end
  end
  if #reasons == 0 then return nil end
  return table.concat(reasons, "; ")
end

local AREA_MAX_RADIUS = 10
local AREA_MAX_ENTITIES = 50

local function dist_sq(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

function M.is_demolishable(e, c)
  if not e.valid or e == c or e.type == "character" then return false end
  local minable = false
  pcall(function() minable = e.prototype.mineable_properties.minable end)
  return minable
end

function M.start(task)
  local c = companion.require_companion()
  local where = task.target or (task.area and task.area.center)
  if type(where) == "table" and type(where.x) == "number" and type(where.y) == "number" then
    vision.require_known(c.surface, c.force, where, "buildings there")
  end

  -- LuaEntity refs are storable in task state and stay resolvable — unlike
  -- game.get_entity_by_unit_number, which returns nil for most entities.
  local targets = {}
  local anchor
  if task.target and type(task.target.x) == "number" and type(task.target.y) == "number" then
    -- Only a building that covers the point (or the tile a whole-number
    -- point names): demolishing the nearest neighbour of an empty tile
    -- destroyed good belts one after another.
    local candidates = c.surface.find_entities_filtered({ position = task.target, radius = 2, force = c.force })
    local best, note, inside = approach.pick_on_rails(candidates, task.target, function(e) return M.is_demolishable(e, c) end)
    if not best then
      error(string.format("no building of ours within 2 tiles of (%.1f, %.1f)",
        task.target.x, task.target.y))
    end
    if not inside then
      error(string.format("nothing of ours at (%.1f, %.1f) — the nearest building is the %s at (%.1f, %.1f); "
        .. "pass its position to take it down", task.target.x, task.target.y, best.name, best.position.x, best.position.y))
    end
    task._pick_note = note
    if best.type == "electric-pole" and task.allow_power_cut ~= true then
      local why = M.power_cut_reason(best)
      if why then
        error(string.format("won't take down the %s at (%.1f, %.1f): %s — pass allow_power_cut=true if that is intended",
          best.name, best.position.x, best.position.y, why))
      end
    end
    targets[1] = best
    -- bound to the point: a wagon or car that drives off before we get
    -- there is not chased (see tick)
    anchor = { x = best.position.x, y = best.position.y }
  elseif task.area and task.area.center and type(task.area.center.x) == "number" then
    local radius = math.min(tonumber(task.area.radius) or 5, AREA_MAX_RADIUS)
    local found = {}
    for _, e in ipairs(c.surface.find_entities_filtered({
      position = task.area.center, radius = radius, force = c.force,
    })) do
      if M.is_demolishable(e, c) then
        found[#found + 1] = { e = e, d = dist_sq(e.position, task.area.center) }
      end
    end
    if #found == 0 then
      error("nothing of ours to demolish there")
    end
    -- poles last: by then the buildings they feed in this area are gone
    table.sort(found, function(a, b)
      local pa, pb = a.e.type == "electric-pole", b.e.type == "electric-pole"
      if pa ~= pb then return pb end
      return a.d < b.d
    end)
    for i = 1, math.min(#found, AREA_MAX_ENTITIES) do
      targets[i] = found[i].e
    end
  else
    error("deconstruct needs target={x,y} or area={center={x,y}, radius}")
  end

  task._d = { queue = targets, idx = 1, removed = 0, items = 0, anchor = anchor }
end

local function summary(d)
  local s = string.format("demolished %d building%s (+%d items into my inventory)",
    d.removed, d.removed == 1 and "" or "s", d.items)
  if d.skipped and #d.skipped > 0 then
    s = s .. string.format("; kept %d pole(s) that carry power: %s (allow_power_cut=true to take them anyway)",
      #d.skipped, table.concat(d.skipped, " | "))
  end
  return s
end

function M.tick(task)
  local c = companion.get()
  if not c then
    return { status = "failed", detail = "the companion character is gone" }
  end
  local d = task._d

  -- Advance to the next still-existing target.
  local e = d.current
  if not (e and e.valid) then
    d.current = nil
    d.remaining = nil
    while d.idx <= #d.queue do
      local candidate = d.queue[d.idx]
      d.idx = d.idx + 1
      if candidate and candidate.valid then
        e = candidate
        d.current = candidate
        break
      end
    end
    if not (e and e.valid) then
      c.mining_state = { mining = false }
      if d.removed == 0 and not (d.skipped and #d.skipped > 0) then
        return { status = "failed", detail = "nothing left to demolish — someone beat me to it?" }
      end
      return { status = "done", detail = summary(d) }
    end
  end

  -- area jobs: poles are checked when their turn comes (earlier removals
  -- change the network); unsafe ones are skipped and reported
  if not d.remaining and e.type == "electric-pole" and task.allow_power_cut ~= true and task.area then
    local why = M.power_cut_reason(e)
    if why then
      d.skipped = d.skipped or {}
      d.skipped[#d.skipped + 1] = string.format("%s at (%.1f, %.1f): %s", e.name, e.position.x, e.position.y, why)
      d.current = nil
      return nil
    end
  end

  if d.anchor and dist_sq(e.position, d.anchor) > 0.25 then
    c.mining_state = { mining = false }
    return { status = "failed", detail = string.format(
      "the %s moved away from (%.1f, %.1f) before I could take it down — it is now at (%.1f, %.1f)",
      e.name, d.anchor.x, d.anchor.y, e.position.x, e.position.y) }
  end
  local reached = approach.ensure(task, c, e.position, c.reach_distance)
  if type(reached) == "table" then return reached end
  if reached ~= "ok" then return nil end

  if not d.remaining then
    local mining_time = 0.5
    pcall(function() mining_time = e.prototype.mineable_properties.mining_time or 0.5 end)
    d.remaining = hand_mining_ticks(c, mining_time)
  end
  c.mining_state = { mining = true, position = e.position }
  d.remaining = d.remaining - 1
  if d.remaining > 0 then return nil end
  d.remaining = nil
  c.mining_state = { mining = false }

  -- a single target's pole was checked at start; walking and mining take a
  -- while, and the network may have changed since: check again before it goes
  if e.type == "electric-pole" and task.allow_power_cut ~= true and not task.area then
    local why = M.power_cut_reason(e)
    if why then
      return {
        status = "failed",
        detail = string.format("won't take down the %s at (%.1f, %.1f): %s (it changed while I was on my way) — "
          .. "pass allow_power_cut=true if that is intended", e.name, e.position.x, e.position.y, why),
      }
    end
  end

  local inv = c.get_main_inventory()
  local before = inv.get_item_count()
  local name = e.name
  local removed = false
  pcall(function() removed = e.mine({ inventory = inv, raise_destroyed = true }) end)
  local gained = inv.get_item_count() - before
  if not removed and e.valid then
    return {
      status = "failed",
      detail = string.format("couldn't remove the %s — my inventory is probably full (%s so far)",
        name, summary(task._d)),
    }
  end
  d.removed = d.removed + 1
  d.items = d.items + gained
  d.current = nil
  -- the last target: report done in the tick it was removed, so a cancel
  -- can't record a job whose building is already gone as cancelled
  if d.idx > #d.queue then return { status = "done", detail = summary(d) } end
  return nil
end

return M
