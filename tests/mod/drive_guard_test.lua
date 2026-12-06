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
  count_tiles_filtered = function() return 0 end, -- no water here (an unreadable count is not open ground)
  request_path = function(spec)
    requests[#requests + 1] = spec
    return #requests
  end,
}

local c = { valid = true, name = "character", type = "character", force = pf, surface = surface,
  position = { x = 0, y = 0 } }
local car = add({ name = "tank", type = "car", force = pf, position = { x = 0, y = 0 }, orientation = 0, speed = 0,
  prototype = { collision_box = { left_top = { x = -0.9, y = -1.3 }, right_bottom = { x = 0.9, y = 1.3 } },
    collision_mask = VEHICLE_MASK, rotation_speed = 0.0035, tank_driving = true },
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
  local r
  for _ = 1, 6 do -- the full box, then slimmer ones
    answer(#requests, nil)
    r = drive.tick(task)
    if r then break end
  end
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
  building("small-electric-pole", 0, -2)
  for _ = 1, 4 do -- the full box, then slimmer ones
    answer(#requests, nil)
    drive.tick(task)
    if task._drv.phase == "direct" then break end
  end
  check(c.riding_state.acceleration == acc.reversing, "drive_to: direct hop still won't ram a pole")
end

do -- circling without reaching the next waypoint (already facing it, so no shunting): a fresh route after 10 s
  reset(0, 0, 0.25, 0)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 6, 0 }, { 6, -58 } })
  drive.tick(task)
  local before = #requests
  game.tick = game.tick + 11 * 60
  drive.tick(task)
  check(#requests == before + 1, "drive_to: no waypoint reached for 10 s -> a new route")
end

do -- the same, not facing the waypoint: it shunts toward it first; a vehicle that doesn't turn (it stands
  -- here) uses up the moves for it, and then the fresh route comes as before, no failure
  reset(0, 0, 0, 0)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 6, 0 }, { 6, -58 } })
  drive.tick(task)
  local before = #requests
  game.tick = game.tick + 11 * 60
  local r
  for _ = 1, 2000 do
    r = drive.tick(task)
    if r or #requests > before then break end
    game.tick = game.tick + 1
  end
  check(r == nil and #requests == before + 1, "drive_to: no waypoint reached, not facing it -> in the end a new route ("
    .. tostring(r and r.detail) .. ")")
  check(task._drv.shunt_total == 5, "drive_to: ... after its 5 shunting moves (" .. tostring(task._drv.shunt_total) .. ")")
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

-- ------------------------------------------------------------ #47: out of a dense base
-- A tank parked right beside a pole line found no route at all: the route's
-- box (as long as the vehicle on every side) already overlaps the pole where
-- the vehicle stands, and the engine pathfinder refuses a blocked start.
local ROUTE_HALF = drive.route_box(car)[2][1]
local function d2(p, q) return math.sqrt((p.x - q.x) ^ 2 + (p.y - q.y) ^ 2) end

do -- the open-spot search
  reset(0, 0, 0, 0)
  check(drive.box_free(c, car, { x = 0, y = 0 }, ROUTE_HALF), "box_free: open ground (the vehicle itself doesn't count)")
  building("medium-electric-pole", 0.1, -1.2)
  building("medium-electric-pole", 0.1, 1.2)
  building("transport-belt", 3, 0, 0.4, BELT_MASK)
  check(not drive.box_free(c, car, { x = 0, y = 0 }, ROUTE_HALF), "box_free: a pole in the box")
  check(drive.box_free(c, car, { x = 0, y = 0 }, 0.5), "box_free: ... but not in a smaller one")
  local p = drive.free_spot(c, car, { x = 0, y = 0 }, ROUTE_HALF, 12)
  check(p and drive.box_free(c, car, p, ROUTE_HALF) and d2(p, { x = 0, y = 0 }) <= 2.5,
    "free_spot: the nearest open spot, beside the pole line (" .. (p and (p.x .. "," .. p.y) or "none") .. ")")
end

do -- free_spot ranks by real distance across rings and keeps to the radius
  reset(0, 0, 0, 0)
  local o = { x = 50, y = 50 }
  for i = -3, 3 do -- every spot out to ring 3 taken, but the corner (3, 3)
    for j = -3, 3 do
      if not (i == 3 and j == 3) then building("pipe", o.x + i, o.y + j) end
    end
  end
  local p = drive.free_spot(c, car, o, 0.4, 12)
  check(p and math.abs(d2(p, o) - 4) < 1e-9,
    "free_spot: a ring-4 spot 4 tiles off beats the ring-3 corner 4.2 off (" .. (p and (p.x .. "," .. p.y) or "none") .. ")")
  p = drive.free_spot(c, car, o, 0.4, 3.5)
  check(p == nil, "free_spot: nothing within the radius -> none (the corner lies 4.2 off)")
