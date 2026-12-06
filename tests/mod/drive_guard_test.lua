-- Offline tests for #5: drive_to (and vehicle combat, which steers through
-- drive.steer) never rams the force's own buildings. A tank drove straight
-- through poles and pipes and cut power to a whole block. Now drive_to asks
-- the pathfinder for a route sized for the vehicle, and every steering tick
-- looks along the lane the vehicle sweeps: it brakes in time, backs off once,
-- and otherwise stops and names the building.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end
local function has(s, sub) return type(s) == "string" and string.find(s, sub, 1, true) ~= nil end

_G.storage = { path_requests = {} }
_G.defines = {
  riding = { acceleration = { nothing = 0, accelerating = 1, braking = 2, reversing = 3 },
    direction = { left = 0, straight = 1, right = 2 } },
  direction = { north = 0, northeast = 2, east = 4, southeast = 6, south = 8, southwest = 10, west = 12, northwest = 14 },
}
_G.game = { tick = 0 }
_G.log = function() end
_G.prototypes = { entity = { character = { collision_mask = { layers = { player = true } } } }, item = {} }

local VEHICLE_MASK = { layers = { object = true, player = true, train = true, water_tile = true } }
local BUILDING_MASK = { layers = { object = true, item = true } }
local BELT_MASK = { layers = { transport_belt = true, item = true } }

