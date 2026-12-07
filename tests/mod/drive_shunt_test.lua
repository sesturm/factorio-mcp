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
-- Independent of the mod's geometry: the body's four corners against the
-- box, separated on the box's axes or the body's two axes.
local function corners(r)
  local ax, ay = r.fx * r.half_len, r.fy * r.half_len
  local bx, by = -r.fy * r.half_w, r.fx * r.half_w
  return { { r.cx + ax + bx, r.cy + ay + by }, { r.cx + ax - bx, r.cy + ay - by },
    { r.cx - ax - bx, r.cy - ay - by }, { r.cx - ax + bx, r.cy - ay + by } }
end
local function rect_meets_box(r, x1, y1, x2, y2)
  local pts = corners(r)
  local box = { { x1, y1 }, { x2, y1 }, { x2, y2 }, { x1, y2 } }
  for _, axis in ipairs({ { 1, 0 }, { 0, 1 }, { r.fx, r.fy }, { -r.fy, r.fx } }) do
    local amin, amax, bmin, bmax = math.huge, -math.huge, math.huge, -math.huge
    for _, q in ipairs(pts) do
      local v = q[1] * axis[1] + q[2] * axis[2]
      amin, amax = math.min(amin, v), math.max(amax, v)
    end
    for _, q in ipairs(box) do
      local v = q[1] * axis[1] + q[2] * axis[2]
      bmin, bmax = math.min(bmin, v), math.max(bmax, v)
    end
    if amax <= bmin or bmax <= amin then return false end
  end
  return true
end
local function overlapping(x, y, o)
  local rect = body(x, y, o)
  for _, e in ipairs(world) do
    if e ~= car and e.valid then
      local lt, rb = e.bounding_box.left_top, e.bounding_box.right_bottom
      if rect_meets_box(rect, lt.x, lt.y, rb.x, rb.y) then return e end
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

do -- a car turns wider the faster it rolls: corner detection and shunting take the speed of a 2-tile
  -- turn; driving among buildings (and vehicle combat) keeps the caps it had
  reset(CAR)
  local corner = drive.corner_speed and drive.corner_speed(car)
  check(corner and corner < 3, "car: corners are judged at the speed of a 2-tile turn (" .. tostring(corner) .. " tiles/s)")
  check(math.abs(drive.turn_speed(car) - math.min(12, 0.015 * 2 * math.pi * 2 * 60)) < 1e-9,
    "car: the speed cap among buildings is unchanged (" .. drive.turn_speed(car) .. ")")
  check(math.abs(drive.reach_speed(car, 4, 0.25) - math.max(2, 0.8 * 0.015 * 2 * math.pi * 2 * 60)) < 1e-9,
    "car: the reach cap is unchanged")
  reset(TANK)
  check(math.abs(drive.turn_speed(car) - 0.0035 * 2 * math.pi * 2 * 60) < 1e-9, "tank: cap unchanged")
  check(drive.corner_speed and math.abs(drive.corner_speed(car) - drive.turn_speed(car)) < 1e-9,
    "tank: corners are judged at its cap")
end

do -- a car backing up turns against the wheel: the reverse manoeuvre and the leg backing out steer for that
  reset(CAR, 0, 0, 0)
  local d = { reverse_until = game.tick + 30 }
  drive.steer(c, car, { x = 10, y = -10 }, 1, d) -- goal ahead right: the nose turns clockwise
  check(c.riding_state.acceleration == acc.reversing and c.riding_state.direction == rdir.left,
    "car, reverse manoeuvre: backing up it steers left to turn the nose right")
  reset(TANK, 0, 0, 0)
  d = { reverse_until = game.tick + 30 }
  drive.steer(c, car, { x = 10, y = -10 }, 1, d)
  check(c.riding_state.direction == rdir.right, "tank, reverse manoeuvre: steers right")
  reset(CAR, 0, 0, 0)
  drive.steer_back(c, car, { x = -10, y = 10 }, 1, {}) -- behind, to the left of the rear: the body turns clockwise
  check(c.riding_state.acceleration == acc.reversing and c.riding_state.direction == rdir.left,
    "car, backing out: steers left to swing its rear toward the goal")
  reset(TANK, 0, 0, 0)
  drive.steer_back(c, car, { x = -10, y = 10 }, 1, {})
  check(c.riding_state.direction == rdir.right, "tank, backing out: steers right")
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

