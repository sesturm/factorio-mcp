-- Offline tests for #59: drive_to shunts through corners tighter than the
-- vehicle's turning circle. A slim route through a dense base had corners
-- the vehicle couldn't sweep between buildings: it missed the waypoint, asked
-- for a new route, missed again and gave up. Now it stops at such a corner
-- and turns in short guarded moves at crawl speed, backward and forward, at
-- most 5 per corner and 30 per drive, and says how many it used.
--
-- The vehicle is driven by a small physics stub that follows the turning
-- rules measured in Factorio 2.1: a tank (tank controls) turns
-- rotation_speed per tick whichever way it rolls, even standing; a car turns
-- only while rolling, rotation_speed * sqrt(|speed|) per tick, and backing up
-- with the wheel to the right turns it counter-clockwise. A body that would
-- overlap a building is stopped where it is and the contact is recorded as
-- damage.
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
  direction = { north = 0, east = 4, south = 8, west = 12 },
}
_G.game = { tick = 0 }
_G.log = function() end
_G.prototypes = { entity = {}, item = {} }

local VEHICLE_MASK = { layers = { object = true, player = true, train = true, water_tile = true } }
local BUILDING_MASK = { layers = { object = true, item = true } }

local pf = { name = "player" }
local world, requests = {}, {}
local function add(t)
  t.valid = true
  world[#world + 1] = t
  return t
end
local function building(name, x, y, half)
  half = half or 0.5
  return add({ name = name, type = name, force = pf, position = { x = x, y = y }, health = 100,
    bounding_box = { left_top = { x = x - half, y = y - half }, right_bottom = { x = x + half, y = y + half } },
    prototype = { collision_mask = BUILDING_MASK } })
end
local function within(e, area)
  local lt, rb = area[1], area[2]
  local b = e.bounding_box
  if not b then return e.position.x >= lt[1] and e.position.x <= rb[1] and e.position.y >= lt[2] and e.position.y <= rb[2] end
  return b.right_bottom.x >= lt[1] and b.left_top.x <= rb[1] and b.right_bottom.y >= lt[2] and b.left_top.y <= rb[2]
end
local surface = {
  find_entities_filtered = function(o)
    local out = {}
    for _, e in ipairs(world) do
      local ok = e.valid and (not o.force or e.force == o.force) and (not o.type or e.type == o.type)
      if ok and o.area then ok = within(e, o.area) end
      if ok and o.position then
        ok = (e.position.x - o.position.x) ^ 2 + (e.position.y - o.position.y) ^ 2 <= (o.radius or 1) ^ 2
      end
      if ok then out[#out + 1] = e end
    end
    return out
  end,
  count_tiles_filtered = function() return 0 end,
  request_path = function(spec)
    requests[#requests + 1] = spec
    return #requests
  end,
}

local c = { valid = true, name = "character", type = "character", force = pf, surface = surface,
  position = { x = 0, y = 0 } }
local TANK = { collision_box = { left_top = { x = -0.9, y = -1.3 }, right_bottom = { x = 0.9, y = 1.3 } },
  collision_mask = VEHICLE_MASK, rotation_speed = 0.0035, tank_driving = true }
local CAR = { collision_box = { left_top = { x = -0.7, y = -1 }, right_bottom = { x = 0.7, y = 1 } },
  collision_mask = VEHICLE_MASK, rotation_speed = 0.015, tank_driving = false }
local car = add({ name = "tank", type = "car", force = pf, position = { x = 0, y = 0 }, orientation = 0, speed = 0,
  prototype = TANK, burner = { inventory = { get_item_count = function() return 10 end } } })
c.vehicle = car
car.get_driver = function() return c end

package.loaded["scripts.companion"] = {
  require_companion = function() return c end, get = function() return c end, context = function() return "tester" end,
}
package.loaded["scripts.vision"] = { filter_known = function(l) return l end, check_walk_goal = function() end }
package.loaded["scripts.compat"] = { burner_accepts = function() return true end }
package.loaded["scripts.actions.approach"] = { ensure = function() return "ok" end }

local walk = require("scripts.actions.walk")
local drive = require("scripts.actions.drive")
local acc = defines.riding.acceleration
local rdir = defines.riding.direction

local function reset(proto, x, y, orientation)
  for i = #world, 1, -1 do if world[i] ~= car then table.remove(world, i) end end
  car.prototype = proto or TANK
  car.name = car.prototype == CAR and "car" or "tank"
  car.position = { x = x or 0, y = y or 0 }
  car.orientation = orientation or 0
  car.speed = 0
  c.riding_state = nil
  requests = {}
  game.tick = game.tick + 1000
end

-- ------------------------------------------------------------ the physics stub
local function heading(o)
  local a = o * 2 * math.pi
  return math.sin(a), -math.cos(a)
end
local function body(x, y, o)
  local b = car.prototype.collision_box
  local fx, fy = heading(o)
  return { cx = x, cy = y, fx = fx, fy = fy, half_len = b.right_bottom.y, half_w = b.right_bottom.x }
end
local hits = {}
local function overlapping(x, y, o)
  local rect = body(x, y, o)
  for _, e in ipairs(world) do
    if e ~= car and e.valid then
      local lt, rb = e.bounding_box.left_top, e.bounding_box.right_bottom
      if drive.lane_hits_box(rect, lt.x, lt.y, rb.x, rb.y) then return e end
    end
  end
  return nil
end
local log_ = {}
local function physics()
  local rs = c.riding_state or { acceleration = acc.nothing, direction = rdir.straight }
  log_[#log_ + 1] = { a = rs.acceleration, d = rs.direction, v = car.speed, o = car.orientation,
    x = car.position.x, y = car.position.y, tick = game.tick }
  local v = car.speed
  if rs.acceleration == acc.accelerating then v = math.min(v + 0.002, 0.2)
  elseif rs.acceleration == acc.reversing then v = math.max(v - 0.002, -0.08)
  elseif rs.acceleration == acc.braking then v = v > 0 and math.max(0, v - 0.006) or math.min(0, v + 0.006)
  else v = v > 0 and math.max(0, v - 0.0005) or math.min(0, v + 0.0005) end
  local turn = rs.direction == rdir.right and 1 or rs.direction == rdir.left and -1 or 0
  local rot = car.prototype.rotation_speed
  local o = car.orientation
  if car.prototype.tank_driving then
    o = o + turn * rot
  elseif v ~= 0 then
    o = o + (v > 0 and turn or -turn) * rot * math.sqrt(math.abs(v))
  end
  o = o % 1
  local fx, fy = heading(o)
  local x, y = car.position.x + fx * v, car.position.y + fy * v
  local hit = overlapping(x, y, o)
  if hit then
    hits[#hits + 1] = hit.name .. string.format(" at (%.1f, %.1f)", hit.position.x, hit.position.y)
    car.speed = 0
  else
    car.position, car.orientation, car.speed = { x = x, y = y }, o, v
  end
  game.tick = game.tick + 1
end

local function answer(id, path)
  local wps = {}
  for i, p in ipairs(path) do wps[i] = { position = { x = p[1], y = p[2] } } end
  walk.on_path_finished({ id = id, path = wps })
end

local function seated_task(tx, ty)
  local task = { id = 59, target = { x = tx, y = ty }, arrive_within = 3 }
  drive.start(task)
  return task
end

-- Run drive_to with the physics until it ends (or `max` ticks), answering
-- every route request with `route`; `hook(tick)` may change the world.
local function run(task, route, max, hook)
  hits, log_ = {}, {}
  local answered = 0
  for i = 1, max or 6000 do
    if #requests > answered then
      answered = #requests
      answer(answered, route)
    end
    local r = drive.tick(task)
    if r then return r, i end
    if hook then hook(i) end
    physics()
  end
  return nil
end

-- Moves while the vehicle shunts: runs of crawl commands that start from a
-- standstill after it first stood near `at`, and end in a standstill again
-- (the crawl on out of the corner rolls straight into the drive).
local function moves_near(at, radius)
  local runs, started, cur = {}, false, nil
  for i, e in ipairs(log_) do
    local near = (e.x - at.x) ^ 2 + (e.y - at.y) ^ 2 <= radius * radius
    if not started and near and math.abs(e.v) < 0.003 then started = true end
    if started then
      local driving = e.a == acc.accelerating or e.a == acc.reversing
      if driving and not cur and math.abs(e.v) < 0.003 then
        cur = { gear = e.a == acc.accelerating and 1 or -1, dirs = {}, last = i }
        runs[#runs + 1] = cur
      elseif e.a == acc.braking and cur then
        cur = nil -- a move ends braking
      end
      if cur and e.a ~= acc.braking then cur.dirs[e.d] = true cur.last = i end
    end
  end
  local out = {}
  for _, r in ipairs(runs) do
    local stopped -- nil: the drive ended braking after it
    for j = r.last + 1, #log_ do
      local e = log_[j]
      if math.abs(e.v) < 0.003 then stopped = true break end
      if e.a == acc.accelerating or e.a == acc.reversing then stopped = false break end
    end
    if stopped ~= false then out[#out + 1] = r end
  end
  return out
end

-- An L-shaped lane of 1x1 walls: north from y = 8 to a junction at the
-- origin, then east to x = 12; the vehicle starts on open ground south of
-- it. `w` is the lane's width.
local function l_lane(w)
  local h = w / 2
  for y = -h - 0.5, 8, 1 do building("stone-wall", -h - 0.5, y) end -- west side
  for x = -h - 0.5, 12, 1 do building("stone-wall", x, -h - 0.5) end -- north side
  for y = h + 0.5, 8, 1 do building("stone-wall", h + 0.5, y) end -- east side of the north lane
  for x = h + 1.5, 12, 1 do building("stone-wall", x, h + 0.5) end -- south side of the east lane
end
local L_ROUTE = {}
for y = 16, 1, -1 do L_ROUTE[#L_ROUTE + 1] = { 0, y } end
for x = 0, 20 do L_ROUTE[#L_ROUTE + 1] = { x, 0 } end
local function as_path(route)
  local p = {}
  for i, q in ipairs(route) do p[i] = { x = q[1], y = q[2] } end
  return p
end

-- ------------------------------------------------------------ turning behaviour (user story 16)
do
  reset(TANK)
  check(drive.rotation_sense(car, 1, -0.02) == 1, "tank: backing up with the wheel right still turns clockwise")
  reset(CAR)
  check(drive.rotation_sense(car, 1, -0.02) == -1, "car: backing up with the wheel right turns counter-clockwise")
  check(drive.rotation_sense(car, 1, 0.02) == 1, "car: forward right turns clockwise")
  check(drive.steer_for(car, 1, -1) == -1, "car: to turn clockwise backing up it steers left (counter-steering)")
  reset(TANK)
  check(drive.steer_for(car, 1, -1) == 1, "tank: to turn clockwise backing up it steers right")
  local unknown = { collision_box = TANK.collision_box, collision_mask = VEHICLE_MASK, rotation_speed = 0.0035 }
  reset(unknown)
  check(drive.rotation_sense(car, 1, -0.02) == nil and drive.steer_for(car, 1, -1) == nil,
    "unknown controls: the turn backing up is unknown (no steering backward)")
end

do -- the turn guard follows the way a car really turns backing up
  reset(CAR)
  -- right beside the front left corner: a clockwise turn backing up swings the nose away from it, a
  -- counter-clockwise one into it
  -- just off the right rear: backing up, a counter-clockwise turn swings the rear east into it
  local pole = building("small-electric-pole", 0.87, 0.9, 0.05)
  check(drive.turn_blocker(c, car, 1, -0.05) == pole, "car guard: backing up steering right swings the rear into the pole")
  check(drive.turn_blocker(c, car, -1, -0.05) == nil, "car guard: steering left backing up swings it away")
  reset(TANK)
  building("small-electric-pole", 1.07, 1.2, 0.05)
  check(drive.turn_blocker(c, car, 1, -0.05) == nil, "tank guard: backing up steering right turns clockwise, away")
end

do -- a car turns wider the faster it rolls: among buildings it is capped lower than a tank's rate would allow
  reset(CAR)
  local cap = drive.turn_speed(car)
  check(cap < 3, "car: capped to the speed of a 2-tile turn (" .. string.format("%.2f", cap) .. " tiles/s)")
  reset(TANK)
  check(math.abs(drive.turn_speed(car) - 0.0035 * 2 * math.pi * 2 * 60) < 1e-9, "tank: cap unchanged")
end

-- ------------------------------------------------------------ corner detection (user story 3)
do
  reset(TANK, 0, 8, 0)
  l_lane(3.4)
  local k = drive.next_corner(c, car, as_path(L_ROUTE), 9)
  check(k and math.abs(k.at.x) <= 1 and math.abs(k.at.y) <= 1.5,
    "corner: a 90° corner in a lane a little wider than the tank is found (" .. (k and (k.at.x .. "," .. k.at.y) or "none") .. ")")
  check(k and math.abs(k.heading - 0.25) < 0.02, "corner: the next stretch heads east")
  reset(TANK, 0, 8, 0)
  check(drive.next_corner(c, car, as_path(L_ROUTE), 9) == nil, "corner: the same corner on open ground is swept in one turn")
  reset(TANK, 0, 8, 0)
  l_lane(3.4)
  local bend = {}
  for i = 0, 12 do bend[#bend + 1] = { x = 0, y = 12 - i } end
  for i = 1, 8 do bend[#bend + 1] = { x = i * 0.27, y = -i } end -- ~15° to the right
  check(drive.next_corner(c, car, bend, 1) == nil, "corner: a gentle bend is no corner")
end

-- ------------------------------------------------------------ the manoeuvre
do -- a tank through a 90° corner in a lane just wider than it: stops, shunts, faces east, arrives, no damage
  reset(TANK, 0, 16, 0)
  l_lane(3.4)
  local task = seated_task(20, 0)
  local r = run(task, L_ROUTE, 8000)
  check(r and r.status == "done", "tank L: arrives ('" .. tostring(r and r.detail) .. "')")
  check(#hits == 0, "tank L: touched nothing (" .. table.concat(hits, "; ") .. ")")
  local moves = moves_near({ x = 0, y = 0 }, 1.6)
  check(#moves >= 1, "tank L: turned in shunting moves (" .. #moves .. ")")
  check(r and r.shunt_moves == #moves and has(r.detail, "after " .. #moves .. " shunting move"),
    "tank L: the report states the moves used (" .. tostring(r and r.shunt_moves) .. ")")
  local alternate = true
  for i = 2, #moves do if moves[i].gear == moves[i - 1].gear and moves[i].dirs[rdir.straight] == nil then alternate = false end end
  check(alternate, "tank L: turning moves alternate forward and back")
  local back_ok = true
  for _, m in ipairs(moves) do if m.gear == -1 and m.dirs[rdir.left] then back_ok = false end end
  check(back_ok, "tank L: backing up it steers into the turn (right), as tank controls turn")
end

do -- a car through the same kind of corner: backing up it counter-steers
  reset(CAR, 0, 16, 0)
  l_lane(3.0)
  local task = seated_task(20, 0)
  local r = run(task, L_ROUTE, 8000)
  check(#hits == 0, "car L: touched nothing (" .. table.concat(hits, "; ") .. ")")
  local moves = moves_near({ x = 0, y = 0 }, 1.6)
  local back, wrong = 0, false
  for _, m in ipairs(moves) do
    if m.gear == -1 then
      back = back + 1
      if m.dirs[rdir.right] then wrong = true end
    end
  end
  check(r and r.status == "done", "car L: arrives ('" .. tostring(r and r.detail) .. "')")
  check(back >= 1 and not wrong, "car L: backing up it steers left to keep turning clockwise (" .. back .. " back moves)")
end

do -- each move only where its own lane is clear: at this corner the tank first backs up (tank L above);
  -- with a pole right behind its tail it goes forward first instead
  local function first_move(with_pole)
    reset(TANK, 0, 16, 0)
    l_lane(3.4)
    local task = seated_task(20, 0)
    local placed
    local r = run(task, L_ROUTE, 8000, function()
      if with_pole and not placed and car.position.y < 0.6 then
        -- crawling up to the corner: a pole just behind where its tail will stop
        placed = building("small-electric-pole", 0, 2.15, 0.15)
      end
    end)
    local moves = moves_near({ x = 0, y = 0 }, 1.6)
    return moves[1] and moves[1].gear, r
  end
  local free = first_move(false)
  local gear, r = first_move(true)
  check(free == -1, "lane guard: with the lane behind clear, the first move backs up")
  check(gear == 1, "lane guard: with a pole right behind, the first move goes forward")
  check(#hits == 0, "lane guard: touched nothing (" .. table.concat(hits, "; ") .. ")")
  check(r ~= nil, "lane guard: the drive still ends ('" .. tostring(r and r.detail) .. "')")
end

do -- a building appearing between two moves stops the next move
  reset(TANK, 0, 16, 0)
  l_lane(3.4)
  local task = seated_task(20, 0)
  local placed, first_end
  local r = run(task, L_ROUTE, 8000, function()
    local d = task._drv
    if not placed and d.shunt and d.shunt.moves == 1 and d.shunt.stage ~= "move" then
      -- the first move is over: block both ways out of the corner
      local fx, fy = heading(car.orientation)
      building("small-electric-pole", car.position.x - fx * 1.6, car.position.y - fy * 1.6, 0.15)
      building("small-electric-pole", car.position.x + fx * 1.6, car.position.y + fy * 1.6, 0.15)
      placed = true
      first_end = #log_
    end
  end)
  local moved_after = false
  if first_end then
    for i = first_end + 2, #log_ do
      local e = log_[i]
      if e.a == acc.accelerating or e.a == acc.reversing then moved_after = true end
    end
  end
  check(placed and not moved_after, "between moves: poles placed after the first move -> no further move")
  check(#hits == 0, "between moves: touched nothing")
  check(r and r.status == "failed", "between moves: the drive ends ('" .. tostring(r and r.detail) .. "')")
end

do -- turned at the corner, but the lane on is too narrow for the drive's guard: it stops there and says so
  reset(CAR, 0, 16, 0)
  l_lane(2.6)
  local task = seated_task(20, 0)
  local r = run(task, L_ROUTE, 8000)
  check(r and r.status == "failed" and has(r.detail, "it turned, but the way on along the next stretch is too narrow")
    and has(r.detail, "shunting at the corner at ("), "narrow way on: fails at the corner ('" .. tostring(r and r.detail) .. "')")
  check(#hits == 0 and c.riding_state.acceleration == acc.braking, "narrow way on: braked, nothing touched")
end

do -- no move left, but the bend still to go is gentler than a corner: on along the route, guarded as
  -- before; still a corner's worth to go: it gives up there and says so
  local function decide(orientation)
    reset(TANK, 0, 0, orientation)
    local fx, fy = heading(orientation)
    building("small-electric-pole", fx * 1.6, fy * 1.6, 0.15)
    building("small-electric-pole", -fx * 1.6, -fy * 1.6, 0.15)
    local d = { phase = "shunt", shunt_total = 2, shunt = { kind = "corner", at = { x = 0, y = -1 }, heading = 0,
      wp = 2, resume = 3, moves = 2, stage = "decide", stage_tick = game.tick, moved_tick = game.tick,
      approached = true } }
    return drive.shunt_tick(c, car, d), d
  end
  local r = decide(0.965)
  check(r == "stuck", "no move left, a gentle bend to go: on along the route ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  r = decide(0.85)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "no shunting move left"),
    "no move left, a corner to go: gives up ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  check(#hits == 0, "no move left: touched nothing")
end

-- ------------------------------------------------------------ limits (user stories 10-13)
do -- a corner it can't turn within 5 moves: stops, the job fails naming where, the corner, the wall and the count
  local slow = { collision_box = TANK.collision_box, collision_mask = VEHICLE_MASK, rotation_speed = 0.0002,
    tank_driving = true }
  reset(slow, 0, 16, 0)
  l_lane(3.4)
  local task = seated_task(20, 0)
  local r = run(task, L_ROUTE, 20000)
  local moves = moves_near(r and r.shunt and r.shunt.corner or { x = 0, y = 0 }, 2)
  check(r and r.status == "failed" and has(r.detail, "out of shunting moves for this corner (5)"),
    "limit per corner: fails saying so ('" .. tostring(r and r.detail) .. "')")
  check(#moves == 5, "limit per corner: exactly 5 moves (" .. #moves .. ")")
  check(r and has(r.detail, "stopped the tank at (") and has(r.detail, "the corner at (")
    and has(r.detail, "stone-wall at (") and has(r.detail, "5 shunting moves there"),
    "limit per corner: names position, corner, nearest building and moves")
  check(r and r.blocked and r.blocked.name == "stone-wall" and r.shunt and r.shunt.moves == 5,
    "limit per corner: carries the blocker and the count")
  check(c.riding_state.acceleration == acc.braking and #hits == 0, "limit per corner: braked, nothing touched")
end

do -- 30 moves per drive, all corners together
  local slow = { collision_box = TANK.collision_box, collision_mask = VEHICLE_MASK, rotation_speed = 0.0002,
    tank_driving = true }
  reset(slow, 0, 16, 0)
  l_lane(3.4)
  local task = seated_task(20, 0)
  task._drv.shunt_total = 28 -- 28 moves at earlier corners of this drive
  local r = run(task, L_ROUTE, 20000)
  local moves = moves_near(r and r.shunt and r.shunt.corner or { x = 0, y = 0 }, 2)
  check(r and r.status == "failed" and has(r.detail, "out of shunting moves for this drive (30)"),
    "limit per drive: fails saying so ('" .. tostring(r and r.detail) .. "')")
  check(#moves == 2 and r.shunt and r.shunt.moves == 30, "limit per drive: 2 more moves, 30 in all")
end

-- ------------------------------------------------------------ the reactive trigger (user story 4)
do -- a missed waypoint: shunt toward it before asking for a new route
  reset(TANK, 0, 0, 0)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 0, -1 }, { 6, -1 }, { 6, -58 } })
  drive.tick(task)
  local before = #requests
  game.tick = game.tick + 11 * 60 -- no waypoint reached for 10 s
  drive.tick(task)
  check(#requests == before, "missed waypoint: no new route yet")
  local a = c.riding_state.acceleration
  check(a == acc.accelerating or a == acc.reversing, "missed waypoint: it shunts toward the waypoint first")
  check(c.riding_state.direction == rdir.right, "missed waypoint: turning toward it (right)")
end

do -- a missed waypoint where no move is clear: the new route as before
  reset(TANK, 0, 0, 0)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 0, -1 }, { 6, -1 }, { 6, -58 } })
  drive.tick(task)
  building("small-electric-pole", 0, -1.6, 0.15) -- just off the nose and the tail
  building("small-electric-pole", 0, 1.6, 0.15)
  local before = #requests
  game.tick = game.tick + 11 * 60
  drive.tick(task)
  check(#requests == before + 1, "missed waypoint, no move clear: asks for a new route")
end

do -- wedged when it would shunt: it doesn't move and says so
  reset(TANK, 0, 0, 0)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 0, -1 }, { 6, -1 }, { 6, -58 } })
  drive.tick(task)
  building("medium-electric-pole", 1.11, 0.3, 0.15) -- 0.06 tiles off the flank
  game.tick = game.tick + 11 * 60
  local r = drive.tick(task)
  check(type(r) == "table" and r.status == "failed" and r.wedged and has(r.detail, "wedged"),
    "wedged: no shunting, the drive ends saying so ('" .. tostring(r and r.detail) .. "')")
  check(c.riding_state.acceleration == acc.braking, "wedged: braked")
end

do -- collision data it can't read: no move can be guarded, so none is made (rule: unknown is not harmless)
  reset(TANK, 0, 0, 0)
  local task = seated_task(0, -60)
  drive.tick(task)
  answer(#requests, { { 0, 0 }, { 0, -1 }, { 6, -1 }, { 6, -58 } })
  drive.tick(task)
  car.prototype = { collision_box = TANK.collision_box, rotation_speed = 0.0035, tank_driving = true }
  game.tick = game.tick + 11 * 60
  local r = drive.tick(task)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "collision data can't be read"),
    "unreadable mask: no shunting move ('" .. tostring(r and r.detail) .. "')")
  check(c.riding_state.acceleration == acc.braking, "unreadable mask: braked")
end

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
else
  print("all drive shunt tests passed")
  os.exit(0)
end