-- world ---------------------------------------------------------------------
local pf, ef = { name = "player" }, { name = "enemy" }
local world = {}
local requests = {}
local function add(t)
  t.valid = true
  world[#world + 1] = t
  return t
end
local function building(name, x, y, half, mask, force)
  half = half or 0.15
  return add({ name = name, type = name, force = force or pf, position = { x = x, y = y },
    bounding_box = { left_top = { x = x - half, y = y - half }, right_bottom = { x = x + half, y = y + half } },
    prototype = { collision_mask = mask or BUILDING_MASK } })
end
local function overlaps(e, area)
  local lt, rb = area[1], area[2]
  return e.position.x >= lt[1] - 3 and e.position.x <= rb[1] + 3 and e.position.y >= lt[2] - 3 and e.position.y <= rb[2] + 3
end
local surface = {
  find_entities_filtered = function(o)
    local out = {}
    for _, e in ipairs(world) do
      local ok = e.valid and (not o.force or e.force == o.force)
      if ok and o.area then ok = overlaps(e, o.area) end
      if ok and o.position then
        ok = (e.position.x - o.position.x) ^ 2 + (e.position.y - o.position.y) ^ 2 <= (o.radius or 1) ^ 2
      end
      if ok then out[#out + 1] = e end
    end
    return out
  end,
  request_path = function(spec)
    requests[#requests + 1] = spec
    return #requests
  end,
}

local c = { valid = true, name = "character", type = "character", force = pf, surface = surface,
  position = { x = 0, y = 0 } }
local car = add({ name = "tank", type = "car", force = pf, position = { x = 0, y = 0 }, orientation = 0, speed = 0,
  prototype = { collision_box = { left_top = { x = -0.9, y = -1.3 }, right_bottom = { x = 0.9, y = 1.3 } },
    collision_mask = VEHICLE_MASK, rotation_speed = 0.0035 },
  burner = { inventory = { get_item_count = function() return 10 end } } })
c.vehicle = car
car.get_driver = function() return c end

package.loaded["scripts.companion"] = {
  require_companion = function() return c end, get = function() return c end, context = function() return "tester" end,
}
package.loaded["scripts.vision"] = {
  filter_known = function(l) return l end, check_walk_goal = function() end,
}
package.loaded["scripts.compat"] = { burner_accepts = function() return true end }
package.loaded["scripts.actions.approach"] = { ensure = function() return "ok" end }

local walk = require("scripts.actions.walk")
local drive = require("scripts.actions.drive")
local acc = defines.riding.acceleration

local function reset(x, y, orientation, speed)
  for i = #world, 1, -1 do if world[i] ~= car then table.remove(world, i) end end
  car.position = { x = x or 0, y = y or 0 }
  car.orientation = orientation or 0
  car.speed = speed or 0
  c.riding_state = nil
  requests = {}
  game.tick = game.tick + 1000
end

-- ------------------------------------------------------------ geometry
do
  local lane = drive.swept_lane({ x = 0, y = 0 }, 0, 1.3, 0.9, 1, 3, 0.3) -- facing north, 3 tiles past the nose
  check(lane.half_len == 2.15 and math.abs(lane.cy + 2.15) < 1e-9, "lane: centre ahead of the vehicle (north = -y)")
  check(drive.lane_hits_box(lane, -0.2, -4.2, 0.2, -3.8), "lane: a pole 4 tiles ahead is in the lane")
  check(not drive.lane_hits_box(lane, -0.2, -4.6, 0.2, -4.4), "lane: a pole beyond the reach is not")
  check(not drive.lane_hits_box(lane, 1.6, -2.2, 2.0, -1.8), "lane: a pole beside the lane is not")
  check(not drive.lane_hits_box(lane, -0.2, 1.8, 0.2, 2.2), "lane: a pole behind the vehicle is not")
  local back = drive.swept_lane({ x = 0, y = 0 }, 0, 1.3, 0.9, -1, 3, 0.3)
  check(drive.lane_hits_box(back, -0.2, 3.8, 0.2, 4.2), "lane: reversing sweeps behind the vehicle")
  local diag = drive.swept_lane({ x = 0, y = 0 }, 0.125, 1.3, 0.9, 1, 3, 0.3) -- north-east
  check(drive.lane_hits_box(diag, 2.4, -2.8, 2.8, -2.4), "lane: a diagonal lane hits a pole on the diagonal")
  check(not drive.lane_hits_box(diag, 2.4, -0.2, 2.8, 0.2), "lane: ... but not one due east")
  check(drive.stopping_distance(0) == 1 and drive.stopping_distance(10) > 6, "stopping distance grows with speed")
end

-- ------------------------------------------------------------ the guard
do
  reset()
  local pole = building("small-electric-pole", 0, -3)
  building("transport-belt", 0, -2, 0.4, BELT_MASK)
  building("enemy-wall", 0, -1.8, 0.5, BUILDING_MASK, ef)
  building("small-electric-pole", 2.5, -2) -- beside the lane
  check(drive.blocker(c, car, 1, 2) == pole, "blocker: the pole straight ahead (belts, foreign and side entities ignored)")
  check(drive.blocker(c, car, -1, 2) == nil, "blocker: nothing behind")
  check(drive.blocker(c, car, 1, 1) == nil, "blocker: a pole beyond the reach doesn't count yet")
  local ghost = building("entity-ghost", 0, -2.5)
  check(drive.blocker(c, car, 1, 2) == pole, "blocker: ghosts never block")
  ghost.valid = false
end

-- gates: a closed one blocks, a fully open one is a passage (its prototype
-- mask is the closed gate's)
do
  reset()
  local gate = building("gate", 0, -2.5, 0.5)
  gate.opened = false
  gate.is_opened = function() return gate.opened end
  check(drive.blocker(c, car, 1, 2) == gate, "blocker: a closed gate blocks")
  gate.opened = true
  check(drive.blocker(c, car, 1, 2) == nil, "blocker: a fully open gate doesn't")
  local pole = building("small-electric-pole", 0, -3)
  check(drive.blocker(c, car, 1, 2) == pole, "blocker: ... the pole behind the open gate still does")
end

-- moving toward a pole: brake, don't accelerate
do
  reset(0, 0, 0, 0.1) -- 6 tiles/s north
  building("small-electric-pole", 0, -5)
  local r = drive.steer(c, car, { x = 0, y = -40 }, 3, {})
  check(r == nil and c.riding_state.acceleration == acc.braking, "steer: brakes for a pole in the stopping distance")
end

-- open ground at speed: full throttle
do
  reset(0, 0, 0, 0.1)
  local r = drive.steer(c, car, { x = 0, y = -40 }, 3, {})
  check(r == nil and c.riding_state.acceleration == acc.accelerating, "steer: accelerates on open ground")
end

-- standing in front of a pole: back off (guarded) once, then give up naming it
do
  reset(0, 0, 0, 0)
  building("small-electric-pole", 0, -2)
  local d = {}
  local r = drive.steer(c, car, { x = 0, y = -40 }, 3, d)
  check(r == nil and c.riding_state.acceleration == acc.reversing, "steer: standing at a pole it backs off")
  game.tick = game.tick + 50 -- reverse maneuver over, still in front of it
  drive.steer(c, car, { x = 0, y = -40 }, 3, d)
  game.tick = game.tick + 50
  r = drive.steer(c, car, { x = 0, y = -40 }, 3, d)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "small-electric-pole at (0.0, -2.0)")
    and has(r.detail, "won't drive through"), "steer: after backing off twice it stops and names the pole")
  check(r.blocked and r.blocked.name == "small-electric-pole", "steer: the failure carries the blocker")
  check(c.riding_state.acceleration == acc.braking, "steer: and stays braked")
end

-- boxed in: never reverses into a building either
do
  reset(0, 0, 0, 0)
  building("small-electric-pole", 0, -2)
  building("pipe", 0, 2)
  local r = drive.steer(c, car, { x = 0, y = -40 }, 3, {})
  check(type(r) == "table" and has(r.detail, "small-electric-pole"), "steer: front and back blocked -> stops at once")
end

-- reversing toward a building: brake
do
  reset(0, 0, 0, 0)
  building("pipe", 0, 3)
  local d = { reverse_until = game.tick + 30 }
  car.speed = -0.05
  local r = drive.steer(c, car, { x = 0, y = -40 }, 3, d)
  check(r == nil and c.riding_state.acceleration == acc.braking, "steer: a reverse maneuver brakes before a pipe")
end

-- among buildings the speed is capped to tight turns (tank: ~2.6 tiles/s)
do
  reset(0, 0, 0, 0.1) -- 6 tiles/s
  building("assembling-machine-2", 6, 0, 1.4)
  local r = drive.steer(c, car, { x = 0, y = -40 }, 3, {})
  check(r == nil and c.riding_state.acceleration == acc.braking, "steer: too fast among buildings -> slows down")
  reset(0, 0, 0, 0.03) -- 1.8 tiles/s
  building("assembling-machine-2", 6, 0, 1.4)
  drive.steer(c, car, { x = 0, y = -40 }, 3, {})
  check(c.riding_state.acceleration == acc.accelerating, "steer: below the cap it drives on")
end

-- a point inside the turning circle: slow down until it is reachable, even
-- on open ground (else the vehicle circles it forever; seen live with a car)
do
  reset(0, 0, 0, 0.1) -- 6 tiles/s north, a waypoint 4 tiles behind
  drive.steer(c, car, { x = 0, y = 4 }, 1, {}, { pass_through = true })
  check(c.riding_state.acceleration == acc.braking, "steer: a waypoint inside the turning circle -> brake")
  reset(0, 0, 0, 0.1)
  drive.steer(c, car, { x = 0, y = 40 }, 3, {})
  check(c.riding_state.acceleration == acc.accelerating, "steer: a goal far behind is reachable at this speed")
  check(drive.reach_speed(car, 4, 0.25) < drive.reach_speed(car, 40, 0.25), "reach speed grows with distance")
  check(drive.reach_speed(car, 10, 0.001) == nil, "reach speed: no limit straight ahead")
  reset(0, 0, 0, 0.1)
  drive.steer(c, car, { x = 0.5, y = -40 }, 3, {})
  check(c.riding_state.acceleration == acc.accelerating, "steer: a gentle correction keeps the speed")
end

-- ------------------------------------------------------------ drive_to routes
local function seated_task(tx, ty)
  local task = { id = 77, target = { x = tx, y = ty }, arrive_within = 3 }
  drive.start(task)
  return task
end
local function answer(id, path)
  local wps
  if path then
    wps = {}
    for i, p in ipairs(path) do wps[i] = { position = { x = p[1], y = p[2] } } end
  end
  walk.on_path_finished({ id = id, path = wps })
end

do
  reset(0, 0, 0, 0)
  local task = seated_task(0, -60)
  local r = drive.tick(task)
  check(r == nil and #requests == 1, "drive_to: asks the pathfinder first")
  local q = requests[1]
  check(q.collision_mask == VEHICLE_MASK and q.entity_to_ignore == car, "drive_to: with the vehicle's collision mask")
  check(q.bounding_box[2][1] >= 1.3, "drive_to: and a box with clearance (" .. q.bounding_box[2][1] .. ")")
  check(c.riding_state.acceleration == acc.braking, "drive_to: waits for the route standing still")
  -- the route swerves east around a pole line
  answer(1, { { 0, 0 }, { 1, -1 }, { 6, -6 }, { 6, -30 }, { 0, -58 } })
  drive.tick(task)
  check(c.riding_state.acceleration == acc.accelerating and c.riding_state.direction == defines.riding.direction.right,
    "drive_to: steers toward the route's waypoint (east), not straight at the goal")
  check(task._drv.wp >= 3, "drive_to: pursues a waypoint ahead")
end

do -- no route for a long trip: refused, nothing driven
  reset(0, 0, 0, 0)
  local task = seated_task(0, -30)
  drive.tick(task)
  answer(#requests, nil)
  local r = drive.tick(task)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "found no route")
    and has(r.detail, "won't drive straight through"), "drive_to: no route -> refused with the reason")
  check(c.riding_state.acceleration == acc.braking, "drive_to: and the vehicle stays put")
end

do -- a long trip without a route gets a coarse second search first
  reset(0, 0, 0, 0)
  local task = seated_task(0, -200)
  drive.tick(task)
  answer(#requests, nil)
  drive.tick(task)
  check(#requests == 2 and requests[2].path_resolution_modifier == -2, "drive_to: coarse retry for a long trip")
end

do -- a short hop without a route is driven directly, still guarded
  reset(0, 0, 0, 0)
  local task = seated_task(0, -8)
  drive.tick(task)
  answer(#requests, nil)
  building("small-electric-pole", 0, -2)
  drive.tick(task)
  check(c.riding_state.acceleration == acc.reversing, "drive_to: direct hop still won't ram a pole")
end

do -- circling without reaching the next waypoint: a fresh route after 10 s
  reset(0, 0, 0, 0)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 6, 0 }, { 6, -58 } })
  drive.tick(task)
  local before = #requests
  game.tick = game.tick + 11 * 60
  drive.tick(task)
  check(#requests == before + 1, "drive_to: no waypoint reached for 10 s -> a new route")
end

do -- swung off the route: a fresh route from here, and an honest message in the end
  reset(0, 0, 0, 0)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 0, -10 }, { 0, -58 } })
  car.position = { x = 30, y = 0 }
  local before = #requests
  local r = drive.tick(task)
  check(r == nil and #requests == before + 1, "drive_to: off the route -> a new route from here")
  for _ = 1, 8 do
    answer(#requests, { { 0, 0 }, { 0, -10 }, { 0, -58 } })
    r = drive.tick(task)
  end
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "kept losing the route"),
    "drive_to: keeps losing the route -> fails saying so ('" .. tostring(r and r.detail) .. "')")