do -- turned at the corner, but the lane on is too narrow for the drive's guard: the route takes over
  -- (guarded as ever; it names the building in the way or asks for a new route), no shunting failure
  reset(CAR, 0, 16, 0)
  l_lane(2.6)
  local task = seated_task(20, 0)
  local r = run(task, L_ROUTE, 8000)
  check(r and not has(r.detail, "it turned, but") and not has(r.detail, "shunting at the corner"),
    "narrow way on: the route goes on from there ('" .. tostring(r and r.detail) .. "')")
  check(#hits == 0, "narrow way on: nothing touched (" .. table.concat(hits, "; ") .. ")")
end

do -- no move left, but the bend still to go is gentler than a corner: on along the route, guarded as
  -- before; still a corner's worth to go: it gives up there and says so
  local function decide(orientation)
    reset(TANK, 0, 0, orientation)
    local fx, fy = heading(orientation)
    building("small-electric-pole", fx * 1.6, fy * 1.6, 0.15)
    building("small-electric-pole", -fx * 1.6, -fy * 1.6, 0.15)
    local d = { phase = "shunt", shunt_total = 2, shunt = { kind = "corner", at = { x = 0, y = -1 }, heading = 0,
      wp = 2, resume = 3, moves = 2, stage = "decide", stage_tick = game.tick,
      approached = true } }
    return drive.shunt_tick(c, car, d), d
  end
  local r, d = decide(0.965)
  check(r == "stuck", "no move left, a gentle bend to go: on along the route ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  check(d.shunt.moves == 2 and d.shunt_total == 2 and c.riding_state.acceleration == acc.braking,
    "no move left, a gentle bend: no move counted, braked")
  r, d = decide(0.85)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "no shunting move left"),
    "no move left, a corner to go: gives up ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  check(d.shunt.moves == 2 and d.shunt_total == 2 and c.riding_state.acceleration == acc.braking,
    "no move left, a corner to go: no move counted, braked")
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
  check(r and ((r.blocked and r.blocked.name == "stone-wall") or (r.nearest and r.nearest.name == "stone-wall"))
    and r.shunt and r.shunt.moves == 5, "limit per corner: carries the building and the count")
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

-- ------------------------------------------------------------ review fixes
-- A shunting state in a given stage, for driving shunt_tick tick by tick.
local function shunt_state(kind, stage, extra)
  local s = { kind = kind, at = { x = 0, y = -3 }, heading = 0.25, wp = 2, resume = 3, moves = 1, stage = stage,
    stage_tick = game.tick, approached = true }
  for k, v in pairs(extra or {}) do s[k] = v end
  return { phase = "shunt", shunt_total = s.moves, shunt = s }
end

do -- a move that stalls partway (against something the guard doesn't watch: a rock) ends at once
  reset(TANK, 0, 0, 0)
  add({ name = "big-rock", type = "simple-entity", force = { name = "neutral" }, position = { x = 0, y = -2.2 },
    bounding_box = { left_top = { x = -0.5, y = -2.7 }, right_bottom = { x = 0.5, y = -1.7 } },
    prototype = { collision_mask = BUILDING_MASK } })
  local d = shunt_state("corner", "move", { move = { gear = 1, turn = 0, from = { x = 0, y = 0 }, tick = game.tick,
    ticks = 150 } })
  hits, log_ = {}, {}
  local stalled_at, ended_at
  local first = d.shunt.move
  for i = 1, 200 do
    local r = drive.shunt_tick(c, car, d)
    if type(r) == "table" then ended_at = i break end
    if d.shunt.stage ~= "move" or d.shunt.move ~= first then ended_at = i break end
    physics()
    if not stalled_at and #hits > 0 then stalled_at = i end
  end
  check(stalled_at and car.position.y < -0.3, "stall: the move got about 0.4 tiles before it stopped")
  check(stalled_at and ended_at and ended_at - stalled_at <= 1,
    "stall: the move ends at once after it stopped (" .. tostring(stalled_at) .. " -> " .. tostring(ended_at) .. ")")
end

do -- a crawl-speed bump into an own building: the drive ends as bumped (contact works at crawl speed)
  reset(TANK, 0, 0, 0)
  building("small-electric-pole", 0, -1.45, 0.15) -- right at the nose
  local d = shunt_state("corner", "move", { move = { gear = 1, turn = 0, from = { x = 0, y = 0.4 }, tick = game.tick - 40,
    ticks = 150 }, cmd_acc = acc.accelerating, cmd_speed = 0.01, cmd_tick = game.tick - 1 })
  car.speed = 0
  local r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "bumped"),
    "crawl bump: ends saying it bumped the pole ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
end

do -- wedged before crawling up to the corner, or before crawling on out of it: no crawl
  reset(TANK, 0, 0, 0)
  building("medium-electric-pole", 1.11, 0.3, 0.15) -- 0.06 tiles off the flank
  local d = shunt_state("corner", "stop", { approached = false, moves = 0 })
  local r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and r.wedged and has(r.detail, "wedged"),
    "wedged before the approach: no crawl ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  reset(TANK, 0, 0, 0.25) -- facing along the next stretch (east), the lane on blocked, a pole off the flank
  building("medium-electric-pole", 0.3, 1.11, 0.15)
  building("small-electric-pole", 2.5, 0, 0.15)
  d = shunt_state("corner", "decide")
  r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and r.wedged and has(r.detail, "wedged"),
    "wedged before crawling on: no crawl ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
end

do -- crawling up while still rolling back: the strip behind is guarded too
  reset(TANK, 0, 0, 0)
  local pole = building("small-electric-pole", 0, 1.5, 0.15) -- just behind the tail
  car.speed = -0.01
  local d = shunt_state("corner", "approach", { goal = { x = 0, y = -3 }, from = { x = 0, y = 0 } })
  drive.shunt_tick(c, car, d)
  check(d.shunt.hit == pole and c.riding_state.acceleration == acc.braking,
    "rolling back while crawling: the pole behind stops the crawl (" .. tostring(d.shunt.hit and d.shunt.hit.name) .. ")")
end