end

do -- start blocked: a slim route toward the goal, cut where the full box first fits; then the route from there
  reset(0, 0, 0, 0)
  building("medium-electric-pole", -1.4, 0.6) -- poles at both flanks: no room for the route's box here
  building("medium-electric-pole", 1.4, 0.6)
  local task = seated_task(0, -60)
  drive.tick(task)
  check(#requests == 1, "escape: one request")
  local q = requests[1]
  check(q.start.x == 0 and q.start.y == 0 and q.goal.y == -60, "escape: a route from where the vehicle stands toward the goal")
  check(q.bounding_box[2][1] < ROUTE_HALF, "escape: with a smaller box than the route's (" .. q.bounding_box[2][1] .. ")")
  check(q.collision_mask == VEHICLE_MASK and q.entity_to_ignore == car, "escape: still with the vehicle's mask")
  answer(1, { { 0, 0 }, { 0, -1 }, { 0, -2 }, { 0, -3 }, { 0, -10 }, { 0, -58 } })
  drive.tick(task)
  local d = task._drv
  check(d.phase == "route" and #d.path == 3 and d.escape and d.escape.to.y == -2,
    "escape: the leg ends at the first waypoint with room for the full box")
  check(d.gear == 1 and c.riding_state.acceleration == acc.accelerating, "escape: the way lies ahead, so it drives forward")
  car.position = { x = 0, y = -2 }
  drive.tick(task) -- leg done
  drive.tick(task) -- the real route
  local m = requests[#requests]
  check(#requests == 2 and m.start.x == 0 and m.start.y == -2 and m.goal.y == -60
    and m.bounding_box[2][1] == ROUTE_HALF, "escape: then the full route from there")
end

do -- the way out lies behind (a lane its own width, no room to turn): back out
  reset(0, 0, 0, 0)
  building("medium-electric-pole", -1.4, -0.6)
  building("medium-electric-pole", 1.4, -0.6)
  local task = seated_task(0, 60)
  drive.tick(task)
  answer(1, { { 0, 0 }, { 0, 1 }, { 0, 2 }, { 0, 3 }, { 0, 4 }, { 0, 58 } })
  drive.tick(task)
  local d = task._drv
  check(d.escape and d.escape.to.y == 2 and d.gear == -1, "back out: the leg lies behind -> backed")
  check(c.riding_state.acceleration == acc.reversing, "back out: reverses toward it")
  building("pipe", 0, 2.1) -- now something right behind
  car.speed = 0
  local r = drive.steer_back(c, car, { x = 0, y = 4 }, 1, {})
  check(type(r) == "table" and has(r.detail, "pipe"), "back out: never into a building behind")
end

do -- no slim route toward the goal: a leg to the nearest open spot, slimmer still, then a guarded direct hop
  reset(0, 0, 0, 0)
  building("medium-electric-pole", -1.4, 0.6)
  building("medium-electric-pole", 1.4, 0.6)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, nil) -- no slim route to the goal
  drive.tick(task)
  local q = requests[#requests]
  check(#requests == 2 and not (q.goal.y == -60) and drive.box_free(c, car, q.goal, ROUTE_HALF)
    and d2(q.goal, { x = 0, y = 0 }) > 1, "escape: then a leg to the nearest open spot")
  local halves = { q.bounding_box[2][1] }
  for _ = 1, 5 do
    answer(#requests, nil)
    drive.tick(task)
    if task._drv.phase ~= "waiting" then break end
    halves[#halves + 1] = requests[#requests].bounding_box[2][1]
  end
  check(#halves >= 2 and halves[#halves] < halves[1], "escape: no path -> asks again with a smaller box")
  check(task._drv.phase == "direct", "escape: no path at all -> a direct hop to the nearby spot (guarded)")
  local spot = task._drv.escape.to
  check(spot.y < 0 and task._drv.gear == 1 and c.riding_state.acceleration == acc.accelerating,
    "escape: the direct hop drives off toward the spot ahead while its lane is clear")
  building("small-electric-pole", 0, -2.1) -- now a pole in that lane, just past the nose
  game.tick = game.tick + 1
  drive.tick(task)
  check(c.riding_state.acceleration ~= acc.accelerating,
    "escape: ... and never accelerates into a pole in its lane")
end

do -- a repath that ends in a direct hop out picks the gear for that hop, not the old route's
  reset(0, 0, 0, 0)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 0, -10 }, { 0, -58 } })
  drive.tick(task) -- driving the route forward
  check(task._drv.phase == "route" and task._drv.steer and not task._drv.gear, "repath: on the route, forward")
  building("medium-electric-pole", -1.4, -0.6) -- the way out now lies behind
  building("medium-electric-pole", 1.4, -0.6)
  game.tick = game.tick + 11 * 60 -- no progress: a fresh route, which must start with a leg out
  drive.tick(task)
  check(task._drv.escape and task._drv.escape.probe, "repath: the start is blocked -> a leg out")
  for _ = 1, 5 do
    answer(#requests, nil)
    drive.tick(task)
    if task._drv.phase == "direct" then break end
  end
  local d = task._drv
  check(d.phase == "direct" and d.escape and d.escape.to.y > 0, "repath: no path out -> a direct hop to the spot behind")
  check(d.gear == -1 and c.riding_state.acceleration == acc.reversing,
    "repath: the direct hop backs out (gear " .. tostring(d.gear) .. ")")
end

do -- a finished leg out starts the route at its checked waypoint, not a whole-tile search from where it stopped
  reset(0, 0, 0, 0)
  for i = 0, 110 do -- corridor walls: the route's box fits only on the corridor's centre line
    building("stone-wall", -2.0, 3 - 0.3 * i)
    building("stone-wall", 2.0, 3 - 0.3 * i)
  end
  building("medium-electric-pole", -1.4, 0.6) -- no room at the start
  building("medium-electric-pole", 1.4, 0.6)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 0, -1 }, { 0, -2 }, { 0, -3 }, { 0, -10 }, { 0, -58 } })
  drive.tick(task)
  check(task._drv.escape and task._drv.escape.to.y == -2, "leg out: ends at the first waypoint with room")
  car.position = { x = 0.4, y = -1.3 } -- within reach of it, off the centre line
  drive.tick(task) -- leg done
  drive.tick(task) -- the route
  local m = requests[#requests]
  check(m.start.x == 0 and m.start.y == -2 and m.bounding_box[2][1] == ROUTE_HALF and m.goal.y == -60,
    "leg out: the full route starts at the checked waypoint (" .. m.start.x .. "," .. m.start.y .. ")")
end

do -- boxed in: no open spot anywhere near -> an honest failure with what to do
  reset(0, 0, 0, 0)
  for i = 0, 27 do -- poles every 1.2 tiles, none touching the tank itself
    for j = 0, 27 do
      local x, y = -16.2 + 1.2 * i, -16.2 + 1.2 * j
      if math.abs(x) > 1.25 or math.abs(y) > 1.6 then building("small-electric-pole", x, y) end
    end
  end
  local task = seated_task(0, -60)
  local r = drive.tick(task)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "boxed in") and has(r.detail, "exit_vehicle"),
    "boxed in: fails saying so and how to get out ('" .. tostring(r and r.detail) .. "')")
  check(#requests == 0 and c.riding_state.acceleration == acc.braking, "boxed in: nothing asked, nothing driven")
end

do -- the goal itself is built over: drive to the nearest open spot by it
  reset(0, 0, 0, 0)
  building("electric-mining-drill", 0, -60, 4)
  local task = seated_task(0, -60)
  drive.tick(task)
  local q = requests[1]
  check(q.start.x == 0 and q.start.y == 0, "built-over goal: the route starts at the vehicle")
  check(not (q.goal.x == 0 and q.goal.y == -60) and drive.box_free(c, car, q.goal, ROUTE_HALF),
    "built-over goal: the route ends at an open spot by it")
  car.position = { x = q.goal.x, y = q.goal.y } -- (driven there)
  answer(1, { { q.goal.x, q.goal.y } })
  local r
  for _ = 1, 3 do r = drive.tick(task) if r then break end end
  check(type(r) == "table" and r.status == "done" and has(r.detail, "nearest open spot"),
    "built-over goal: parks there and says so ('" .. tostring(r and r.detail) .. "')")
end

do -- no route with the full box: a slimmer one (the guard still watches)
  reset(0, 0, 0, 0)
  local task = seated_task(0, -30)
  drive.tick(task)
  answer(#requests, nil)
  drive.tick(task)
  check(#requests == 2 and requests[2].bounding_box[2][1] < ROUTE_HALF, "relax: no route -> a slimmer box")
  check(requests[2].bounding_box[2][1] > 0.9, "relax: ... still wider than the vehicle")
end

-- ------------------------------------------------------------ #47: the body guard
-- Seen live: a tank parked 0.06 tiles beside a pole backed off straight (the
-- lanes only look ahead and behind), the engine's motion drifted a little off
-- its heading, it scraped the pole and kept pushing until the pole died.
do -- wedged beside a building: don't move at all, say why
  reset(0, 0, 0, 0)
  local pole = building("medium-electric-pole", 1.11, 0.3) -- 0.06 tiles off the flank
  check(drive.wedged(c, car) == pole, "wedged: a pole right beside the flank")
  local task = seated_task(0, -60)
  local r = drive.tick(task)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "wedged") and has(r.detail, "exit_vehicle")
    and r.blocked and r.blocked.name == "medium-electric-pole", "wedged: drive_to refuses, naming the pole")
  check(#requests == 0 and c.riding_state.acceleration == acc.braking, "wedged: nothing asked, nothing driven")
  local r2 = drive.steer(c, car, { x = 0, y = -40 }, 3, {})
  check(type(r2) == "table" and r2.wedged and c.riding_state.acceleration == acc.braking,
    "wedged: steer (vehicle combat too) won't move it either")
  reset(0, 0, 0, 0)
  building("medium-electric-pole", 1.3, 0.3) -- 0.25 tiles off
  check(drive.wedged(c, car) == nil, "wedged: ... a pole a quarter tile off is not")
  reset(0, 0, 0, 0)
  building("medium-electric-pole", 0, -1.6) -- ahead of the nose: the lanes' business
  check(drive.wedged(c, car) == nil, "wedged: ... nor one ahead of the nose")
end

do -- the live pose: a tank heading west-south-west, the pole off its flank
  reset(180.3671875, -40.6875, 0.67302573402412, 0)
  local pole = building("medium-electric-pole", 180.5, -39.5)
  check(drive.wedged(c, car) == pole, "wedged: the live pose (tank at (180.4, -40.7), pole at (180.5, -39.5))")
end

do -- a turn that swings the body into a building is driven straight instead
  reset(0, 0, 0, 0)
  local pole = building("medium-electric-pole", 1.3, 1.2) -- beside the right rear, a quarter tile off
  check(drive.turn_blocker(c, car, -1, 0.01) == pole, "turn guard: turning left swings the rear into the pole")
  check(drive.turn_blocker(c, car, 1, 0.01) == nil, "turn guard: turning right swings it away")
  drive.steer(c, car, { x = -20, y = -5 }, 3, {})
  check(c.riding_state.direction == defines.riding.direction.straight
    and c.riding_state.acceleration == acc.accelerating, "turn guard: wants left, drives straight on")
  drive.steer(c, car, { x = 20, y = -5 }, 3, {})
  check(c.riding_state.direction == defines.riding.direction.right, "turn guard: a turn away is steered")
end

do -- the turn guard checks the body all through the turn, not just where it ends up
  reset(0, 0, 0, 0)
  -- just off the left rear: turning right while rolling north, the rear swings
  -- over it mid-turn, but the body has moved on past it 8 ticks later
  local pole = building("small-electric-pole", -0.975, 1.025, 0.05)
  check(drive.turn_blocker(c, car, 1, 0.04) == pole, "turn guard: the swept body mid-turn hits the pole")
  check(drive.turn_blocker(c, car, -1, 0.04) == nil, "turn guard: turning the other way doesn't")
end

do -- an unexpected stop against a building: stop at once, don't push on
  reset(0, 0, 0, 0)
  local d = {}
  car.speed = 0.04
  drive.steer(c, car, { x = 0, y = -40 }, 3, d) -- driving on
  game.tick = game.tick + 1
  car.speed = 0 -- the engine stopped it: it hit something
  building("small-electric-pole", 1.0, 0) -- touching the flank
  local r = drive.steer(c, car, { x = 0, y = -40 }, 3, d)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "bumped") and has(r.detail, "small-electric-pole"),
    "contact: an unexpected stop at a pole ends the drive ('" .. tostring(r and r.detail) .. "')")
  check(c.riding_state.acceleration == acc.braking, "contact: and brakes")
end

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
else
  print("all drive guard tests passed")
  os.exit(0)
end
