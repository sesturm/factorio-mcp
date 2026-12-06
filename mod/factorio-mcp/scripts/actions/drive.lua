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
    return {
      status = "done",
      detail = string.format(
        "parked at (%.1f, %.1f) — still at the wheel; exit_vehicle when you want me out",
        car.position.x, car.position.y),
    }
  end
  return r
end

-- ------------------------------------------------------------ the route

-- The pathfinder's box for a vehicle: a square as long as the vehicle on
-- every side, plus clearance, so the route keeps the vehicle clear of
-- buildings in any orientation it takes in a turn.
function M.route_box(car)
  local hl, hw = half_size(car)
  local half = math.max(hw, hl) + PATH_CLEARANCE
  return { { -half, -half }, { half, half } }
end

local function request_route(c, car, task, d)
  d.route = d.route or {}
  d.path, d.wp = nil, nil
  d.requests = (d.requests or 0) + 1
  walk.request_custom(d.route, c, {
    bounding_box = M.route_box(car),
    collision_mask = car.prototype.collision_mask,
    start = car.position,
    goal = task.target,
    force = car.force,
    radius = task.arrive_within,
    entity_to_ignore = car,
    path_resolution_modifier = d.coarse and -2 or 0,
    pathfind_flags = { cache = false, prefer_straight_paths = true },
  }, task.id)
  d.phase = "waiting"
end

local function no_route(c, car, task, d, why)
  local dist = math.sqrt(dist_sq(car.position, task.target))
  if not d.coarse and dist > 40 then
    d.coarse = true
    request_route(c, car, task, d)
    return nil
  end
  if dist <= DIRECT_MAX_DIST then
    d.phase = "direct" -- a short hop: steer straight, the guard still watches
    return nil
  end
  M.brake(c)
  return { status = "failed", detail = string.format(
    "%s for the %s from (%.1f, %.1f) to (%.1f, %.1f) that keeps clear of your buildings, water and cliffs — "
    .. "I won't drive straight through. Walk instead, or drive in legs over open ground",
    why, car.name, car.position.x, car.position.y, task.target.x, task.target.y) }
end

-- One tick of drive_to once seated: ask for a route, then steer along it
-- with a short look-ahead; a blocked lane or a lost route asks again.
function M.follow_route(c, car, task, d)
  if d.phase == "drive" then
    if math.sqrt(dist_sq(car.position, task.target)) <= task.arrive_within then
      d.phase = "direct"
    else
      request_route(c, car, task, d)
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
      request_route(c, car, task, d)
      return nil
    end
    if not res.path or #res.path == 0 then
      local r = no_route(c, car, task, d, "found no route")
      if d.phase ~= "direct" then return r end
    else
      d.path, d.wp, d.phase = res.path, 1, "route"
      d.progress_wp, d.progress_tick = nil, nil
      d.steer = {}
    end
  end

  if d.phase == "direct" then
    d.steer = d.steer or {}
    return M.steer(c, car, task.target, task.arrive_within, d.steer)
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
    r = M.steer(c, car, task.target, task.arrive_within, d.steer)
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
    request_route(c, car, task, d)
    return nil
  else
    r = M.steer(c, car, path[d.wp], 1, d.steer, { pass_through = true, final = task.target })
    if r == "arrived" then r = nil end
  end
  if type(r) == "table" and r.status == "failed" and (d.repaths or 0) < MAX_REPATHS
    and not r.detail:find("out of fuel", 1, true) then
    -- blocked, stuck or off the route: a fresh route from here
    d.repaths = (d.repaths or 0) + 1
    M.brake(c)
    request_route(c, car, task, d)
    return nil
  end
  return r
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

  if dist <= arrive_within then
    if opts and opts.pass_through then return "arrived" end
    if math.abs(car.speed) < 0.01 then
      c.riding_state = { acceleration = acc.nothing, direction = rdir.straight }
      return "arrived"
    end
    c.riding_state = { acceleration = acc.braking, direction = rdir.straight }
    return nil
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
    c.riding_state = { acceleration = acc.braking, direction = steer }
    return nil
  end

  -- Reverse maneuver in progress? Backing up is guarded like driving on.
  if d.reverse_until then
    if game.tick < d.reverse_until then
      local hit = M.blocker(c, car, -1, M.stopping_distance(speed_tps))
      if not hit then
        c.riding_state = { acceleration = acc.reversing, direction = d.reverse_straight and rdir.straight or steer }
        return nil
      end
      d.reverse_until, d.reverse_straight = nil, nil
      if math.abs(car.speed) > 0.01 then
        c.riding_state = { acceleration = acc.braking, direction = steer }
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
        c.riding_state = { acceleration = acc.nothing, direction = rdir.straight }
        return { status = "failed", detail = "the vehicle ran out of fuel on the way — bring fuel and ask again" }
      end
      d.reversals = (d.reversals or 0) + 1
      local behind = M.blocker(c, car, -1, GUARD_MIN_AHEAD)
      if d.reversals <= 2 and not behind then
        d.reverse_until = game.tick + REVERSE_TICKS
      else
        c.riding_state = { acceleration = acc.nothing, direction = rdir.straight }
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
        c.riding_state = { acceleration = acc.braking, direction = steer }
        return nil
      end
      -- standing in front of it: back off straight (guarded) to get room to
      -- turn, twice at most, else give up here
      d.reversals = (d.reversals or 0) + 1
      if d.reversals <= 2 and not M.blocker(c, car, -1, GUARD_MIN_AHEAD) then
        d.reverse_until = game.tick + REVERSE_TICKS
        d.reverse_straight = true
        c.riding_state = { acceleration = acc.reversing, direction = rdir.straight }
        return nil
      end
      return blocked_result(c, car, hit, (opts and opts.final) or goal)
    end
  end
  c.riding_state = { acceleration = a, direction = steer }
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