do -- a missed waypoint that can't be turned toward: no shunting failure, the route asks again as before
  reset(TANK, 0, 0, 0)
  local d = shunt_state("missed", "decide", { moves = 5, heading = 0.25 })
  check(drive.shunt_tick(c, car, d) == "stuck", "missed waypoint out of moves: back to the route ('stuck')")
  reset(TANK, 0, 0, 0)
  d = shunt_state("missed", "decide", { moves = 1, heading = 0.25 })
  d.shunt_total = 30
  check(drive.shunt_tick(c, car, d) == "stuck", "missed waypoint, drive out of moves: back to the route")
  reset(TANK, 0, 0, 0)
  car.speed = 0.05
  d = shunt_state("missed", "stop", { stage_tick = game.tick - 200 })
  check(drive.shunt_tick(c, car, d) == "stuck", "missed waypoint, didn't stop: back to the route")
end

do -- blocked on the way to a waypoint it doesn't face, and the shunt toward it couldn't move: the blocked
  -- handling as before (new routes, then the building in the way is named), not "kept losing the route"
  local function after_stuck_shunt(repaths)
    reset(TANK, 0, 0, 0)
    local task = seated_task(6, -40)
    drive.tick(task)
    answer(#requests, { { 0, 0 }, { 0, -1 }, { 6, -1 }, { 6, -40 } })
    drive.tick(task)
    local d = task._drv
    d.repaths = repaths
    local pole = building("small-electric-pole", 0, -1.6, 0.15)
    local cause = { status = "failed", detail = "stopped the tank at (0.0, 0.0): your small-electric-pole is in the way",
      blocked = { name = pole.name, x = 0, y = -1.6 } }
    d.phase, d.shunt = "shunt", { kind = "missed", at = { x = 6, y = -1 }, heading = 0.24, wp = 3, resume = 3,
      moves = 0, stage = "decide", stage_tick = game.tick, approached = true, cause = cause }
    building("small-electric-pole", 0, 1.6, 0.15) -- no move: nose and tail blocked
    local before = #requests
    return drive.tick(task), #requests - before, d
  end
  local r, asked, d = after_stuck_shunt(0)
  check(r == nil and asked == 1 and d.repaths == 1 and (d.off_route or 0) == 0,
    "blocked, no move: a new route, counted as a repath (" .. asked .. ", " .. tostring(d.repaths) .. ")")
  r, asked = after_stuck_shunt(3)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "your small-electric-pole at (0.0, -1.6) is in the way")
    and r.blocked and r.blocked.name == "small-electric-pole" and asked == 0,
    "blocked, no move, repaths used up: names the pole as before ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
end

do -- unreadable tiles count as water (rule: unknown is not harmless)
  local count = surface.count_tiles_filtered
  surface.count_tiles_filtered = function() error("no tile data") end
  reset(TANK, 0, 8, 0)
  check(drive.next_corner(c, car, as_path(L_ROUTE), 9) ~= nil,
    "unreadable tiles: the corner isn't taken for swept (it shunts, the careful way)")
  check(drive.box_free(c, car, { x = 0, y = -20 }, 2) == false, "unreadable tiles: no open spot there")
  surface.count_tiles_filtered = count
  car.prototype = { collision_box = TANK.collision_box, rotation_speed = 0.0035, tank_driving = true }
  check(drive.box_free(c, car, { x = 0, y = -20 }, 2) == false, "unreadable mask: no open spot there")
end

do -- out of moves with nothing in the way of a move: the report names the nearest building, not a blocker
  reset(TANK, 0, 0, 0)
  local wall = building("stone-wall", 2.5, 0, 0.5)
  local d = shunt_state("corner", "decide", { moves = 5 })
  local r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and has(r.detail, "the nearest own building is your stone-wall at (2.5, 0.0)")
    and not has(r.detail, "in the way") and r.blocked == nil and r.nearest and r.nearest.name == "stone-wall",
    "limit, nothing in the way: names the nearest building only ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  d = shunt_state("corner", "decide", { moves = 5, hit = wall })
  r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and has(r.detail, "the building in the way is your stone-wall") and r.blocked,
    "limit, a move was stopped by the wall: names it as in the way")
end