end

do -- blocked on the route: a fresh route from here, then the blocker is named
  reset(0, 0, 0, 0)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 0, -10 }, { 0, -58 } })
  building("small-electric-pole", 0, -2)
  building("pipe", 0, 2)
  local before = #requests
  local r = drive.tick(task)
  check(r == nil and #requests == before + 1, "drive_to: blocked on the route -> asks for a new one")
  for _ = 1, 3 do
    answer(#requests, { { 0, 0 }, { 0, -10 }, { 0, -58 } })
    drive.tick(task) -- route arrives, steer blocks again
  end
  answer(#requests, { { 0, 0 }, { 0, -10 }, { 0, -58 } })
  r = drive.tick(task)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "small-electric-pole"),
    "drive_to: after a few new routes it gives up naming the pole ('" .. tostring(r and r.detail) .. "')")
  check(has(r.detail, "the way to (0.0, -60.0)"), "drive_to: the failure names the destination, not a waypoint")
end

do -- a job that ends early (cancelled, failed) brakes and retires its pending route request
  reset(0, 0, 0, 0.1)
  local task = seated_task(0, -60)
  drive.tick(task)
  local id = #requests
  check(storage.path_requests[id] ~= nil, "drive_to: the route request is pending")
  c.riding_state = nil
  drive.stop(task)
  check(storage.path_requests[id] == nil, "stop: the pending route request is retired")
  check(c.riding_state and c.riding_state.acceleration == acc.braking, "stop: the vehicle brakes")
  answer(id, { { 0, 0 }, { 0, -58 } })
  check(storage.path_results[id] == nil, "stop: a late answer is not stored for nobody")
end

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
else
  print("all drive guard tests passed")
  os.exit(0)
end
