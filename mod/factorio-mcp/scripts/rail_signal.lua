-- plan_rail_signal RPC (0.3.7): where a rail signal or chain signal goes
-- beside a straight rail for trains travelling a given way, and whether it
-- fits. Read-only; the MCP server queues the placement as a build_plan job
-- (walking, reach, the item from the inventory, auto-craft).
-- Geometry: rail_geometry.signal_for (right-hand side of the travel
-- direction, facing the oncoming trains).
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local placement = require("scripts.placement")
local G = require("scripts.rail_geometry")

local M = {}

local TRAVEL = { north = 0, east = 4, south = 8, west = 12 }
local SIGNAL_TYPES = { "rail-signal", "rail-chain-signal" }
local RAIL_SEARCH = 2.5

local function item_of(name)
  local proto = prototypes.entity[name]
  local list = proto and proto.items_to_place_this
  local it = list and list[1]
  if it then return it.name end
  return name
end

local function travel_of(v)
  if type(v) == "string" then return TRAVEL[v] end
  local n = tonumber(v)
  if n and (n == 0 or n == 4 or n == 8 or n == 12) then return n end
  return nil
end

-- the nearest rail piece to the point (any type), or nil
local function nearest_rail(c, pos)
  local best, bd = nil, nil
  local types = {}
  for t in pairs(placement.RAIL_TYPES) do types[#types + 1] = t end
  local found = c.surface.find_entities_filtered({ position = pos, radius = RAIL_SEARCH, type = types })
  for _, r in ipairs(vision.filter_perceivable(found, c.surface, c.force)) do
    if r.valid then
      local d = (r.position.x - pos.x) ^ 2 + (r.position.y - pos.y) ^ 2
      if not bd or d < bd then best, bd = r, d end
    end
  end
  return best
end

function M.plan_rail_signal(params)
  local c = companion.require_companion()
  local x, y = tonumber(params.x), tonumber(params.y)
  if not x or not y then error("plan_rail_signal needs x, y: a point on the track") end
  local travel = travel_of(params.travel)
  if not travel then
    error('travel must be the direction the trains drive past the signal: "north", "east", "south" or "west" (0/4/8/12)')
  end
  local pos = { x = x, y = y }
  local surface, force = c.surface, c.force
  if not vision.is_known(surface, force, pos) then error(string.format("(%g, %g) is unexplored ground", x, y)) end
  local rail = nearest_rail(c, pos)
  if not rail then
    error(string.format("no rail within %g tiles of (%g, %g) — give a point on the track (trace_rail shows it)",
      RAIL_SEARCH, x, y))
  end
  local rdir = math.floor(tonumber(rail.direction) or 0) % 16
  if rail.type ~= "straight-rail" or rdir % 4 ~= 0 then
    error(string.format("the rail at (%g, %g) is a %s (direction %d): signals go beside straight north-south or "
      .. "east-west rails for now — pick a point on such a piece", rail.position.x, rail.position.y, rail.name, rdir))
  end
  local along = (rdir % 8 == 0) and y or x
  local spot = G.signal_for({ x = rail.position.x, y = rail.position.y, direction = rdir }, travel, along)
  if not spot then
    local runs = (rdir % 8 == 0) and "north-south" or "east-west"
    error(string.format("the rail at (%g, %g) runs %s: trains on it travel %s", rail.position.x, rail.position.y, runs,
      (rdir % 8 == 0) and "north or south" or "east or west"))
  end
  if not vision.is_known(surface, force, spot) then
    error(string.format("the signal's spot (%g, %g) is unexplored ground — walk closer first", spot.x, spot.y))
  end
  local function signals(o)
    o.type = SIGNAL_TYPES
    return vision.filter_perceivable(surface.find_entities_filtered(o), surface, force)
  end
  local name = params.chain and "rail-chain-signal" or "rail-signal"
  local item = item_of(name)
  local out = { entity = name, item = item, x = spot.x, y = spot.y, direction = spot.direction, side = spot.side,
    travel = G.DIR_NAME[travel], rail = { x = rail.position.x, y = rail.position.y, direction = rdir },
    have = c.get_item_count(item) }
  local recipe = force.recipes and force.recipes[item]
  out.craftable = (recipe and recipe.enabled) and true or false

  local here = signals({ position = spot, radius = 0.3 })[1]
  if here then
    if here.name == name and here.direction == spot.direction then
      out.status = "built"
    else
      out.status = "blocked"
      out.reason = string.format("a %s facing %s is already there", here.name, G.DIR_NAME[here.direction] or here.direction)
    end
    return out
  end
  -- the opposite signal on the other side of the same rail (two-way track)
  local opposite = G.signal_for({ x = rail.position.x, y = rail.position.y, direction = rdir }, (travel + 8) % 16, along)
  local other = signals({ position = opposite, radius = 0.8 })[1]
  if other then out.opposite = { entity = other.name, x = other.position.x, y = other.position.y } end

  if surface.can_place_entity({ name = name, position = spot, direction = spot.direction, force = force,
    build_check_type = defines.build_check_type.manual }) then
    out.status = "free"
    return out
  end
  local nat = placement.natural_in(surface, placement.footprint(prototypes.entity[name], spot, spot.direction))
  if #nat > 0 then
    -- felling only helps where the signal rules allow the spot
    local reason, suggest = M.rule_violation(signals, rail, rdir, travel, spot)
    if reason then
      out.status, out.reason, out.suggest = "blocked", reason, suggest
    else
      out.status = "fell"
    end
    return out
  end
  out.status = "blocked"
  if surface.can_place_entity({ name = name, position = spot, direction = spot.direction, force = force }) then
    -- the ground takes it; the game's signal rules for players don't
    out.reason, out.suggest = M.signal_rule(signals, rail, rdir, travel, spot)
  else
    out.reason = placement.explain(c, name, spot, spot.direction)
  end
  return out
end

-- Why a signal the ground would take is refused by the manual build check
-- (measured in game): another signal within a tile on the same side, or
-- two-way track — once the line carries signals for the other direction, a
-- signal for this direction only goes opposite one of them (pairs).
-- rule_violation returns nil when neither rule applies; `signals` finds
-- perceivable signals (find_entities_filtered options without the type).
local PAIR_SEARCH = 64
function M.rule_violation(signals, rail, rdir, travel, spot)
  local ns = rdir % 8 == 0
  local function along(p) return ns and p.y or p.x end
  local function lateral(p) return ns and p.x or p.y end
  local a = along(spot)
  for _, s in ipairs(signals({ position = spot, radius = 1.6 })) do
    if s.valid and math.abs(lateral(s.position) - lateral(spot)) < 0.6 and math.abs(along(s.position) - a) > 0.1 then
      return string.format("too close to the %s at (%g, %g): signals need a tile between them", s.name,
        s.position.x, s.position.y), nil
    end
  end
  local back = (travel + 8) % 16
  local other_line = G.signal_for({ x = rail.position.x, y = rail.position.y, direction = rdir }, back, a)
  local area
  if ns then
    area = { { other_line.x - 0.4, a - PAIR_SEARCH }, { other_line.x + 0.4, a + PAIR_SEARCH } }
  else
    area = { { a - PAIR_SEARCH, other_line.y - 0.4 }, { a + PAIR_SEARCH, other_line.y + 0.4 } }
  end
  local best, bd = nil, nil
  for _, s in ipairs(signals({ area = area })) do
    if s.valid and s.direction == travel then -- faces `travel`: holds trains going the other way
      local d = math.abs(along(s.position) - a)
      if not bd or d < bd then best, bd = s, d end
    end
  end
  if best and bd > 0.1 then -- a signal right opposite pairs with this one
    local pair = G.signal_for({ x = rail.position.x, y = rail.position.y, direction = rdir }, travel, along(best.position))
    return string.format("two-way track: this line already has signals for trains travelling %s (nearest: %s at "
      .. "(%g, %g)), and the game places a signal for the other direction only opposite one of them — try (%g, %g), "
      .. "or first put a %s-bound signal where you want the pair", G.DIR_NAME[back], best.name, best.position.x,
      best.position.y, pair.x, pair.y, G.DIR_NAME[back]), { x = pair.x, y = pair.y }
  end
  return nil
end

function M.signal_rule(signals, rail, rdir, travel, spot)
  local reason, suggest = M.rule_violation(signals, rail, rdir, travel, spot)
  if reason then return reason, suggest end
  return "the game refuses a signal there (signal rules: next to a train stop, a rail end or another signal?) — "
    .. "try a tile or two along the track", nil
end

return M