-- A staircase lane: corners right and left in turn, each one the vehicle has to shunt at.
local function stair(n, len, w)
  local pts = { { 0, 16 }, { 0, 0 } }
  local x, y = 0, 0
  for i = 1, n do
    if i % 2 == 1 then x = x + len else y = y - len end
    pts[#pts + 1] = { x, y }
  end
  if n % 2 == 1 then pts[#pts + 1] = { x, y - 30 } else pts[#pts + 1] = { x + 30, y } end
  local h = w / 2
  local rects = {}
  for i = 2, #pts do
    local a, b = pts[i - 1], pts[i]
    rects[#rects + 1] = { math.min(a[1], b[1]) - h, math.min(a[2], b[2]) - h, math.max(a[1], b[1]) + h,
      math.max(a[2], b[2]) + h }
  end
  local function hits_any(x1, y1, x2, y2, grow)
    for _, r in ipairs(rects) do
      if x1 < r[3] + grow and x2 > r[1] - grow and y1 < r[4] + grow and y2 > r[2] - grow then return true end
    end
    return false
  end
  local last = pts[#pts - 1]
  for tx = -h - 2, last[1] + h + 2 do
    for ty = last[2] - h - 2, 9 do
      local cx, cy = tx + 0.5 - (h % 1), ty + 0.5 - (h % 1)
      if cy < 8 and not hits_any(cx - 0.5, cy - 0.5, cx + 0.5, cy + 0.5, -1e-6)
        and hits_any(cx - 0.5, cy - 0.5, cx + 0.5, cy + 0.5, 1) then
        building("stone-wall", cx, cy)
      end
    end
  end
  local route = {}
  for i = 2, #pts do
    local a, b = pts[i - 1], pts[i]
    local steps = math.max(math.abs(b[1] - a[1]), math.abs(b[2] - a[2]))
    for k = (i == 2 and 0 or 1), steps do
      route[#route + 1] = { a[1] + (b[1] - a[1]) * k / steps, a[2] + (b[2] - a[2]) * k / steps }
    end
  end
  return route, pts[#pts]
end

do -- many real corners in one drive (no counter faked): the 30th move is the last one. A tank turning a
  -- little slower than the real one needs a few moves at each corner of a 3-wide staircase.
  local slowish = { collision_box = TANK.collision_box, collision_mask = VEHICLE_MASK, rotation_speed = 0.0008,
    tank_driving = true }
  reset(slowish, 0, 16, 0)
  local route, goal = stair(12, 6, 3)
  local task = seated_task(goal[1], goal[2])
  local r = run(task, route, 150000)
  check(r and r.status == "failed" and has(r.detail, "out of shunting moves for this drive (30)") and r.shunt
    and r.shunt.moves == 30, "staircase: the drive stops at 30 moves ('" .. tostring(r and r.detail) .. "')")
  check(r and r.shunt and r.shunt.corner_moves < 5, "staircase: no single corner used up its 5")
  check(#hits == 0, "staircase: touched nothing (" .. table.concat(hits, "; ") .. ")")
end

-- ------------------------------------------------------------ review round 2 (#73)
-- A LuaEntity raises on a key it doesn't have: so does this one.
local function strict(e)
  return setmetatable(e, { __index = function(_, k) error("LuaEntity doesn't contain key " .. tostring(k)) end })
end

do -- the blocked report reads only what a LuaEntity has
  reset(TANK, 0, 0, 0)
  local pole = strict(building("small-electric-pole", 0, -2.2, 0.15))
  local ok, r = pcall(drive.steer, c, car, { x = 0, y = -20 }, 1, { reversals = 2 })
  check(ok and type(r) == "table" and has(r.detail, "your small-electric-pole at (0.0, -2.2) is in the way")
    and not has(r.detail, "can't be read"), "blocked by a real entity: reported as before ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  check(pole.valid, "blocked by a real entity: still there")
end

do -- a valid own building whose collision mask can't be read counts as solid (#74): the lane guard stops
  -- for it and says why, in normal driving too
  reset(TANK, 0, 0, 0)
  local odd = building("small-electric-pole", 0, -2.2, 0.15)
  odd.prototype = {} -- no collision_mask
  strict(odd)
  local hit = drive.blocker(c, car, 1, 3)
  check(hit == odd, "unreadable obstacle mask: the lane guard counts it (" .. tostring(hit and hit.name) .. ")")
  local r = drive.steer(c, car, { x = 0, y = -20 }, 1, { reversals = 2 })
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "can't be read"),
    "unreadable obstacle mask: steer stops and says why ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  check(drive.box_free(c, car, { x = 0, y = -2.2 }, 1) == false, "unreadable obstacle mask: no open spot there")
  -- the read itself raises (a prototype that errors on the key): the same, no error out of the guard
  reset(TANK, 0, 0, 0)
  local raising = building("small-electric-pole", 0, -2.2, 0.15)
  raising.prototype = setmetatable({}, { __index = function(_, k) error("no key " .. tostring(k)) end })
  strict(raising)
  local ok, h = pcall(drive.blocker, c, car, 1, 3)
  check(ok and h == raising, "raising obstacle mask: the lane guard counts it (" .. tostring(ok) .. ", " .. tostring(h) .. ")")
  c.riding_state = { acceleration = acc.accelerating, direction = rdir.straight }
  local ok2, r2 = pcall(drive.steer, c, car, { x = 0, y = -20 }, 1, { reversals = 2 })
  check(ok2 and type(r2) == "table" and r2.status == "failed" and has(r2.detail, "can't be read")
    and c.riding_state.acceleration == acc.braking,
    "raising obstacle mask: steer stops, brakes and says why ('" .. tostring(type(r2) == "table" and r2.detail or r2) .. "')")
end

do -- a vehicle whose own collision mask can't be read is not driven at all (#74), normal driving included
  reset(TANK, 0, 0, 0)
  car.prototype = { collision_box = TANK.collision_box, rotation_speed = 0.0035, tank_driving = true }
  c.riding_state = { acceleration = acc.accelerating, direction = rdir.straight }
  local r = drive.steer(c, car, { x = 0, y = -20 }, 1, {})
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "collision data can't be read")
    and c.riding_state.acceleration == acc.braking, "unreadable vehicle mask: steer refuses ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  c.riding_state = { acceleration = acc.reversing, direction = rdir.straight }
  r = drive.steer_back(c, car, { x = 0, y = 20 }, 1, {})
  check(type(r) == "table" and has(r.detail, "collision data can't be read") and c.riding_state.acceleration == acc.braking,
    "unreadable vehicle mask: steer_back refuses and brakes")
end

do -- a vehicle whose collision box can't be read: the guards can't size it, so it isn't driven (#74)
  reset(TANK, 0, 0, 0)
  car.prototype = { collision_mask = VEHICLE_MASK, rotation_speed = 0.0035, tank_driving = true }
  c.riding_state = { acceleration = acc.accelerating, direction = rdir.straight }
  local r = drive.steer(c, car, { x = 0, y = -20 }, 1, {})
  check(type(r) == "table" and has(r.detail, "collision data can't be read") and c.riding_state.acceleration == acc.braking,
    "unreadable vehicle box: steer refuses ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
end

do -- unreadable vehicle mask: no crawl up to the corner either (checked before any shunting command)
  reset(TANK, 0, 0, 0)
  car.prototype = { collision_box = TANK.collision_box, rotation_speed = 0.0035, tank_driving = true }
  local d = shunt_state("corner", "stop", { approached = false, moves = 0 })
  c.riding_state = { acceleration = acc.accelerating, direction = rdir.straight }
  local r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and has(r.detail, "collision data can't be read") and c.riding_state.acceleration == acc.braking,
    "unreadable vehicle mask: no approach crawl ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  reset(TANK, 0, 0, 0)
  d = shunt_state("corner", "move", { move = { gear = 1, turn = 0, from = { x = 0, y = 0 }, tick = game.tick, ticks = 150 } })
  car.prototype = { collision_box = TANK.collision_box, rotation_speed = 0.0035, tank_driving = true }
  c.riding_state = { acceleration = acc.accelerating, direction = rdir.straight }
  r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and has(r.detail, "collision data can't be read") and c.riding_state.acceleration == acc.braking,
    "unreadable vehicle mask mid-move: stops and brakes")
  -- and lost during either crawl: readable on the first tick, not on the next
  for _, stage in ipairs({ "approach", "leave" }) do
    reset(TANK, 0, 0, 0)
    car.speed = 0.008
    d = shunt_state("corner", stage, { goal = { x = 0, y = -6 }, from = { x = 0, y = 0 }, heading = 0 })
    if stage == "leave" then building("small-electric-pole", 0, -2.5, 0.15) end -- the drive's own lane isn't clear yet
    r = drive.shunt_tick(c, car, d)
    local first = c.riding_state and c.riding_state.acceleration
    check(r == nil and d.shunt.stage == stage and (first == acc.accelerating or first == acc.nothing),
      "mask lost in the " .. stage .. " crawl: it crawls on the first tick (" .. tostring(r) .. ", " .. tostring(d.shunt.stage) .. ")")
    car.prototype = { collision_box = TANK.collision_box, rotation_speed = 0.0035, tank_driving = true }
    c.riding_state = { acceleration = acc.accelerating, direction = rdir.straight }
    r = drive.shunt_tick(c, car, d)
    check(type(r) == "table" and r.status == "failed" and has(r.detail, "collision data can't be read")
      and c.riding_state.acceleration == acc.braking,
      "mask lost in the " .. stage .. " crawl: fails and brakes ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  end
end

do -- a pole placed beside the body (inside the wedge margin) during a crawl or a move: it stops there
  for _, stage in ipairs({ "approach", "move" }) do
    reset(TANK, 0, 0, 0)
    car.speed = 0.01
    local d = shunt_state("corner", stage, { goal = { x = 0, y = -3 }, from = { x = 0, y = 0 },
      move = { gear = 1, turn = 0, from = { x = 0, y = 0.2 }, tick = game.tick - 5, ticks = 150 } })
    building("small-electric-pole", 1.17, 0, 0.15) -- 0.12 tiles off the flank
    local r = drive.shunt_tick(c, car, d)
    check(type(r) == "table" and r.wedged and c.riding_state.acceleration == acc.braking,
      "wedged during the " .. stage .. ": stops ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  end
end

do -- a short stop during the corner crawl (a rock): no further crawl command that tick
  reset(TANK, 0, 0, 0)
  add({ name = "big-rock", type = "simple-entity", force = { name = "neutral" }, position = { x = 0, y = -2.2 },
    bounding_box = { left_top = { x = -0.5, y = -2.7 }, right_bottom = { x = 0.5, y = -1.7 } },
    prototype = { collision_mask = BUILDING_MASK } })
  car.speed = 0
  local d = shunt_state("corner", "approach", { goal = { x = 0, y = -5 }, from = { x = 0, y = 0.4 },
    cmd_acc = acc.nothing, cmd_speed = 0.01, cmd_tick = game.tick - 1 })
  drive.shunt_tick(c, car, d)
  check(c.riding_state.acceleration == acc.braking and d.shunt.stage ~= "approach",
    "short stop in the crawl: the crawl ends braking that tick (" .. tostring(c.riding_state.acceleration)
    .. ", stage " .. tostring(d.shunt.stage) .. ")")
end

do -- the first move must have its current strip clear, not just the strip of the pose after a tick of turning
  reset(TANK, 0, 0, 0)
  building("small-electric-pole", 1.33, -1.5, 0.15) -- just inside the right edge of the nose strip
  local d = shunt_state("corner", "decide", { moves = 0, heading = 0.75 })
  d.shunt_total = 0
  drive.shunt_tick(c, car, d)
  check(c.riding_state.acceleration ~= acc.accelerating,
    "strip at the start: no move forward into the pole (" .. tostring(c.riding_state.acceleration) .. ")")
end

do -- a car still rolling forward doesn't start a move backward (its steering would still act forward)
  reset(CAR, 0, 0, 0)
  building("small-electric-pole", 0, -1.25, 0.15) -- right in front: only backing up is possible
  car.speed = 0.002
  local d = shunt_state("corner", "decide", { moves = 0, heading = 0.25 })
  d.shunt_total = 0
  drive.shunt_tick(c, car, d)
  check(c.riding_state.acceleration ~= acc.reversing and d.shunt.moves == 0,
    "car rolling forward: no reverse move yet (" .. tostring(c.riding_state.acceleration) .. ")")
end

do -- a detected corner with no room for any move: it fails at the corner and says so
  reset(TANK, 0, 0, 0)
  building("small-electric-pole", 0, -1.6, 0.15)
  building("small-electric-pole", 0, 1.6, 0.15)
  local d = shunt_state("corner", "decide", { moves = 0, heading = 0.25 })
  d.shunt_total = 0
  local r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "no shunting move left")
    and has(r.detail, "0 shunting moves there") and c.riding_state.acceleration == acc.braking,
    "corner, no room at all: fails there ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
end

do -- a corner right at the start of a route is found before the look-ahead skips past it
  reset(TANK, 0, 2, 0)
  local task = seated_task(20, 0)
  drive.tick(task)
  local route = { { 0, 2 }, { 0, 1 }, { 0, 0 } }
  for x = 1, 20 do route[#route + 1] = { x, 0 } end
  answer(#requests, route)
  l_lane(3.4)
  drive.tick(task)
  local k = task._drv.corner or (task._drv.shunt and task._drv.shunt.kind == "corner" and task._drv.shunt)
  check(k ~= nil and k.wp <= 3 and math.abs(k.at.x) <= 1 and math.abs(k.at.y) <= 1,
    "corner at the start: found at the bend (" .. tostring(k and k.wp) .. ")")
end

do -- far off the route with a corner pending: a fresh route at once, not steering back to the corner
  reset(TANK, 0, 16, 0)
  local task = seated_task(20, 0)
  drive.tick(task)
  answer(#requests, L_ROUTE)
  l_lane(3.4)
  drive.tick(task)
  local d = task._drv
  car.position = { x = 0, y = 6 }
  d.corner = d.corner or drive.next_corner(c, car, d.path, 9)
  d.wp = d.corner.wp
  d.progress_wp, d.progress_tick = d.wp, game.tick
  car.position = { x = -14, y = 0 }
  local before = #requests
  c.riding_state = { acceleration = acc.accelerating, direction = rdir.right }
  drive.tick(task)
  check(#requests == before + 1, "far off the route: a fresh route at once (" .. (#requests - before) .. ")")
  check(c.riding_state.acceleration == acc.braking and c.riding_state.direction == rdir.straight,
    "far off the route: braking on the request tick, no steering toward the old corner ("
    .. tostring(c.riding_state.acceleration) .. ", " .. tostring(c.riding_state.direction) .. ")")
end

do -- water in the lane the vehicle keeps clear at the end of the turn (not under its body) fails the sweep
  local count = surface.count_tiles_filtered
  -- one water tile at (4..5, 0..1), counted only when the filter names its layer
  surface.count_tiles_filtered = function(o)
    local a = o.area
    local names = {}
    for _, n in ipairs(o.collision_mask or {}) do names[n] = true end
    return (names.water_tile and a[1][1] < 5 and a[2][1] > 4 and a[1][2] < 1 and a[2][2] > 0) and 1 or 0
  end
  reset(TANK, 0, 8, 0)
  local k = drive.next_corner(c, car, as_path(L_ROUTE), 9)
  check(k ~= nil, "water in the stopping lane: the corner isn't swept in one turn")
  local dry = { layers = { object = true, player = true, train = true } }
  reset({ collision_box = TANK.collision_box, collision_mask = dry, rotation_speed = 0.0035, tank_driving = true }, 0, 8, 0)
  k = drive.next_corner(c, car, as_path(L_ROUTE), 9)
  check(k == nil, "a vehicle that doesn't collide with water: the same bend is swept (" .. tostring(k and k.wp) .. ")")
  surface.count_tiles_filtered = count
end

-- ------------------------------------------------------------ review round 3 (#73)
-- An own pole whose collision mask can't be read, in front of the nose.
local function unknown_pole(x, y)
  local e = building("small-electric-pole", x, y, 0.15)
  e.prototype = {}
  return strict(e)
end

do -- standing before an own building whose mask can't be read: no automatic backing off, the drive
  -- stops and says why (#74); a readable one is still backed off from
  reset(TANK, 0, 0, 0)
  unknown_pole(0, -2.2)
  local d = {}
  c.riding_state = { acceleration = acc.accelerating, direction = rdir.straight }
  local r = drive.steer(c, car, { x = 0, y = -20 }, 1, d)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "can't be read")
    and c.riding_state.acceleration == acc.braking,
    "unknown blocker ahead: stops without backing off ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  reset(TANK, 0, 0, 0)
  building("small-electric-pole", 0, -2.2, 0.15)
  d = {}
  r = drive.steer(c, car, { x = 0, y = -20 }, 1, d)
  check(r == nil and d.reverse_until and c.riding_state.acceleration == acc.reversing,
    "readable blocker ahead: backs off as before (" .. tostring(type(r) == "table" and r.detail or r) .. ")")
end

do -- on the route: that stop ends the drive, no shunting toward the waypoint and no new routes around it
  reset(TANK, 0, 0, 0)
  unknown_pole(0, -8)
  local route = {}
  for y = 0, -20, -1 do route[#route + 1] = { 0, y } end
  local task = seated_task(0, -20)
  local r = run(task, route, 4000)
  check(r and r.status == "failed" and has(r.detail, "can't be read") and #requests == 1
    and (task._drv.shunt_total or 0) == 0 and #hits == 0,
    "unknown blocker on the route: the drive stops there (" .. #requests .. " route requests, '"
    .. tostring(r and r.detail) .. "')")
end

do -- a shunting report that names an own building counted solid only for its unreadable mask says so
  reset(TANK, 0, 0, 0)
  unknown_pole(0, -1.6)
  unknown_pole(0, 1.6)
  local d = shunt_state("corner", "decide", { moves = 0, heading = 0.25 })
  d.shunt_total = 0
  local r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and has(r.detail, "the building in the way is your small-electric-pole")
    and has(r.detail, "its collision data can't be read"),
    "shunt report, unknown building in the way: says why ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  reset(TANK, 0, 0, 0)
  unknown_pole(2.5, 0)
  d = shunt_state("corner", "decide", { moves = 5, heading = 0.25 })
  r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and has(r.detail, "the nearest own building is your small-electric-pole")
    and has(r.detail, "its collision data can't be read"),
    "shunt report, unknown nearest building: says why ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  reset(TANK, 0, 0, 0)
  building("small-electric-pole", 2.5, 0, 0.15)
  d = shunt_state("corner", "decide", { moves = 5, heading = 0.25 })
  r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and has(r.detail, "the nearest own building is your small-electric-pole")
    and not has(r.detail, "can't be read"), "shunt report, readable nearest building: as before")
end

do -- a shunting guard that trips on an own building whose mask can't be read: no moves around it
  reset(TANK, 0, 0, 0)
  unknown_pole(0, -1.65) -- in the strip the crawl keeps clear
  local d = shunt_state("corner", "approach", { goal = { x = 0, y = -5 }, from = { x = 0, y = 0 }, moves = 0 })
  d.shunt_total = 0
  local r
  for _ = 1, 5 do
    r = drive.shunt_tick(c, car, d)
    if r then break end
  end
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "can't be read") and d.shunt.moves == 0
    and c.riding_state.acceleration == acc.braking,
    "shunt guard trips on unknown data: stops, no move ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
end

do -- a vehicle whose own mask can't be read, on a drive that needs a route: the refusal names the
  -- unreadable data, not "boxed in"
  reset(TANK, 0, 0, 0)
  local task = seated_task(0, -40)
  car.prototype = { collision_box = TANK.collision_box, rotation_speed = 0.0035, tank_driving = true }
  c.riding_state = { acceleration = acc.accelerating, direction = rdir.straight }
  local r = drive.tick(task)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "collision data can't be read")
    and not has(r.detail, "boxed in") and #requests == 0 and c.riding_state.acceleration == acc.braking,
    "unreadable vehicle mask, route needed: refused for the data ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
end

do -- handing over from the route to shunting: a bump by the route's last command ends the drive first
  local function at_corner(stale)
    reset(TANK, 0, 16, 0)
    local task = seated_task(20, 0)
    drive.tick(task)
    answer(#requests, L_ROUTE)
    l_lane(3.4)
    drive.tick(task)
    local d = task._drv
    car.position = { x = 0, y = 3 }
    d.corner = d.corner or drive.next_corner(c, car, d.path, 9)
    d.wp = stale and 20 or d.corner.wp
    d.progress_wp, d.progress_tick = d.wp, stale and game.tick - 700 or game.tick
    building("small-electric-pole", 0, 1.5, 0.1) -- 0.1 tiles off the nose
    car.speed = 0
    d.steer = { cmd_tick = game.tick - 1, cmd_acc = acc.accelerating, cmd_speed = 0.05 }
    return task
  end
  for _, stale in ipairs({ false, true }) do
    local task = at_corner(stale)
    local r = drive.tick(task)
    check(type(r) == "table" and r.status == "failed" and has(r.detail, "bumped") and not task._drv.shunt,
      (stale and "no progress" or "at the corner") .. ": a bump right before shunting ends the drive ('"
      .. tostring(type(r) == "table" and r.detail or r) .. "')")
  end
end

-- ------------------------------------------------------------ review round 4 (#73)
-- Every guard that finds an own building it only counts as solid for its unreadable mask ends the drive
-- there, whatever it would do with an ordinary building.

do -- rolling toward it while turning away from it: no braking past it, the drive ends on that tick
  reset(TANK, 0, 0, 0)
  unknown_pole(-0.9, -4)
  car.speed = 0.05
  local d = {}
  local r = drive.steer(c, car, { x = 10, y = -20 }, 1, d)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "can't be read")
    and c.riding_state.acceleration == acc.braking,
    "unknown blocker, rolling and turning: ends at once ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  reset(TANK, 0, 0, 0)
  building("small-electric-pole", -0.9, -4, 0.15)
  car.speed = 0.05
  r = drive.steer(c, car, { x = 10, y = -20 }, 1, {})
  check(r == nil and c.riding_state.acceleration == acc.braking, "readable blocker, rolling: brakes as before")
end

do -- the first decision at a corner: the planner finds it in the current strip, no move the other way
  reset(TANK, 0, 0, 0)
  unknown_pole(0, -1.65)
  local d = shunt_state("corner", "decide", { moves = 0, heading = 0.25 })
  d.shunt_total = 0
  c.riding_state = nil
  local r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "can't be read") and d.shunt.moves == 0
    and c.riding_state.acceleration == acc.braking,
    "unknown in the current strip at the first decision: no move ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  reset(TANK, 0, 0, 0)
  building("small-electric-pole", 0, -1.65, 0.15)
  d = shunt_state("corner", "decide", { moves = 0, heading = 0.25 })
  d.shunt_total = 0
  r = drive.shunt_tick(c, car, d)
  check(r == nil and d.shunt.moves == 1, "readable pole in the current strip: the other gear moves as before")
end

do -- the crawl on out of the corner finds it in the drive's lane: the drive ends, the route doesn't go on
  reset(TANK, 0, 0, 0)
  unknown_pole(0, -2.5)
  car.speed = 0.008
  local d = shunt_state("corner", "leave", { goal = { x = 0, y = -6 }, from = { x = 0, y = 0 }, heading = 0 })
  local r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "can't be read")
    and c.riding_state.acceleration == acc.braking,
    "unknown in the lane of the crawl out: ends ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
end

do -- a missed waypoint with it in the way of every move: the drive ends, no new route
  reset(TANK, 0, 0, 0)
  unknown_pole(0, -1.6)
  unknown_pole(0, 1.6)
  local d = shunt_state("missed", "decide", { moves = 0, heading = 0.25 })
  d.shunt_total = 0
  local r = drive.shunt_tick(c, car, d)
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "can't be read"),
    "missed waypoint, unknown all around: ends ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
end

do -- a free vehicle whose collision data can't be read: not boarded, not fuelled
  reset(TANK, 3, 0, 0)
  car.prototype = { collision_box = TANK.collision_box, rotation_speed = 0.0035, tank_driving = true }
  local get_driver, vehicle = car.get_driver, c.vehicle
  c.vehicle = nil
  car.get_driver = function() return nil end
  local seated, fuelled = false, false
  car.set_driver = function() seated = true end
  c.get_main_inventory = function()
    return { get_contents = function() fuelled = true return {} end }
  end
  local task = { id = 60, target = { x = 0, y = -30 }, arrive_within = 3 }
  local ok, r = pcall(function()
    drive.start(task)
    return drive.tick(task)
  end)
  c.vehicle, car.get_driver, car.set_driver, c.get_main_inventory = vehicle, get_driver, nil, nil
  check(ok and type(r) == "table" and r.status == "failed" and has(r.detail, "collision data can't be read")
    and not seated and not fuelled,
    "unreadable vehicle: refused before boarding and fuelling (" .. tostring(ok) .. ", '"
    .. tostring(type(r) == "table" and r.detail or r) .. "', seated " .. tostring(seated) .. ")")
end

do -- a failure the tick made anyway names the unreadable building a guard also found (job_status shows only the text)
  reset(TANK, 0, 0, 0)
  building("small-electric-pole", 0, -2.2, 0.15) -- readable, ahead
  unknown_pole(0, 2.2) -- unreadable, behind: no backing off
  local r = drive.steer(c, car, { x = 0, y = -20 }, 1, {})
  check(type(r) == "table" and r.status == "failed" and has(r.detail, "at (0.0, -2.2)")
    and has(r.detail, "small-electric-pole at (0.0, 2.2)") and has(r.detail, "can't be read"),
    "readable ahead, unreadable behind: the text names both ('" .. tostring(type(r) == "table" and r.detail or r) .. "')")
  reset(TANK, 0, 0, 0)
  building("small-electric-pole", 0, -2.2, 0.15)
  building("small-electric-pole", 0, 2.2, 0.15)
  r = drive.steer(c, car, { x = 0, y = -20 }, 1, {})
  check(type(r) == "table" and not has(r.detail, "can't be read") and not has(r.detail, "at (0.0, 2.2)"),
    "both readable: the text as before")
  reset(TANK, 0, 0, 0)
  unknown_pole(0, -2.2)
  r = drive.steer(c, car, { x = 0, y = -20 }, 1, { reversals = 2 })
  local _, n = string.gsub(type(r) == "table" and r.detail or "", "can't be read", "")
  check(n == 1, "the unreadable building already named: said once (" .. n .. ")")
end

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
else
  print("all drive shunt tests passed")
  os.exit(0)
end
