-- drive_to: drive a car to a map position. Boards the nearest free car first
-- (fueling it from the companion's inventory if needed), asks the engine
-- pathfinder for a route sized for the vehicle (its collision mask, a box
-- with clearance), then steers tick by tick along it: continuous orientation
-- control, braking near the goal, reversing when stuck.
--
-- Own buildings are never rammed (#5: a tank drove straight through poles and
-- pipes and cut power to a whole block): every steering tick looks along the
-- vehicle's path of travel for the force's own entities it would collide
-- with, brakes in time, backs off once, and otherwise stops and names the
-- building instead of driving through it. Near buildings the speed is capped
-- to what the vehicle can still turn tightly at. The same guard covers
-- vehicle combat (vehicle_fight.lua steers through M.steer).
--
-- Out of a dense base (#47): the engine pathfinder refuses a start whose box
-- already overlaps something, and the route's box is as long as the vehicle
-- on every side, so a vehicle parked beside a pole line found no route at
-- all. Every route therefore starts at an open spot: the vehicle's own
-- position when its route box is clear there, else a leg out first: a route
-- toward the goal with a slimmer box (the guard still watches every tick),
-- cut at its first waypoint with room for the full box; failing that, a leg
-- to the nearest clear spot. A leg out whose way lies behind the vehicle is
-- driven backwards (it can't turn in a lane its own width). A goal that is
-- built over becomes the nearest open spot by it. With no route for the full
-- box the route asks again with a slimmer one, still wider than the vehicle.
--
-- The body guard (#47, seen live): the lanes only look ahead and behind, and
-- the engine moves a vehicle a few degrees off its heading, so a tank parked
-- 0.06 tiles beside a pole scraped it backing off straight, then kept pushing
-- at a standstill until the pole died. Now a vehicle wedged closer than
-- WEDGE_CLEARANCE beside a building doesn't move at all; a turn is only
-- steered when the body it swings into stays clear (else straight on); and
-- an unexpected stop against a building ends the drive at once instead of
-- pushing on.
local companion = require("scripts.companion")
local compat = require("scripts.compat")
local vision = require("scripts.vision")
local approach = require("scripts.actions.approach")
local walk = require("scripts.actions.walk")

local M = {}

local atan2 = math.atan2 or math.atan -- Factorio's Lua 5.2 has atan2; 5.4 (offline tests) math.atan(y, x)

local BOARD_SEARCH_RADIUS = 30
local ARRIVE_DEFAULT = 3
local STUCK_CHECK_TICKS = 90
local STUCK_EPSILON_SQ = 0.25
local REVERSE_TICKS = 45

-- Own-building guard
local GUARD_SIDE_MARGIN = 0.3   -- tiles kept clear on each side of the vehicle's box
local GUARD_MIN_AHEAD = 1.0     -- tiles beyond the nose (or tail) checked even at a standstill
local BRAKE_TIME_S = 0.5        -- reaction share of the stopping distance
local BRAKE_DECEL = 10          -- tiles/s^2, conservative braking estimate for cars and tanks
local NEAR_RADIUS = 10          -- own entities this close: built-up area, speed capped
local NEAR_CHECK_TICKS = 15
local TURN_RADIUS = 2           -- tiles; the base speed cap keeps turns this tight
local CAP_MIN_TPS, CAP_MAX_TPS = 2, 12
local WEDGE_CLEARANCE = 0.15    -- a building closer than this beside the body: don't move at all
local TURN_TICKS = 8            -- a turn is checked this far ahead (the body it swings into)
local TURN_MARGIN = 0.1         -- clearance kept around the body in a turn
local CONTACT_MARGIN = 0.25     -- after an unexpected stop: a building this close was hit
-- Things that never stop a vehicle, whatever their collision mask says.
local GUARD_SKIP_TYPES = {
  ["entity-ghost"] = true, ["tile-ghost"] = true, ["item-entity"] = true, corpse = true,
  ["character-corpse"] = true, ["item-request-proxy"] = true, ["deconstructible-tile-proxy"] = true,
  ["highlight-box"] = true, ["speech-bubble"] = true, ["flying-text"] = true, smoke = true,
  ["smoke-with-trigger"] = true, ["combat-robot"] = true, ["construction-robot"] = true,
  ["logistic-robot"] = true, projectile = true, explosion = true, fire = true, sticker = true,
}

-- Route following (drive_to)
local PATH_CLEARANCE = 0.5      -- added to the vehicle's half size for the pathfinder's box
local LOOKAHEAD = 2.5           -- steer at the first waypoint at least this far ahead
local OFF_ROUTE = 8             -- this far from the route: ask for a new one
local MAX_REPATHS = 3            -- after a blocked or stuck lane
local MAX_OFF_ROUTE = 8          -- after swinging off the route
local NO_PROGRESS_TICKS = 10 * 60 -- no waypoint reached for this long: off the route too
local DIRECT_MAX_DIST = 12      -- without a route only a short hop is driven directly
local PATH_WATCHDOG_TICKS = 120 * 60
-- Open spots (#47)
local ESCAPE_RADIUS = 12        -- the nearest spot where the route's box is clear, this far at most
local START_SNAP = 1.5          -- a clear spot this close: the route simply starts there
local MAX_ESCAPES = 3           -- legs out to an open spot per drive_to
local ESCAPE_ARRIVE = 1         -- the leg ends this close to its spot
local GOAL_SEARCH = 24          -- a built-over goal: the nearest open spot this far around it
local GOAL_SEARCH_STEP = 2
local ESCAPE_CUT_WAYPOINTS = 80 -- a leg out ends within this many waypoints of the slim route
local BACK_ANGLE = 0.3          -- a leg out whose way lies this far off the nose (turns) is backed

local function dist_sq(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

-- Map orientation: 0 = north, clockwise, 0..1.
local function desired_orientation(from, to)
  local o = atan2(to.x - from.x, -(to.y - from.y)) / (2 * math.pi)
  return o % 1
end


-- ------------------------------------------------------------ geometry

-- Unit vector of a map orientation (0 = north, clockwise).
local function heading(o)
  local a = o * 2 * math.pi
  return math.sin(a), -math.cos(a)
end

-- Half length / half width of a vehicle's collision box (along / across it).
local function half_size(car)
  local hl, hw = 1, 0.7
  pcall(function()
    local b = car.prototype.collision_box
    local lt, rb = b.left_top or b[1], b.right_bottom or b[2]
    hl = math.max(math.abs(lt.y or lt[2]), math.abs(rb.y or rb[2]))
    hw = math.max(math.abs(lt.x or lt[1]), math.abs(rb.x or rb[1]))
  end)
  return hl, hw
end
M.half_size = half_size

-- The lane a vehicle sweeps: an oriented rectangle from its centre to
-- `reach` tiles beyond its nose (sign = 1) or tail (sign = -1).
function M.swept_lane(pos, orientation, hl, hw, sign, reach, side_margin)
  local fx, fy = heading(orientation)
  fx, fy = fx * sign, fy * sign
  local half_len = (hl + reach) / 2
  return {
    cx = pos.x + fx * half_len, cy = pos.y + fy * half_len,
    fx = fx, fy = fy, half_len = half_len, half_w = hw + (side_margin or 0),
    -- where the lane starts (the vehicle's centre), to rank hits by distance
    ox = pos.x, oy = pos.y,
  }
end

-- Axis-aligned box around a lane, for the entity query.
function M.lane_area(lane)
  local ex = math.abs(lane.fx) * lane.half_len + math.abs(lane.fy) * lane.half_w
  local ey = math.abs(lane.fy) * lane.half_len + math.abs(lane.fx) * lane.half_w
  return { { lane.cx - ex, lane.cy - ey }, { lane.cx + ex, lane.cy + ey } }
end

-- Separating-axis test: does the oriented lane overlap the axis-aligned box
-- {x1, y1, x2, y2}?
function M.lane_hits_box(lane, x1, y1, x2, y2)
  local bx, by = (x1 + x2) / 2, (y1 + y2) / 2
  local bw, bh = (x2 - x1) / 2, (y2 - y1) / 2
  local dx, dy = bx - lane.cx, by - lane.cy
  local ex = math.abs(lane.fx) * lane.half_len + math.abs(lane.fy) * lane.half_w
  local ey = math.abs(lane.fy) * lane.half_len + math.abs(lane.fx) * lane.half_w
  if math.abs(dx) >= bw + ex or math.abs(dy) >= bh + ey then return false end
  -- the lane's own axes
  local along = dx * lane.fx + dy * lane.fy
  if math.abs(along) >= lane.half_len + bw * math.abs(lane.fx) + bh * math.abs(lane.fy) then return false end
  local across = -dx * lane.fy + dy * lane.fx
  if math.abs(across) >= lane.half_w + bw * math.abs(lane.fy) + bh * math.abs(lane.fx) then return false end
  return true
end

-- ------------------------------------------------------------ the guard

local function mask_layers(mask)
  if type(mask) ~= "table" then return nil end
  if type(mask.layers) == "table" then return mask.layers end
  return mask
end

-- Would the vehicle's collision mask collide with this entity's?
local function collides(vehicle_layers, e)
  -- a fully open gate is a passage: its prototype mask is the closed gate's
  if e.type == "gate" then
    local open = false
    pcall(function() open = e.is_opened() end)
    if open then return false end
  end
  local layers
  pcall(function()
    local m = e.prototype.collision_mask
    if m and m.colliding_with_tiles_only then return end
    layers = mask_layers(m)
  end)
  if not layers then return false end
  for layer in pairs(layers) do
    if vehicle_layers[layer] then return true end
  end
  return false
end

local function box_of(e)
  local bb = e.bounding_box
  if type(bb) ~= "table" then return nil end
  local lt, rb = bb.left_top or bb[1], bb.right_bottom or bb[2]
  if not (lt and rb) then return nil end
  return lt.x or lt[1], lt.y or lt[2], rb.x or rb[1], rb.y or rb[2]
end

-- Tiles needed to stop from speed_tps (tiles per second), plus the minimum.
function M.stopping_distance(speed_tps)
  return GUARD_MIN_AHEAD + speed_tps * BRAKE_TIME_S + speed_tps * speed_tps / (2 * BRAKE_DECEL)
end

-- The nearest own entity the vehicle would hit driving `sign` (1 forward, -1
-- backward) for `reach` tiles, or nil. Ghosts, items on the ground, things
-- the vehicle drives over (belts, rails…) and the vehicle's own driver don't
-- count; other vehicles and characters on foot do.
function M.blocker(c, car, sign, reach)
  local layers
  pcall(function() layers = mask_layers(car.prototype.collision_mask) end)
  if not layers then return nil end
  local hl, hw = half_size(car)
  local lane = M.swept_lane(car.position, car.orientation or 0, hl, hw, sign, reach, GUARD_SIDE_MARGIN)
  local best, best_d
  for _, e in ipairs(c.surface.find_entities_filtered({ area = M.lane_area(lane), force = car.force })) do
    if e.valid and e ~= car and e ~= c and not GUARD_SKIP_TYPES[e.type]
      and not (e.type == "character" and e.vehicle) and collides(layers, e) then
      local x1, y1, x2, y2 = box_of(e)
      if x1 and M.lane_hits_box(lane, x1, y1, x2, y2) then
        local d = (e.position.x - lane.ox) * lane.fx + (e.position.y - lane.oy) * lane.fy
        if not best or d < best_d then best, best_d = e, d end
      end
    end
  end
  return best
end

-- The vehicle's body at a pose, grown by `margin` (`side` only sideways if given).
local function body_rect(x, y, orientation, hl, hw, margin, side)
  local fx, fy = heading(orientation)
  return { cx = x, cy = y, fx = fx, fy = fy, half_len = hl + margin, half_w = hw + (side or margin) }
end

-- The force's own entities around the vehicle that it would collide with.
local function own_obstacles(c, car, r)
  local layers
  pcall(function() layers = mask_layers(car.prototype.collision_mask) end)
  if not layers then return {} end
  local p, out = car.position, {}
  for _, e in ipairs(c.surface.find_entities_filtered({ area = { { p.x - r, p.y - r }, { p.x + r, p.y + r } },
    force = car.force })) do
    if e.valid and e ~= car and e ~= c and not GUARD_SKIP_TYPES[e.type]
      and not (e.type == "character" and e.vehicle) and collides(layers, e) then
      local x1, y1, x2, y2 = box_of(e)
      if x1 then out[#out + 1] = { e = e, box = { x1, y1, x2, y2 } } end
    end
  end
  return out
end

local function first_hit(list, rect)
  for _, o in ipairs(list) do
    local b = o.box
    if M.lane_hits_box(rect, b[1], b[2], b[3], b[4]) then return o.e end
  end
  return nil
end

-- An own building right beside the body, closer than WEDGE_CLEARANCE to a
-- flank: any move scrapes it (the engine's motion drifts off the heading).
function M.wedged(c, car)
  local hl, hw = half_size(car)
  local p = car.position
  return first_hit(own_obstacles(c, car, hl + hw + 1),
    body_rect(p.x, p.y, car.orientation or 0, hl, hw, 0, WEDGE_CLEARANCE))
end

-- The own building a turn would swing the body into: every pose over the
-- next TURN_TICKS of turning (`turn` 1 = right/clockwise, -1 = left) at
-- `speed` (tiles/tick, negative backwards), with TURN_MARGIN around it,
-- against what is clear of the body now; a predicted touch always counts.
-- Each tick's pose is checked, not just the last: a corner swinging out
-- mid-turn can cross a building the body has moved past 8 ticks later.
function M.turn_blocker(c, car, turn, speed)
  local hl, hw = half_size(car)
  local rot = 0.01
  pcall(function() rot = car.prototype.rotation_speed or rot end)
  local o0 = car.orientation or 0
  local p = car.position
  local reach = math.abs((speed or 0) * TURN_TICKS)
  local list = own_obstacles(c, car, hl + hw + reach + 1)
  if #list == 0 then return nil end
  local now = body_rect(p.x, p.y, o0, hl, hw, TURN_MARGIN)
  local clear_now = {}
  for i, ob in ipairs(list) do
    local b = ob.box
    clear_now[i] = not M.lane_hits_box(now, b[1], b[2], b[3], b[4])
  end
  for k = 1, TURN_TICKS do
    local fx, fy = heading(o0 + turn * rot * k / 2)
    local dist = (speed or 0) * k
    local x, y, o = p.x + fx * dist, p.y + fy * dist, o0 + turn * rot * k
    local touch = body_rect(x, y, o, hl, hw, 0)
    local near = body_rect(x, y, o, hl, hw, TURN_MARGIN)
    for i, ob in ipairs(list) do
      local b = ob.box
      if M.lane_hits_box(touch, b[1], b[2], b[3], b[4])
        or (clear_now[i] and M.lane_hits_box(near, b[1], b[2], b[3], b[4])) then
        return ob.e
      end
    end
  end
  return nil
end

-- The own building the body touches (after an unexpected stop), or nil.
function M.touching(c, car)
  local hl, hw = half_size(car)
  local p = car.position
  return first_hit(own_obstacles(c, car, hl + hw + 1), body_rect(p.x, p.y, car.orientation or 0, hl, hw, CONTACT_MARGIN))
end

-- The speed (tiles/s) at which the vehicle still turns on a TURN_RADIUS
-- circle: rotation speed is per tick, so slower = tighter (a tank turns ~4x
-- slower than a car).
function M.turn_speed(car)
  local rot = 0.01
  pcall(function() rot = car.prototype.rotation_speed or rot end)
  return math.max(CAP_MIN_TPS, math.min(CAP_MAX_TPS, rot * 2 * math.pi * TURN_RADIUS * 60))
end

-- The fastest speed (tiles/s) at which a point `dist` tiles away, `diff`
-- turns (orientation units) off the nose, is still inside reach: the circle
-- through it tangent to the heading has radius dist / (2 sin angle); behind
-- the vehicle that is dist / 2. nil = no limit (nearly straight ahead).
function M.reach_speed(car, dist, diff)
  local angle = math.abs(diff) * 2 * math.pi
  local sin = angle >= math.pi / 2 and 1 or math.sin(angle)
  if sin < 0.05 then return nil end
  local radius = dist / (2 * sin)
  local rot = 0.01
  pcall(function() rot = car.prototype.rotation_speed or rot end)
  return math.max(CAP_MIN_TPS, 0.8 * rot * 2 * math.pi * radius * 60)
end

-- Speed limit (tiles/s) among own buildings: the turn speed. nil = open ground.
local function speed_cap(c, car, d)
  if not d.near_tick or game.tick - d.near_tick >= NEAR_CHECK_TICKS then
    d.near_tick = game.tick
    d.near = false
    for _, e in ipairs(c.surface.find_entities_filtered({ position = car.position, radius = NEAR_RADIUS,
      force = car.force, limit = 6 })) do
      if e.valid and e ~= car and e ~= c and e.type ~= "character" and not GUARD_SKIP_TYPES[e.type] then
        d.near = true
        break
      end
    end
  end
  if not d.near then return nil end
  return M.turn_speed(car)
end

-- ------------------------------------------------------------ open spots

-- Is a square of half size `half` centred on `p` clear of everything the
-- vehicle collides with (buildings of any force, trees, rocks, cliffs,
-- water)? The vehicle itself and its driver don't count; belts and other
-- things it drives over never do.
function M.box_free(c, car, p, half)
  local layers
  pcall(function() layers = mask_layers(car.prototype.collision_mask) end)
  if not layers then return true end
  local x1, y1, x2, y2 = p.x - half, p.y - half, p.x + half, p.y + half
  for _, e in ipairs(c.surface.find_entities_filtered({ area = { { x1, y1 }, { x2, y2 } } })) do
    if e.valid and e ~= car and e ~= c and not GUARD_SKIP_TYPES[e.type]
      and not (e.type == "character" and e.vehicle) and collides(layers, e) then
      local a1, b1, a2, b2 = box_of(e)
      if a1 and a1 < x2 and a2 > x1 and b1 < y2 and b2 > y1 then return false end
    end
  end
  local tiles = 0
  pcall(function()
    local names = {}
    for layer in pairs(layers) do names[#names + 1] = layer end
    tiles = c.surface.count_tiles_filtered({ area = { { x1, y1 }, { x2, y2 } }, collision_mask = names, limit = 1 })
  end)
  return tiles == 0
end

-- The clear spot for a box of half size `half` nearest `center` (straight
-- line distance, at most `radius`), sampled `step` tiles apart ring by ring;
-- nil if there is none. A ring's corners lie farther out than the next
-- ring's sides, so the search goes on until no later ring can be closer.
function M.free_spot(c, car, center, half, radius, step)
  if M.box_free(c, car, center, half) then return { x = center.x, y = center.y } end
  step = step or 1
  local limit = radius * radius + 1e-9
  local best, best_d
  for r = 1, math.floor(radius / step) do
    if best and (r * step) ^ 2 >= best_d then break end
    for i = -r, r do
      for j = -r, r do
        if math.max(math.abs(i), math.abs(j)) == r then
          local p = { x = center.x + i * step, y = center.y + j * step }
          local dd = dist_sq(p, center)
          if dd <= limit and (not best or dd < best_d) and M.box_free(c, car, p, half) then best, best_d = p, dd end
        end
      end
    end
  end
  return best
end

local function blocked_result(c, car, hit, goal)
  c.riding_state = { acceleration = defines.riding.acceleration.braking, direction = defines.riding.direction.straight }
  return {
    status = "failed",
    detail = string.format(
      "stopped the %s at (%.1f, %.1f): your %s at (%.1f, %.1f) is in the way and I won't drive through it — "
      .. "the way to (%.1f, %.1f) is blocked for the vehicle; walk instead or pick a goal with a clear lane",
      car.name, car.position.x, car.position.y, hit.name, hit.position.x, hit.position.y, goal.x, goal.y),
    blocked = { name = hit.name, x = hit.position.x, y = hit.position.y },
  }
end

local function wedged_result(c, car, hit)
  c.riding_state = { acceleration = defines.riding.acceleration.braking, direction = defines.riding.direction.straight }
  return {
    status = "failed",
    detail = string.format(
      "the %s at (%.1f, %.1f) is wedged right beside your %s at (%.1f, %.1f): it can't drive off without scraping "
      .. "it, so I won't move it — exit_vehicle and walk, or move that %s",
      car.name, car.position.x, car.position.y, hit.name, hit.position.x, hit.position.y, hit.name),
    blocked = { name = hit.name, x = hit.position.x, y = hit.position.y },
    wedged = true,
  }
end

local function touched_result(c, car, hit)
  c.riding_state = { acceleration = defines.riding.acceleration.braking, direction = defines.riding.direction.straight }
  return {
    status = "failed",
    detail = string.format(
      "stopped the %s at (%.1f, %.1f) at once: it bumped your %s at (%.1f, %.1f) and I won't push on — "
      .. "check that %s, then walk or drive from open ground",
      car.name, car.position.x, car.position.y, hit.name, hit.position.x, hit.position.y, hit.name),
    blocked = { name = hit.name, x = hit.position.x, y = hit.position.y },
    wedged = true,
  }
end

local function fuel_car(c, car)
  local has = false
  pcall(function()
    has = car.burner.currently_burning ~= nil or car.burner.inventory.get_item_count() > 0
  end)
  if has then return true end
  for _, item in ipairs(c.get_main_inventory().get_contents()) do
    local inserted = 0
    pcall(function()
      local proto = prototypes.item[item.name]
      if proto.fuel_value and proto.fuel_value > 0
        and compat.burner_accepts(car.burner.fuel_categories, proto) then
        inserted = car.burner.inventory.insert({ name = item.name, count = math.min(item.count, 10) })
      end
    end)
    if inserted > 0 then
      c.remove_item({ name = item.name, count = inserted })
      return true
    end
  end
  return false
end

function M.start(task)
  local c = companion.require_companion()
  local t = task.target
  if type(t) ~= "table" or type(t.x) ~= "number" or type(t.y) ~= "number" then
    error("drive_to requires target = {x, y}")
  end
  task.arrive_within = math.max(tonumber(task.arrive_within) or ARRIVE_DEFAULT, 2)

  local d = { phase = "drive" }
  if not c.vehicle then
    local best, best_d
    for _, e in ipairs(vision.filter_known(c.surface.find_entities_filtered({
      type = "car",
      position = c.position,
      radius = BOARD_SEARCH_RADIUS,
    }), c.surface, c.force)) do
      if e.valid and not e.get_driver() then
        local dd = dist_sq(e.position, c.position)
        if not best or dd < best_d then best, best_d = e, dd end
      end
    end
    if not best then
      error(string.format(
        "no free car within %d tiles — craft/place one first, or just ask me to walk", BOARD_SEARCH_RADIUS))
    end
    d.phase = "board"
    d.car = best
  end
  task._drv = d
end

function M.tick(task)
  local c = companion.get()
  if not c then
    return { status = "failed", detail = "the companion character is gone" }
  end
  local d = task._drv

  if d.phase == "board" then
    local car = d.car
    if not (car and car.valid) then
      return { status = "failed", detail = "the car disappeared before I could get in" }
    end
    local reached = approach.ensure(task, c, car.position, 3)
    if type(reached) == "table" then return reached end
    if reached ~= "ok" then return nil end
    if not fuel_car(c, car) then
      return {
        status = "failed",
        detail = "the car has no fuel and I carry none — hand me some coal (or wood) and ask again",
      }
    end
    car.set_driver(c)
    if c.vehicle ~= car then
      return { status = "failed", detail = "couldn't get into the car — is someone else driving it?" }
    end
    d.phase = "drive"
    return nil
  end

  local car = c.vehicle
  if not car then
    return { status = "failed", detail = "I'm not in a vehicle anymore" }
  end
  local r = M.follow_route(c, car, task, d)
  if r == "arrived" then
    local where = ""
    if d.goal_moved then
      where = string.format(", the nearest open spot by (%.1f, %.1f) (that is built over)", task.target.x, task.target.y)
    end
    return {
      status = "done",
      detail = string.format(
        "parked at (%.1f, %.1f)%s — still at the wheel; exit_vehicle when you want me out",
        car.position.x, car.position.y, where),
    }
  end
  return r
end

-- ------------------------------------------------------------ the route

-- The pathfinder's box for a vehicle: a square as long as the vehicle on
-- every side, plus clearance, so the route keeps the vehicle clear of
-- buildings in any orientation it takes in a turn. `relax` 2 and 3 are
-- slimmer squares (as wide as the vehicle plus clearance) for when the full
-- one finds no way: tight turns among buildings are then left to the guard.
local function route_half(car, relax)
  local hl, hw = half_size(car)
  if relax == 3 then return hw + 0.2 end
  if relax == 2 then return hw + PATH_CLEARANCE end
  return math.max(hw, hl) + PATH_CLEARANCE
end
local MAX_RELAX = 3

function M.route_box(car, relax)
  local half = route_half(car, relax)
  return { { -half, -half }, { half, half } }
end

-- The leg out to an open spot is routed with ever slimmer boxes: as wide as
-- the vehicle, then narrower (the guard keeps the real vehicle off buildings).
local function escape_half(car, level)
  local _, hw = half_size(car)
  if level == 1 then return hw + 0.1 end
  if level == 2 then return 0.5 end
  return 0.25
end
local ESCAPE_LEVELS = 3

local function spot_str(p)
  return string.format("(%.1f, %.1f)", p.x, p.y)
end

local function boxed_in(c, car)
  M.brake(c)
  return { status = "failed", detail = string.format(
    "the %s at (%.1f, %.1f) is boxed in: no open spot for it within %d tiles (buildings, trees, water or cliffs "
    .. "all around), and I won't drive through them — exit_vehicle and walk out, or clear a lane for it",
    car.name, car.position.x, car.position.y, ESCAPE_RADIUS) }
end

-- The route's goal: the target, or the nearest open spot by it when the
-- target is built over beyond arrive_within (a drill field, the spawn area).
local function route_goal(c, car, task, d)
  if d.goal then return d.goal end
  local t = task.target
  local half = route_half(car, 1)
  local spot = M.free_spot(c, car, t, half, task.arrive_within)
    or M.free_spot(c, car, t, half, GOAL_SEARCH, GOAL_SEARCH_STEP)
  if spot and math.sqrt(dist_sq(spot, t)) > task.arrive_within then
    d.goal, d.goal_moved = spot, true
  else
    d.goal = { x = t.x, y = t.y }
  end
  return d.goal
end

local function ask(c, car, task, d, spec)
  d.route = d.route or {}
  d.path, d.wp = nil, nil
  d.requests = (d.requests or 0) + 1
  spec.collision_mask = car.prototype.collision_mask
  spec.force = car.force
  spec.entity_to_ignore = car
  walk.request_custom(d.route, c, spec, task.id)
  d.phase = "waiting"
end

-- Ask for the next route: the leg out to an open spot if the vehicle stands
-- where the route's box doesn't fit, else the route itself from the open
-- spot at (or right by) the vehicle. Returns a failure table or nil.
local function request_route(c, car, task, d)
  if d.escape then
    local half = escape_half(car, d.escape.level)
    if d.escape.probe then
      -- a slim route toward the goal itself: the leg out ends where it first has room
      ask(c, car, task, d, {
        bounding_box = { { -half, -half }, { half, half } },
        start = car.position, goal = route_goal(c, car, task, d), radius = task.arrive_within,
        pathfind_flags = { cache = false, prefer_straight_paths = true },
      })
      return nil
    end
    ask(c, car, task, d, {
      bounding_box = { { -half, -half }, { half, half } },
      start = car.position, goal = d.escape.to, radius = ESCAPE_ARRIVE,
      pathfind_flags = { cache = false },
    })
    return nil
  end
  if math.abs(car.speed or 0) < 0.01 then
    local w = M.wedged(c, car)
    if w then return wedged_result(c, car, w) end
  end
  -- a leg out just ended by its checked open waypoint: the route starts
  -- there (a whole-tile search from where the vehicle stopped can miss a
  -- clear strip only as wide as the box)
  local spot, open = nil, d.open
  d.open = nil
  if open and dist_sq(open, car.position) <= START_SNAP * START_SNAP
    and M.box_free(c, car, open, route_half(car, 1)) then
    spot = { x = open.x, y = open.y }
  end
  spot = spot or M.free_spot(c, car, car.position, route_half(car, 1), ESCAPE_RADIUS)
  if not spot then return boxed_in(c, car) end
  if math.sqrt(dist_sq(spot, car.position)) > START_SNAP then
    d.escapes = (d.escapes or 0) + 1
    if d.escapes > MAX_ESCAPES then
      M.brake(c)
      return { status = "failed", detail = string.format(
        "couldn't get the %s at (%.1f, %.1f) out to open ground (nearest open spot %s) without touching your "
        .. "buildings — clear a lane to it, or exit_vehicle and walk",
        car.name, car.position.x, car.position.y, spot_str(spot)) }
    end
    d.escape = { probe = true, spot = spot, level = 1 }
    return request_route(c, car, task, d)
  end
  d.start = spot
  local goal = route_goal(c, car, task, d)
  ask(c, car, task, d, {
    bounding_box = M.route_box(car, d.relax),
    start = spot, goal = goal, radius = task.arrive_within,
    path_resolution_modifier = d.coarse and -2 or 0,
    pathfind_flags = { cache = false, prefer_straight_paths = true },
  })
  return nil
end

local function no_route(c, car, task, d, why)
  if d.escape and d.escape.probe then
    -- no slim route toward the goal: a leg to the nearest open spot instead
    d.escape = { to = d.escape.spot, level = 1 }
    return request_route(c, car, task, d)
  end
  if d.escape then
    -- the leg out: a slimmer box, then a direct hop (guarded) to the spot
    if d.escape.level < ESCAPE_LEVELS then
      d.escape.level = d.escape.level + 1
      return request_route(c, car, task, d)
    end
    if math.sqrt(dist_sq(car.position, d.escape.to)) <= DIRECT_MAX_DIST then
      d.phase = "direct"
      d.steer, d.gear = nil, nil -- steering and gear for this hop, not the last route's
      return nil
    end
    M.brake(c)
    return { status = "failed", detail = string.format(
      "%s for the %s from (%.1f, %.1f) out to the nearest open spot %s — clear a lane to it, or exit_vehicle and walk",
      why, car.name, car.position.x, car.position.y, spot_str(d.escape.to)) }
  end
  local goal = d.goal or task.target
  local dist = math.sqrt(dist_sq(d.start or car.position, goal))
  if not d.coarse and dist > 40 and (d.relax or 1) == 1 then
    d.coarse = true
    return request_route(c, car, task, d)
  end
  if (d.relax or 1) < MAX_RELAX then
    -- a slimmer box finds the narrower gaps; the guard still watches
    d.relax, d.coarse = (d.relax or 1) + 1, false
    return request_route(c, car, task, d)
  end
  if math.sqrt(dist_sq(car.position, goal)) <= DIRECT_MAX_DIST then
    d.phase = "direct" -- a short hop: steer straight, the guard still watches
    d.steer, d.gear = nil, nil
    return nil
  end
  M.brake(c)
  local from = ""
  if d.start and math.sqrt(dist_sq(d.start, car.position)) > 0.1 then
    from = " (from the open spot " .. spot_str(d.start) .. ")"
  end
  return { status = "failed", detail = string.format(
    "%s for the %s from (%.1f, %.1f)%s to (%.1f, %.1f) that keeps clear of your buildings, water and cliffs — "
    .. "I won't drive straight through. Walk instead, or drive in legs over open ground",
    why, car.name, car.position.x, car.position.y, from, task.target.x, task.target.y) }
end

-- The first waypoint of a slim route (within ESCAPE_CUT_WAYPOINTS) with room
-- for the full route box, or nil.
function M.cut_at_open(c, car, path)
  local half = route_half(car, 1)
  for i = 1, math.min(#path, ESCAPE_CUT_WAYPOINTS) do
    if M.box_free(c, car, path[i], half) then return i end
  end
  return nil
end

-- 1 = drive forward, -1 = back up: a leg out whose way (its first point at
-- least LOOKAHEAD off) lies more than BACK_ANGLE turns off the nose.
function M.leg_gear(car, path)
  local pos, target = car.position, path[#path]
  for _, p in ipairs(path) do
    if dist_sq(pos, p) >= LOOKAHEAD * LOOKAHEAD then target = p break end
  end
  local diff = (desired_orientation(pos, target) - (car.orientation or 0) + 0.5) % 1 - 0.5
  return math.abs(diff) > BACK_ANGLE and -1 or 1
end

-- Where the current leg ends: the open spot of a leg out, else the route's goal.
local function leg_goal(task, d)
  if d.escape then return d.escape.to, ESCAPE_ARRIVE end
  return d.goal or task.target, task.arrive_within
end

-- The current leg is done: after a leg out, the route itself (next tick).
local function leg_arrived(d)
  if d.escape then
    d.open = d.escape.to -- checked: the full route box fits there
    d.escape = nil
    d.phase = "drive"
    d.steer, d.gear = nil, nil
    return true
  end
  return false
end

-- Steer one tick along the current leg: backwards on a backed leg out.
local function drive_leg(c, car, goal, arrive, d, opts)
  if d.escape and d.gear == -1 then return M.steer_back(c, car, goal, arrive, d.steer, opts) end
  return M.steer(c, car, goal, arrive, d.steer, opts)
end

-- One tick of drive_to once seated: ask for a route, then steer along it
-- with a short look-ahead; a blocked lane or a lost route asks again.
function M.follow_route(c, car, task, d)
  if d.phase == "drive" then
    if math.sqrt(dist_sq(car.position, task.target)) <= task.arrive_within then
      d.phase = "direct"
    else
      local f = request_route(c, car, task, d)
      if f then return f end
    end
  end

  if d.phase == "waiting" then
    M.brake(c)
    local res = walk.take_path_result(d.route)
    if not res then
      if game.tick - (d.route.request_tick or game.tick) > PATH_WATCHDOG_TICKS then
        return no_route(c, car, task, d, "the pathfinder didn't answer")
      end
      return nil
    end
    if res.try_again_later then
      d.retries = (d.retries or 0) + 1
      if d.retries > 10 then return no_route(c, car, task, d, "the pathfinder stayed busy") end
      return request_route(c, car, task, d)
    end
    if not res.path or #res.path == 0 then
      local r = no_route(c, car, task, d, "found no route")
      if d.phase ~= "direct" then return r end
    else
      local path = res.path
      if d.escape and d.escape.probe then
        local cut = M.cut_at_open(c, car, path)
        if not cut then
          d.escape = { to = d.escape.spot, level = 1 }
          return request_route(c, car, task, d)
        end
        local legpath = {}
        for i = 1, cut do legpath[i] = path[i] end
        path = legpath
        d.escape = { to = path[cut], level = 1 }
      end
      d.path, d.wp, d.phase = path, 1, "route"
      d.progress_wp, d.progress_tick = nil, nil
      d.steer = {}
      d.gear = d.escape and M.leg_gear(car, path) or nil
    end
  end

  local goal, arrive = leg_goal(task, d)
  if d.phase == "direct" then
    if not d.steer then
      d.steer = {}
      d.gear = d.escape and M.leg_gear(car, { goal }) or nil
    end
    local r = drive_leg(c, car, goal, arrive, d, d.escape and { pass_through = true, final = task.target } or nil)
    if r == "arrived" and leg_arrived(d) then return nil end
    if type(r) == "table" and r.status == "failed" and d.escape then
      r.detail = r.detail .. string.format(
        " (it was on its way out to the nearest open spot %s; clear that lane, or exit_vehicle and walk)",
        spot_str(d.escape.to))
    end
    return r
  end

  -- phase "route": pure pursuit along the waypoints
  local path, pos = d.path, car.position
  while d.wp < #path and dist_sq(pos, path[d.wp]) < LOOKAHEAD * LOOKAHEAD do
    d.wp = d.wp + 1
  end
  if d.wp ~= d.progress_wp then
    d.progress_wp, d.progress_tick = d.wp, game.tick
  end
  local r
  if d.wp >= #path then
    r = drive_leg(c, car, goal, arrive, d, d.escape and { pass_through = true, final = task.target } or nil)
    if r == "arrived" and leg_arrived(d) then return nil end
  elseif dist_sq(pos, path[d.wp]) > (LOOKAHEAD + OFF_ROUTE) ^ 2
    or game.tick - d.progress_tick > NO_PROGRESS_TICKS then
    -- swung wide, or circling without reaching the next waypoint: a fresh
    -- route from here
    d.off_route = (d.off_route or 0) + 1
    if d.off_route > MAX_OFF_ROUTE then
      M.brake(c)
      return { status = "failed", detail = string.format(
        "kept losing the route — the %s at (%.1f, %.1f) can't follow it (too tight for its turning circle?); "
        .. "walk instead, or drive in shorter legs", car.name, pos.x, pos.y) }
    end
    M.brake(c)
    d.escape = nil
    return request_route(c, car, task, d)
  else
    r = drive_leg(c, car, path[d.wp], 1, d, { pass_through = true, final = task.target })
    if r == "arrived" then r = nil end
  end
  if type(r) == "table" and r.status == "failed" and (d.repaths or 0) < MAX_REPATHS
    and not r.wedged and not r.detail:find("out of fuel", 1, true) then
    -- blocked, stuck or off the route: a fresh route from here
    d.repaths = (d.repaths or 0) + 1
    M.brake(c)
    d.escape = nil
    return request_route(c, car, task, d)
  end
  return r
end

-- An unexpected stop right after driving: it hit something. If that is an
-- own building, the drive ends at once instead of pushing on (pushing at a
-- standstill keeps damaging it). Returns the building, or nil.
local function contact(c, car, d)
  local acc = defines.riding.acceleration
  if d.cmd_tick and game.tick - d.cmd_tick <= 2 and math.abs(d.cmd_speed or 0) > 0.015
    and math.abs(car.speed) < 0.002 and (d.cmd_acc == acc.accelerating or d.cmd_acc == acc.reversing) then
    d.cmd_tick = nil
    return M.touching(c, car)
  end
  return nil
end

-- Set the driver's riding state, but never turn into an own building: a
-- turn that would swing the body into one is driven straight instead.
-- Remembers the command for the contact check on the next tick.
local function ride(c, car, d, a, dir)
  local acc, rdir = defines.riding.acceleration, defines.riding.direction
  if dir ~= rdir.straight then
    local speed = car.speed
    if a == acc.reversing and speed > -0.01 then speed = -0.01 end
    if a == acc.accelerating and speed < 0.01 and speed > -0.01 then speed = 0.01 end
    if M.turn_blocker(c, car, dir == rdir.right and 1 or -1, speed) then dir = rdir.straight end
  end
  c.riding_state = { acceleration = a, direction = dir }
  d.cmd_acc, d.cmd_speed, d.cmd_tick = a, car.speed, game.tick
end

-- One tick of driving `car` toward `goal`: continuous steering, braking near
-- the goal, reversing when stuck, never into an own building. `d` keeps the
-- state between ticks. Returns "arrived" once stopped within arrive_within
-- (opts.pass_through: as soon as it is within, still rolling — for route
-- waypoints; opts.final names the real destination in failures), nil while driving, or a {status = "failed"} table; a failure
-- caused by an own building carries `blocked = {name, x, y}`. Shared with
-- vehicle combat (vehicle_fight.lua).
function M.steer(c, car, goal, arrive_within, d, opts)
  local acc = defines.riding.acceleration
  local rdir = defines.riding.direction
  local pos = car.position
  local dist = math.sqrt(dist_sq(pos, goal))
  local speed_tps = math.abs(car.speed) * 60 -- tiles per second

  local bumped = contact(c, car, d)
  if bumped then return touched_result(c, car, bumped) end

  if dist <= arrive_within then
    if opts and opts.pass_through then return "arrived" end
    if math.abs(car.speed) < 0.01 then
      ride(c, car, d, acc.nothing, rdir.straight)
      return "arrived"
    end
    ride(c, car, d, acc.braking, rdir.straight)
    return nil
  end

  -- Wedged beside a building: any move scrapes it.
  if math.abs(car.speed) < 0.01 then
    local w = M.wedged(c, car)
    if w then return wedged_result(c, car, w) end
  end

  -- Steering: shortest signed turn toward the goal.
  local diff = (desired_orientation(pos, goal) - car.orientation + 0.5) % 1 - 0.5
  local steer = rdir.straight
  if diff > 0.01 then
    steer = rdir.right
  elseif diff < -0.01 then
    steer = rdir.left
  end

  -- Rolling backwards (after a reverse maneuver) toward a building: stop.
  if car.speed < -0.01 and not d.reverse_until and M.blocker(c, car, -1, M.stopping_distance(speed_tps)) then
    ride(c, car, d, acc.braking, steer)
    return nil
  end

  -- Reverse maneuver in progress? Backing up is guarded like driving on.
  if d.reverse_until then
    if game.tick < d.reverse_until then
      local hit = M.blocker(c, car, -1, M.stopping_distance(speed_tps))
      if not hit then
        ride(c, car, d, acc.reversing, d.reverse_straight and rdir.straight or steer)
        return nil
      end
      d.reverse_until, d.reverse_straight = nil, nil
      if math.abs(car.speed) > 0.01 then
        ride(c, car, d, acc.braking, steer)
        return nil
      end
      return blocked_result(c, car, hit, (opts and opts.final) or goal)
    end
    d.reverse_until, d.reverse_straight = nil, nil
  end

  -- Stuck detection (accelerating but not moving = wall, water edge, or no fuel).
  if not d.last_tick then
    d.last_tick = game.tick
    d.last_pos = { x = pos.x, y = pos.y }
  elseif game.tick - d.last_tick >= STUCK_CHECK_TICKS then
    if dist_sq(pos, d.last_pos) < STUCK_EPSILON_SQ then
      local fuel_left = 1
      pcall(function()
        fuel_left = car.burner.inventory.get_item_count()
          + (car.burner.currently_burning and 1 or 0)
      end)
      if fuel_left == 0 then
        ride(c, car, d, acc.nothing, rdir.straight)
        return { status = "failed", detail = "the vehicle ran out of fuel on the way — bring fuel and ask again" }
      end
      d.reversals = (d.reversals or 0) + 1
      local behind = M.blocker(c, car, -1, GUARD_MIN_AHEAD)
      if d.reversals <= 2 and not behind then
        d.reverse_until = game.tick + REVERSE_TICKS
      else
        ride(c, car, d, acc.nothing, rdir.straight)
        local ahead = M.blocker(c, car, 1, GUARD_MIN_AHEAD)
        if ahead or behind then return blocked_result(c, car, ahead or behind, (opts and opts.final) or goal) end
        return {
          status = "failed",
          detail = string.format(
            "the vehicle is stuck at (%.1f, %.1f), %.0f tiles from the goal — something big is in the way; I can walk instead",
            pos.x, pos.y, dist),
        }
      end
    elseif dist_sq(pos, d.last_pos) > 25 then
      d.reversals = 0 -- real progress: forgive earlier bumps
    end
    d.last_tick = game.tick
    d.last_pos = { x = pos.x, y = pos.y }
  end

  -- Throttle: brake for sharp turns at speed and when ~1s from the goal.
  local a = acc.accelerating
  -- brake only while actually moving: braking from a standstill just short
  -- of arrive_within left the vehicle parked there and "stuck" (0.3.5 fix)
  if not (opts and opts.pass_through) and dist < math.max(arrive_within + 1, speed_tps) and speed_tps > 1.5 then
    a = acc.braking
  elseif math.abs(diff) > 0.15 and speed_tps > 8 then
    a = acc.braking
  end
  -- Among own buildings: no faster than the vehicle can turn tightly. And
  -- never faster than a turn that still reaches the goal: otherwise it
  -- circles a point inside its turning circle forever (a tank at speed needs
  -- 15+ tiles to turn around).
  local cap = speed_cap(c, car, d)
  local reach = M.reach_speed(car, dist, diff)
  if reach then cap = math.min(cap or math.huge, reach) end
  if cap and speed_tps > cap then
    a = speed_tps > cap * 1.3 and acc.braking or acc.nothing
  end

  -- The guard: an own building in the lane ahead within stopping distance.
  if car.speed > 0.001 or a == acc.accelerating then
    local hit = M.blocker(c, car, 1, M.stopping_distance(speed_tps))
    if hit then
      if car.speed > 0.01 then
        ride(c, car, d, acc.braking, steer)
        return nil
      end
      -- standing in front of it: back off straight (guarded) to get room to
      -- turn, twice at most, else give up here
      d.reversals = (d.reversals or 0) + 1
      if d.reversals <= 2 and not M.blocker(c, car, -1, GUARD_MIN_AHEAD) then
        d.reverse_until = game.tick + REVERSE_TICKS
        d.reverse_straight = true
        ride(c, car, d, acc.reversing, rdir.straight)
        return nil
      end
      return blocked_result(c, car, hit, (opts and opts.final) or goal)
    end
  end
  ride(c, car, d, a, steer)
  return nil
end

-- One tick of backing `car` toward `goal` (a leg out whose way lies behind
-- the vehicle): the rear steers toward it, the lane behind is guarded like
-- the lane ahead in steer, and so are turns, wedging and bumps. Same results
-- as steer.
function M.steer_back(c, car, goal, arrive_within, d, opts)
  local acc = defines.riding.acceleration
  local rdir = defines.riding.direction
  local pos = car.position
  local dist = math.sqrt(dist_sq(pos, goal))
  local speed_tps = math.abs(car.speed) * 60

  local bumped = contact(c, car, d)
  if bumped then return touched_result(c, car, bumped) end

  if dist <= arrive_within then
    if opts and opts.pass_through then return "arrived" end
    if math.abs(car.speed) < 0.01 then
      ride(c, car, d, acc.nothing, rdir.straight)
      return "arrived"
    end
    ride(c, car, d, acc.braking, rdir.straight)
    return nil
  end

  if math.abs(car.speed) < 0.01 then
    local w = M.wedged(c, car)
    if w then return wedged_result(c, car, w) end
  end

  -- the rear points at the goal; turning right turns the vehicle (and so its
  -- rear) clockwise whichever way it rolls
  local diff = (desired_orientation(pos, goal) - (car.orientation + 0.5) + 0.5) % 1 - 0.5
  local steer = rdir.straight
  if diff > 0.01 then
    steer = rdir.right
  elseif diff < -0.01 then
    steer = rdir.left
  end

  if not d.last_tick then
    d.last_tick, d.last_pos = game.tick, { x = pos.x, y = pos.y }
  elseif game.tick - d.last_tick >= STUCK_CHECK_TICKS then
    if dist_sq(pos, d.last_pos) < STUCK_EPSILON_SQ then
      ride(c, car, d, acc.nothing, rdir.straight)
      local behind = M.blocker(c, car, -1, GUARD_MIN_AHEAD)
      if behind then return blocked_result(c, car, behind, (opts and opts.final) or goal) end
      return { status = "failed", detail = string.format(
        "the vehicle is stuck backing up at (%.1f, %.1f), %.0f tiles from the goal — something big is in the way",
        pos.x, pos.y, dist) }
    end
    d.last_tick, d.last_pos = game.tick, { x = pos.x, y = pos.y }
  end

  local a = acc.reversing
  if car.speed > 0.01 then
    a = acc.braking -- still rolling forward: stop first
  elseif not (opts and opts.pass_through) and dist < math.max(arrive_within + 1, speed_tps) and speed_tps > 1.5 then
    a = acc.braking
  elseif math.abs(diff) > 0.15 and speed_tps > 8 then
    a = acc.braking
  end
  local cap = speed_cap(c, car, d)
  local reach = M.reach_speed(car, dist, diff)
  if reach then cap = math.min(cap or math.huge, reach) end
  if cap and speed_tps > cap and a == acc.reversing then
    a = speed_tps > cap * 1.3 and acc.braking or acc.nothing
  end

  if car.speed < -0.001 or a == acc.reversing then
    local hit = M.blocker(c, car, -1, M.stopping_distance(speed_tps))
    if hit then
      if math.abs(car.speed) > 0.01 then
        ride(c, car, d, acc.braking, steer)
        return nil
      end
      return blocked_result(c, car, hit, (opts and opts.final) or goal)
    end
  end
  ride(c, car, d, a, steer)
  return nil
end

-- The job ended early (cancelled, failed): retire a pending route request and
-- brake if still at the wheel.
function M.stop(task)
  local d = task._drv
  if d and d.route then walk.forget(d.route) end
  local c = companion.get()
  if c and c.valid and c.vehicle then M.brake(c) end
end

-- Stop the vehicle (brake, no steering).
function M.brake(c)
  pcall(function()
    c.riding_state = { acceleration = defines.riding.acceleration.braking, direction = defines.riding.direction.straight }
  end)
end

-- rpc: exit_vehicle (instant)
function M.exit(_)
  local c = companion.require_companion()
  if not c.vehicle then
    error("I'm not in a vehicle")
  end
  local name = c.vehicle.name
  c.driving = false
  return { exited = name, position = { x = c.position.x, y = c.position.y } }
end

return M
