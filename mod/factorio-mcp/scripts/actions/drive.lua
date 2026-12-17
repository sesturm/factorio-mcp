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
--
-- Shunting (#59): a slim route can have corners sharper than the vehicle's
-- turning circle in the space between buildings; it used to miss the next
-- waypoint, ask for a new route, miss again and give up. Now a corner ahead
-- that the vehicle can't sweep at the corner speed (its body on the arc
-- would touch a building, tree, rock, cliff or water) makes it slow to that
-- speed, stop at the corner, crawl up to it and turn in short moves at crawl
-- speed, backward and forward, until it faces along the next stretch. Each
-- move is planned on the own buildings around it (turning toward the next
-- stretch, straight for room, or turning away to get out of a tight spot):
-- the one that leaves it facing closest to the next stretch after it and one
-- more move; ties go to turning toward it in the other gear, so it
-- usually alternates back and forward, but two moves in one gear are taken
-- when that clearly turns it further (e.g. the other gear has no room). A missed waypoint (no progress, stopped short
-- of it) shunts toward it first; when that can't help, the drive goes on as
-- it would have without shunting. Every move and crawl is guarded in its own
-- direction right before it starts and on every tick: wedge, the strip
-- beyond the nose (tail), the body's swing, stopping short. At most
-- SHUNT_MAX_PER_CORNER moves per corner and SHUNT_MAX_PER_DRIVE per drive;
-- then the vehicle stops at the corner and the job fails naming where, which
-- corner, the building in the way (or else the nearest one) and the moves
-- used. A parked drive reports its moves.
--
-- Unknown collision data (#74): a vehicle whose own collision mask can't be
-- read isn't driven at all; an own entity whose mask can't be read counts as
-- solid for every guard, the corner sweep and the open-spot search.
--
-- Turning (measured in Factorio 2.1): a vehicle with tank controls
-- (prototype.tank_driving) turns rotation_speed per tick whichever way it
-- rolls, even standing; a car turns only while rolling, rotation_speed *
-- sqrt(|speed|) per tick (speed in tiles per tick), and backing up with the
-- wheel to the right turns it the other way (counter-clockwise). The turn
-- guard and backing up follow this; the speed cap among buildings stays
-- rotation_speed on a TURN_RADIUS circle (corner_speed is the real one).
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
local CONTACT_CRAWL_SPEED = 0.005 -- tiles/tick: a crawl this fast that stops dead hit something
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
-- Shunting (#59)
local SHUNT_MAX_PER_CORNER = 5  -- moves to turn at one corner, then the drive gives up
local SHUNT_MAX_PER_DRIVE = 30  -- moves in one drive_to, all corners together
local SHUNT_SPEED_TPS = 0.6     -- crawl speed of a move (tiles/s): stops well within the guarded lane
local SHUNT_MOVE_DIST = 1.0     -- a move ends after this many tiles ...
local SHUNT_MOVE_TICKS = 150    -- ... or this many ticks
local SHUNT_STALL_TICKS = 20    -- driving a move this long without moving: stalled
local SHUNT_STOP_TICKS = 120    -- a vehicle that hasn't stopped after this long under braking
local SHUNT_TOLERANCE = 0.03    -- turns (~11°): facing along the next stretch (driving on corrects the rest)
local SHUNT_ARRIVE = 0.5        -- the corner is reached this close (or where its lane ends) ...
local SHUNT_APPROACH_TICKS = 600 -- ... crawling up to it this long at most
local CORNER_NEAR = 3           -- tiles past the half length: from here the vehicle crawls to the corner
local SHUNT_MIN_TURN = 0.01     -- a move worth making turns at least this much (turns) ...
local SHUNT_MIN_DIST = 0.15     -- ... or gets this far (tiles)
local SHUNT_SIDE_KEEP = 0.16    -- a planned move keeps this beside the body (> WEDGE_CLEARANCE: never wedges itself)
local SHUNT_LANE_REACH = 0.25   -- tiles beyond the nose (tail) a move keeps clear, plus its stopping distance
local CORNER_SCAN = 10          -- corners are looked for this far ahead (tiles, straight line)
local CORNER_STRETCH = 2        -- a stretch's heading is measured over this many tiles of route
local CORNER_MIN_TURN = 0.07    -- turns (~25°); a gentler bend is no corner
local CORNER_CHECK_TICKS = 15   -- the corner ahead is looked for again this often
local SWEEP_STEP = 0.25         -- tiles between the checked poses on a corner's arc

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

-- Turning behaviour, see the header: true = tank controls, false = a car,
-- nil = unknown (then every use takes the careful side).
local function tank_controls(car)
  local t
  pcall(function() t = car.prototype.tank_driving end)
  if t == true or t == false then return t end
  return nil
end

local function rot_speed(car)
  local rot = 0.01
  pcall(function() rot = car.prototype.rotation_speed or rot end)
  return rot
end

-- Turns per tick while rolling at `speed` (tiles/tick); unknown: the larger.
function M.rotation_rate(car, speed)
  local rot = rot_speed(car)
  if tank_controls(car) == false then return rot * math.min(1, math.sqrt(math.abs(speed or 0))) end
  return rot
end

-- Which way the body turns (1 clockwise, -1 counter-clockwise) for the
-- steering `turn` (1 = right, -1 = left) while rolling at `speed`: a car
-- backing up turns the other way. nil = unknown.
function M.rotation_sense(car, turn, speed)
  if turn == 0 or (speed or 0) >= 0 then return turn end
  local t = tank_controls(car)
  if t == nil then return nil end
  return t and turn or -turn
end

-- The steering (1 = right, -1 = left, nil = unknown: drive straight) that
-- turns the body `sense` while rolling in `gear` (1 forward, -1 back).
function M.steer_for(car, sense, gear)
  if gear >= 0 then return sense end
  local t = tank_controls(car)
  if t == nil then return nil end
  return t and sense or -sense
end

-- Tiles per tick at which the vehicle turns on a circle of `radius`; for a
-- car the turn gets wider the faster it rolls. Unknown: the slower.
local function speed_for_radius(car, radius)
  local w = 2 * math.pi * rot_speed(car) * radius
  local t = tank_controls(car)
  if t == true then return w end
  if t == false then return w * w end
  return math.min(w, w * w)
end

-- The radius (tiles) the vehicle turns on at `speed` (tiles/tick). Unknown: the wider.
local function radius_at(car, speed)
  local w = 2 * math.pi * rot_speed(car)
  local tank, car_r = math.abs(speed) / w, math.sqrt(math.abs(speed)) / w
  local t = tank_controls(car)
  if t == true then return tank end
  if t == false then return car_r end
  return math.max(tank, car_r)
end

-- Half length / half width of a vehicle's collision box (along / across it),
-- and whether the box could be read (if not: a car's size, and the guarded
-- driving refuses to move it, see `guard_blind`).
local function half_size(car)
  local hl, hw, known = 1, 0.7, false
  pcall(function()
    local b = car.prototype.collision_box
    local lt, rb = b.left_top or b[1], b.right_bottom or b[2]
    hl = math.max(math.abs(lt.y or lt[2]), math.abs(rb.y or rb[2]))
    hw = math.max(math.abs(lt.x or lt[1]), math.abs(rb.x or rb[1]))
    known = true
  end)
  return hl, hw, known
end
M.half_size = half_size

-- The lane a vehicle sweeps: an oriented rectangle from its centre to
-- `reach` tiles beyond its nose (sign = 1) or tail (sign = -1).
-- `beyond` only from the nose (tail) on: the strip the body moves into (a
-- shunting move, whose flanks the body guard watches).
function M.swept_lane(pos, orientation, hl, hw, sign, reach, side_margin, beyond)
  local fx, fy = heading(orientation)
  fx, fy = fx * sign, fy * sign
  local half_len = (hl + reach) / 2
  local off = half_len
  if beyond then half_len, off = reach / 2, hl + reach / 2 end
  return {
    cx = pos.x + fx * off, cy = pos.y + fy * off,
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

-- The vehicle's collision layers, or nil when they can't be read.
local function vehicle_layers(car)
  local layers
  pcall(function() layers = mask_layers(car.prototype.collision_mask) end)
  return layers
end

-- The guards can't see for this vehicle: its collision mask or its box
-- can't be read (#74). Then it isn't driven at all.
local function guard_blind(car)
  local _, _, known = half_size(car)
  return not known or vehicle_layers(car) == nil
end

-- Would the vehicle's collision mask collide with this entity's? true,
-- false, or nil when the entity's mask can't be read (#74: the guards count
-- that as solid, see `solid`).
local function collides(vlayers, e)
  -- a fully open gate is a passage: its prototype mask is the closed gate's
  if e.type == "gate" then
    local open = false
    pcall(function() open = e.is_opened() end)
    if open then return false end
  end
  local layers, tiles_only
  pcall(function()
    local m = e.prototype.collision_mask
    if m and m.colliding_with_tiles_only then tiles_only = true return end
    layers = mask_layers(m)
  end)
  if tiles_only then return false end
  if not layers then return nil end
  for layer in pairs(layers) do
    if vlayers[layer] then return true end
  end
  return false
end

-- Does this entity stop the vehicle, as far as the guards go? Unknown
-- (its mask can't be read) counts as solid: unknown is not harmless.
local function solid(vlayers, e)
  return collides(vlayers, e) ~= false
end

-- #74, one rule for every guard: an own entity a guard finds that counts as
-- solid only because its mask can't be read is noted here. The tick that ran
-- the guard (steer, steer_back, shunt_tick) then holds and ends the drive
-- with the reason, whatever its caller would have done with an ordinary
-- building (brake and go on, back off, turn straight, plan another move,
-- crawl on, a new route). Open-spot search and corner sweep only avoid it.
local unknown_seen
local function seen(car, e)
  if e and not unknown_seen then
    local layers = vehicle_layers(car)
    if layers and collides(layers, e) == nil then unknown_seen = e end
  end
  return e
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
function M.blocker(c, car, sign, reach, beyond)
  local layers = vehicle_layers(car)
  if not layers then return nil end
  local hl, hw = half_size(car)
  local lane = M.swept_lane(car.position, car.orientation or 0, hl, hw, sign, reach, GUARD_SIDE_MARGIN, beyond)
  local best, best_d
  for _, e in ipairs(c.surface.find_entities_filtered({ area = M.lane_area(lane), force = car.force })) do
    if e.valid and e ~= car and e ~= c and not GUARD_SKIP_TYPES[e.type]
      and not (e.type == "character" and e.vehicle) and solid(layers, e) then
      local x1, y1, x2, y2 = box_of(e)
      if x1 and M.lane_hits_box(lane, x1, y1, x2, y2) then
        local d = (e.position.x - lane.ox) * lane.fx + (e.position.y - lane.oy) * lane.fy
        if not best or d < best_d then best, best_d = e, d end
      end
    end
  end
  return seen(car, best)
end

-- The vehicle's body at a pose, grown by `margin` (`side` only sideways if given).
local function body_rect(x, y, orientation, hl, hw, margin, side)
  local fx, fy = heading(orientation)
  return { cx = x, cy = y, fx = fx, fy = fy, half_len = hl + margin, half_w = hw + (side or margin) }
end

-- The force's own entities around the vehicle that it would collide with.
local function own_obstacles(c, car, r)
  local layers = vehicle_layers(car)
  if not layers then return {} end
  local p, out = car.position, {}
  for _, e in ipairs(c.surface.find_entities_filtered({ area = { { p.x - r, p.y - r }, { p.x + r, p.y + r } },
    force = car.force })) do
    if e.valid and e ~= car and e ~= c and not GUARD_SKIP_TYPES[e.type]
      and not (e.type == "character" and e.vehicle) and solid(layers, e) then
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
  return seen(car, first_hit(own_obstacles(c, car, hl + hw + 1),
    body_rect(p.x, p.y, car.orientation or 0, hl, hw, 0, WEDGE_CLEARANCE)))
end

-- The own building a turn would swing the body into: every pose over the
-- next TURN_TICKS of turning (`turn` 1 = right/clockwise, -1 = left) at
-- `speed` (tiles/tick, negative backwards), with TURN_MARGIN around it,
-- against what is clear of the body now; a predicted touch always counts.
-- Each tick's pose is checked, not just the last: a corner swinging out
-- mid-turn can cross a building the body has moved past 8 ticks later.
function M.turn_blocker(c, car, turn, speed)
  local hl, hw = half_size(car)
  local rot = M.rotation_rate(car, speed)
  -- the way the body really turns: a car backing up turns against the wheel;
  -- unknown: both ways are checked
  local sense = M.rotation_sense(car, turn, speed)
  local senses = sense and { sense } or { 1, -1 }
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
  for _, s in ipairs(senses) do
    for k = 1, TURN_TICKS do
      local fx, fy = heading(o0 + s * rot * k / 2)
      local dist = (speed or 0) * k
      local x, y, o = p.x + fx * dist, p.y + fy * dist, o0 + s * rot * k
      local touch = body_rect(x, y, o, hl, hw, 0)
      local near = body_rect(x, y, o, hl, hw, TURN_MARGIN)
      for i, ob in ipairs(list) do
        local b = ob.box
        if M.lane_hits_box(touch, b[1], b[2], b[3], b[4])
          or (clear_now[i] and M.lane_hits_box(near, b[1], b[2], b[3], b[4])) then
          return seen(car, ob.e)
        end
      end
    end
  end
  return nil
end

-- The own building the body touches (after an unexpected stop), or nil.
function M.touching(c, car)
  local hl, hw = half_size(car)
  local p = car.position
  return seen(car, first_hit(own_obstacles(c, car, hl + hw + 1),
    body_rect(p.x, p.y, car.orientation or 0, hl, hw, CONTACT_MARGIN)))
end

-- The speed cap (tiles/s) among own buildings while driving (and in vehicle
-- combat): rotation_speed on a TURN_RADIUS circle, as since 0.3.7 (slower =
-- tighter; a tank turns ~4x slower than a car).
function M.turn_speed(car)
  return math.max(CAP_MIN_TPS, math.min(CAP_MAX_TPS, rot_speed(car) * 2 * math.pi * TURN_RADIUS * 60))
end

-- The speed (tiles/s) corners are judged at and driven up to before
-- shunting: where the vehicle really turns on a TURN_RADIUS circle (a car's
-- turn widens with its speed, so for a car this is well below turn_speed).
function M.corner_speed(car)
  return math.max(CAP_MIN_TPS, math.min(CAP_MAX_TPS, speed_for_radius(car, TURN_RADIUS) * 60))
end

-- The radius (tiles) of the vehicle's turn at the corner speed.
function M.turn_radius(car)
  return radius_at(car, M.corner_speed(car) / 60)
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
  return math.max(CAP_MIN_TPS, 0.8 * rot_speed(car) * 2 * math.pi * radius * 60)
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
-- things it drives over never do. Collision data or tiles it can't read:
-- not free (unknown is not harmless).
function M.box_free(c, car, p, half)
  local layers = vehicle_layers(car)
  if not layers then return false end
  local x1, y1, x2, y2 = p.x - half, p.y - half, p.x + half, p.y + half
  for _, e in ipairs(c.surface.find_entities_filtered({ area = { { x1, y1 }, { x2, y2 } } })) do
    if e.valid and e ~= car and e ~= c and not GUARD_SKIP_TYPES[e.type]
      and not (e.type == "character" and e.vehicle) and solid(layers, e) then
      local a1, b1, a2, b2 = box_of(e)
      if a1 and a1 < x2 and a2 > x1 and b1 < y2 and b2 > y1 then return false end
    end
  end
  local tiles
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

-- ------------------------------------------------------------ corners (#59)

local function wrap(o) return (o + 0.5) % 1 - 0.5 end

-- The index `len` tiles of route from path[j] going `step` (1 on, -1 back),
-- or the last index there is.
local function index_along(path, j, step, len)
  local k = j
  while k + step >= 1 and k + step <= #path do
    k = k + step
    if dist_sq(path[j], path[k]) >= len * len then return k end
  end
  return k
end

-- Does the vehicle sweep a turn of `turn` (orientation units, + = clockwise)
-- at the corner `at`, coming in along `h_in`, on its turning circle at the
-- capped speed? Its body (with TURN_MARGIN ahead and behind and the lane's
-- GUARD_SIDE_MARGIN beside it, and its lane within stopping distance: the
-- room the guard keeps) on every pose of the arc must stay clear of
-- everything it collides with: buildings of any force, trees, rocks, cliffs,
-- water. Unreadable collision data or tiles: no (shunt, the careful way).
function M.sweep_fits(c, car, at, h_in, turn)
  local layers = vehicle_layers(car)
  if not layers then return false end
  local hl, hw = half_size(car)
  local r = M.turn_radius(car)
  local stop = M.stopping_distance(M.corner_speed(car))
  local theta = math.abs(turn) * 2 * math.pi
  local t = math.min(r * math.tan(theta / 2), 3 * r)
  local fx, fy = heading(h_in)
  local x, y, o = at.x - fx * t, at.y - fy * t, h_in
  local sense = turn > 0 and 1 or -1
  local reach = t + r + hl + hw + stop + 1
  local list = {}
  for _, e in ipairs(c.surface.find_entities_filtered({
    area = { { at.x - reach, at.y - reach }, { at.x + reach, at.y + reach } } })) do
    if e.valid and e ~= car and e ~= c and not GUARD_SKIP_TYPES[e.type]
      and not (e.type == "character" and e.vehicle) and solid(layers, e) then
      local x1, y1, x2, y2 = box_of(e)
      if x1 then list[#list + 1] = { x1, y1, x2, y2 } end
    end
  end
  local names = {}
  for layer in pairs(layers) do names[#names + 1] = layer end
  -- tiles it can't read count as water: the careful way
  local function water(x1, y1, x2, y2)
    local n
    pcall(function()
      n = c.surface.count_tiles_filtered({ area = { { x1, y1 }, { x2, y2 } }, collision_mask = names, limit = 1 })
    end)
    return n == nil or n > 0
  end
  local any_water = water(at.x - reach, at.y - reach, at.x + reach, at.y + reach)
  local steps = math.max(1, math.ceil(r * theta / SWEEP_STEP))
  local ds, dtheta = r * theta / steps, math.abs(turn) / steps
  for _ = 1, steps do
    local mx, my = heading(o + sense * dtheta / 2)
    x, y, o = x + mx * ds, y + my * ds, o + sense * dtheta
    -- the guard's room: TURN_MARGIN ahead and behind, its lane's side margin
    -- beside, and the lane it keeps clear beyond the nose at that speed
    local body = body_rect(x, y, o, hl, hw, TURN_MARGIN, GUARD_SIDE_MARGIN)
    local lane = M.swept_lane({ x = x, y = y }, o, hl, hw, 1, stop, GUARD_SIDE_MARGIN, true)
    for _, b in ipairs(list) do
      if M.lane_hits_box(body, b[1], b[2], b[3], b[4]) or M.lane_hits_box(lane, b[1], b[2], b[3], b[4]) then
        return false
      end
    end
    if any_water then
      -- the body and the lane it keeps clear (their bounding boxes: wider,
      -- the careful way)
      local ex = math.abs(body.fx) * body.half_len + math.abs(body.fy) * body.half_w
      local ey = math.abs(body.fy) * body.half_len + math.abs(body.fx) * body.half_w
      if water(x - ex, y - ey, x + ex, y + ey) then return false end
      local la = M.lane_area(lane)
      if water(la[1][1], la[1][2], la[2][1], la[2][2]) then return false end
    end
  end
  return true
end

-- The first corner on the route ahead (from waypoint `from_wp`, past
-- waypoint `after`, within CORNER_SCAN tiles of the vehicle) that the vehicle
-- can't sweep in one turn: {wp, at, heading (of the next stretch), turn,
-- resume (the first waypoint of the next stretch)}, or nil. A stretch's
-- heading is measured over CORNER_STRETCH tiles, so a corner the route cuts
-- with a few short diagonal steps is one corner.
function M.next_corner(c, car, path, from_wp, after)
  local pos = car.position
  for j = math.max(from_wp or 1, (after or 0) + 1, 2), #path - 1 do
    if dist_sq(pos, path[j]) > CORNER_SCAN * CORNER_SCAN then break end
    local in_from = index_along(path, j, -1, CORNER_STRETCH)
    local out_from = index_along(path, j, 1, CORNER_STRETCH)
    local h_in = desired_orientation(path[in_from], path[j])
    local turn = wrap(desired_orientation(path[j], path[out_from]) - h_in)
    if math.abs(turn) >= CORNER_MIN_TURN then
      -- the next stretch: where the bend has ended
      local out_to = index_along(path, out_from, 1, CORNER_STRETCH)
      local h_out = out_to > out_from and desired_orientation(path[out_from], path[out_to])
        or desired_orientation(path[j], path[out_from])
      turn = wrap(h_out - h_in)
      -- the corner itself: where the stretch in meets the stretch out
      local at = { x = path[j].x, y = path[j].y }
      local in_x, in_y = heading(h_in)
      local out_x, out_y = heading(h_out)
      local out_start = out_to > out_from and path[out_from] or path[j]
      local cross = in_x * out_y - in_y * out_x
      if math.abs(cross) > 0.2 then
        local shift = ((out_start.x - at.x) * out_y - (out_start.y - at.y) * out_x) / cross
        if math.abs(shift) <= 2 * CORNER_STRETCH then at = { x = at.x + in_x * shift, y = at.y + in_y * shift } end
      end
      if math.abs(turn) >= CORNER_MIN_TURN and not M.sweep_fits(c, car, at, h_in, turn) then
        return { wp = j, at = at, heading = h_out % 1, turn = turn, resume = out_from }
      end
    end
  end
  return nil
end

local UNKNOWN_NOTE = " (its collision data can't be read, so I count it as solid)"

-- UNKNOWN_NOTE when the guards only count the entity `e` as solid because
-- its mask can't be read (#74), else "".
local function unknown_note(car, e)
  local layers = vehicle_layers(car)
  return (layers and collides(layers, e) == nil) and UNKNOWN_NOTE or ""
end

-- The vehicle's own collision mask can't be read: the guard can't tell what
-- it would hit, so it isn't driven at all (#74).
local function unreadable_result(c, car)
  c.riding_state = { acceleration = defines.riding.acceleration.braking, direction = defines.riding.direction.straight }
  return {
    status = "failed",
    detail = string.format(
      "stopped the %s at (%.1f, %.1f): its collision data can't be read, so the guard can't tell what it would "
      .. "hit and I won't drive it — exit_vehicle and walk", car.name, car.position.x, car.position.y),
    unreadable = true,
  }
end

-- `hit` is the entity in the way, or {name, position} when the report is
-- made again later, then with `unreadable` as it was: the guard only counted
-- it as solid because its mask can't be read (#74). (Only keys a LuaEntity
-- has are read from `hit`: it raises on any other.)
local function blocked_result(c, car, hit, goal, unreadable)
  c.riding_state = { acceleration = defines.riding.acceleration.braking, direction = defines.riding.direction.straight }
  if unreadable == nil then unreadable = unknown_note(car, hit) ~= "" end
  return {
    status = "failed",
    detail = string.format(
      "stopped the %s at (%.1f, %.1f): your %s at (%.1f, %.1f)%s is in the way and I won't drive through it — "
      .. "the way to (%.1f, %.1f) is blocked for the vehicle; walk instead or pick a goal with a clear lane",
      car.name, car.position.x, car.position.y, hit.name, hit.position.x, hit.position.y,
      unreadable and UNKNOWN_NOTE or "", goal.x, goal.y),
    blocked = { name = hit.name, x = hit.position.x, y = hit.position.y, unreadable = unreadable or nil },
    -- unknown data: the drive holds here, no manoeuvre or new route around it
    unreadable = unreadable or nil,
  }
end

local function wedged_result(c, car, hit)
  c.riding_state = { acceleration = defines.riding.acceleration.braking, direction = defines.riding.direction.straight }
  return {
    status = "failed",
    detail = string.format(
      "the %s at (%.1f, %.1f) is wedged right beside your %s at (%.1f, %.1f)%s: it can't drive off without scraping "
      .. "it, so I won't move it — exit_vehicle and walk, or move that %s",
      car.name, car.position.x, car.position.y, hit.name, hit.position.x, hit.position.y, unknown_note(car, hit),
      hit.name),
    blocked = { name = hit.name, x = hit.position.x, y = hit.position.y },
    wedged = true,
  }
end

local function touched_result(c, car, hit)
  c.riding_state = { acceleration = defines.riding.acceleration.braking, direction = defines.riding.direction.straight }
  return {
    status = "failed",
    detail = string.format(
      "stopped the %s at (%.1f, %.1f) at once: it bumped your %s at (%.1f, %.1f)%s and I won't push on — "
      .. "check that %s, then walk or drive from open ground",
      car.name, car.position.x, car.position.y, hit.name, hit.position.x, hit.position.y, unknown_note(car, hit),
      hit.name),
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
  local main = c.get_main_inventory()
  for _, item in ipairs(main.get_contents()) do
    local inserted = 0
    pcall(function()
      local proto = prototypes.item[item.name]
      if proto.fuel_value and proto.fuel_value > 0
        and compat.burner_accepts(car.burner.fuel_categories, proto) then
        inserted = car.burner.inventory.insert({ name = item.name, count = math.min(item.count, 10), quality = item.quality })
      end
    end)
    if inserted > 0 then
      -- from the main inventory it was counted in, never the trash (#64)
      main.remove({ name = item.name, count = inserted, quality = item.quality })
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
    -- its collision data can't be read: it won't be driven (#74), so it isn't
    -- boarded or fuelled either
    if guard_blind(car) then
      return { status = "failed", unreadable = true, detail = string.format(
        "the %s at (%.1f, %.1f): its collision data can't be read, so the guard can't tell what it would hit and "
        .. "I won't drive it (I didn't get in or fuel it) — walk instead", car.name, car.position.x, car.position.y) }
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
    local n = d.shunt_total or 0
    return {
      status = "done",
      detail = string.format(
        "parked at (%.1f, %.1f)%s after %d shunting move%s — still at the wheel; exit_vehicle when you want me out",
        car.position.x, car.position.y, where, n, n == 1 and "" or "s"),
      shunt_moves = n,
    }
  end
  if type(r) == "table" and r.status == "failed" and (d.shunt_total or 0) > 0 and not r.shunt then
    r.detail = r.detail .. string.format(" (after %d shunting move%s this drive)", d.shunt_total,
      d.shunt_total == 1 and "" or "s")
    r.shunt = { moves = d.shunt_total }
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
  -- the open-spot search can't see for it either: say why (#74), not "boxed in"
  if guard_blind(car) then return unreadable_result(c, car) end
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

-- An unexpected stop right after driving: it hit something. If that is an
-- own building, the drive ends at once instead of pushing on (pushing at a
-- standstill keeps damaging it). `min_speed` (tiles/tick, default 0.015):
-- the speed it was driving at that counts (shunting crawls, and coasts at
-- crawl speed, so there coasting counts too). Returns
-- the building (or nil), and whether it stopped short at all.
local function contact(c, car, d, min_speed)
  local acc = defines.riding.acceleration
  if d.cmd_tick and game.tick - d.cmd_tick <= 2 and math.abs(d.cmd_speed or 0) > (min_speed or 0.015)
    and math.abs(car.speed) < 0.002 and (d.cmd_acc == acc.accelerating or d.cmd_acc == acc.reversing
      -- a crawl coasts at its speed: stopping dead from there is a hit too
      or (min_speed and d.cmd_acc == acc.nothing)) then
    d.cmd_tick = nil
    return M.touching(c, car), true
  end
  return nil, false
end

-- Start shunting toward `heading` at `at` (a corner, or a missed waypoint).
local function begin_shunt(d, kind, at, heading_, wp, resume)
  d.shunt = { kind = kind, at = at, heading = heading_, wp = wp, resume = resume, moves = 0,
    stage = "stop", stage_tick = game.tick }
  d.phase = "shunt"
end

-- A missed waypoint (no progress, or stopped short of it by a building or
-- stuck: `cause` is that failure): start shunting to face it, once per
-- waypoint, unless it faces it already or is on a leg out. Returns true when
-- shunting started.
local function shunt_missed(c, car, d, cause)
  if d.escape or not d.path or d.shunt_missed_wp == d.wp then return false end
  d.shunt_missed_wp = d.wp
  local p = d.path[d.wp]
  local h = desired_orientation(car.position, p)
  if math.abs(wrap(h - (car.orientation or 0))) <= SHUNT_TOLERANCE then return false end
  d.corner = nil
  begin_shunt(d, "missed", { x = p.x, y = p.y }, h, d.wp, d.wp)
  d.shunt.cause = cause
  return true
end

-- Blocked or stuck on the route: a fresh route from here, MAX_REPATHS times
-- per drive, then the failure `r` itself (naming the building in the way).
local function repath_or_fail(c, car, task, d, r)
  if (d.repaths or 0) < MAX_REPATHS then
    d.repaths = (d.repaths or 0) + 1
    M.brake(c)
    d.escape = nil
    return request_route(c, car, task, d)
  end
  M.brake(c)
  return r
end

-- Lost the route (swung wide, or no waypoint reached for a while): a fresh
-- route from here, MAX_OFF_ROUTE times per drive.
local function lost_route(c, car, task, d)
  d.off_route = (d.off_route or 0) + 1
  M.brake(c)
  if d.off_route > MAX_OFF_ROUTE then
    local pos = car.position
    return { status = "failed", detail = string.format(
      "kept losing the route — the %s at (%.1f, %.1f) can't follow it (too tight for its turning circle?); "
      .. "walk instead, or drive in shorter legs", car.name, pos.x, pos.y) }
  end
  d.escape = nil
  d.corner = nil
  return request_route(c, car, task, d)
end

-- One tick of shunting within drive_to. Returns (result, true) when this
-- tick ends here, (nil, false) when the route goes on this tick: facing
-- along the next stretch, or (at a corner) no move could start, where the
-- route is followed as before shunting existed. A missed waypoint it
-- couldn't turn toward goes on as it would have without shunting: after a
-- blocked or stuck lane the blocked handling (new routes, then the building
-- in the way), after no progress a new route.
local function run_shunt(c, car, task, d)
  local r = M.shunt_tick(c, car, d)
  if r == nil or type(r) == "table" then return r, true end
  local s = d.shunt
  d.shunt, d.phase = nil, "route"
  d.steer = {} -- a fresh stuck watch for the route
  d.progress_wp, d.progress_tick = d.wp, game.tick
  if s.kind == "corner" then
    d.corner, d.corner_after = nil, s.wp
    if r == "aligned" then d.wp = math.max(d.wp, s.resume or d.wp) end
    d.progress_wp = d.wp
    return nil, false
  end
  if r == "aligned" then return nil, false end
  local cause = s.cause
  if cause then
    if cause.blocked then
      -- said from where it stands now (shunting may have moved it)
      local b = cause.blocked
      cause = blocked_result(c, car, { name = b.name, position = { x = b.x, y = b.y } }, task.target,
        b.unreadable or false)
    end
    return repath_or_fail(c, car, task, d, cause), true
  end
  return lost_route(c, car, task, d), true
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
      d.corner, d.corner_after, d.corner_wp, d.shunt_missed_wp = nil, nil, nil, nil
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

  if d.phase == "shunt" then
    local r, stop = run_shunt(c, car, task, d)
    if stop then return r end
  end

  -- a bump by the route's last command ends the drive before anything else
  -- is decided: steering checks it too, but a hand-over to shunting or a
  -- fresh route would skip it
  local bump = contact(c, car, d.steer or {})
  if bump then return touched_result(c, car, bump) end

  -- phase "route": pure pursuit along the waypoints (not past a corner the
  -- vehicle has to shunt at)
  local path, pos = d.path, car.position
  -- corners first, from the waypoint it steers at now: the look-ahead below
  -- must not skip a bend close by (it stops at a corner found)
  if not d.escape and not d.corner and d.wp < #path
    and (d.wp ~= d.corner_wp or game.tick - (d.corner_tick or 0) >= CORNER_CHECK_TICKS) then
    d.corner_wp, d.corner_tick = d.wp, game.tick
    d.corner = M.next_corner(c, car, path, d.wp, d.corner_after)
  end
  while d.wp < #path and not (d.corner and d.wp >= d.corner.wp)
    and dist_sq(pos, path[d.wp]) < LOOKAHEAD * LOOKAHEAD do
    d.wp = d.wp + 1
  end
  if d.wp ~= d.progress_wp then
    d.progress_wp, d.progress_tick = d.wp, game.tick
  end
  if d.wp < #path and dist_sq(pos, path[d.wp]) > (LOOKAHEAD + OFF_ROUTE) ^ 2 then
    -- swung wide: a fresh route from here (the old one is far away), before
    -- anything else steers back to it
    return lost_route(c, car, task, d)
  end
  local r
  if d.corner and d.wp >= d.corner.wp and game.tick - d.progress_tick <= NO_PROGRESS_TICKS then
    -- a corner it can't sweep: stop at it (or where its lane ends), then shunt
    local k = d.corner
    local near = half_size(car) + CORNER_NEAR
    local at = dist_sq(pos, k.at) <= near * near
    if not at then
      -- up to it no faster than it turns on a TURN_RADIUS circle (the speed
      -- the corner was judged at)
      r = M.steer(c, car, k.at, near, d.steer, { pass_through = true, final = task.target, cap = M.corner_speed(car) })
      at = r == "arrived"
    end
    if at then
      begin_shunt(d, "corner", k.at, k.heading, k.wp, k.resume)
      local stop
      r, stop = run_shunt(c, car, task, d)
      if stop then return r end
      return M.follow_route(c, car, task, d) -- facing along the next stretch already: drive on
    end
  elseif d.wp >= #path then
    r = drive_leg(c, car, goal, arrive, d, d.escape and { pass_through = true, final = task.target } or nil)
    if r == "arrived" and leg_arrived(d) then return nil end
  elseif game.tick - d.progress_tick > NO_PROGRESS_TICKS then
    -- circling without reaching the next waypoint: shunt to face it first
    -- (once per waypoint), else a fresh route from here
    if shunt_missed(c, car, d) then
      local stop
      r, stop = run_shunt(c, car, task, d)
      if stop then return r end
      return nil
    end
    return lost_route(c, car, task, d)
  else
    r = drive_leg(c, car, path[d.wp], 1, d, { pass_through = true, final = task.target })
    if r == "arrived" then r = nil end
  end
  -- wedged, bumped, out of fuel or unknown collision data: no recovery
  local recoverable = type(r) == "table" and r.status == "failed" and not r.wedged and not r.unreadable
    and not r.detail:find("out of fuel", 1, true)
  if recoverable and d.phase == "route" and shunt_missed(c, car, d, r) then
    -- stopped short of the waypoint by a building or stuck: shunt to face it
    -- first (once per waypoint), then the route goes on
    local stop
    r, stop = run_shunt(c, car, task, d)
    if stop then return r end
    return nil
  end
  if recoverable then
    -- blocked or stuck: a fresh route from here, a few times
    return repath_or_fail(c, car, task, d, r)
  end
  return r
end

-- The riding direction for a steering (1 = right, -1 = left, nil/0 = straight).
local function dir_of(turn)
  local rdir = defines.riding.direction
  if turn == 1 then return rdir.right end
  if turn == -1 then return rdir.left end
  return rdir.straight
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

-- ------------------------------------------------------------ shunting (#59)

-- The own building nearest the vehicle's body (for the report), or nil.
local function nearest_own(c, car)
  local hl, hw = half_size(car)
  local p = car.position
  local best, best_d
  for _, o in ipairs(own_obstacles(c, car, hl + hw + 2)) do
    local b = o.box
    local dx = math.max(b[1] - p.x, 0, p.x - b[3])
    local dy = math.max(b[2] - p.y, 0, p.y - b[4])
    local dd = dx * dx + dy * dy
    if not best or dd < best_d then best, best_d = o.e, dd end
  end
  return best
end

-- Shunting at a corner ends here: the report names where, the corner, the
-- building that stopped a move (`blocked`, "in the way") or else only the
-- nearest own building (`nearest`), and the moves.
local function shunt_failed(c, car, d, s, why)
  M.brake(c)
  local hit = (s.hit and s.hit.valid) and s.hit or nil
  local near = not hit and nearest_own(c, car) or nil
  local what
  if hit then
    what = string.format("the building in the way is your %s at (%.1f, %.1f)%s", hit.name, hit.position.x,
      hit.position.y, unknown_note(car, hit))
  elseif near then
    what = string.format("the nearest own building is your %s at (%.1f, %.1f)%s", near.name, near.position.x,
      near.position.y, unknown_note(car, near))
  else
    what = "no building of yours is in reach (trees, rocks, water or cliffs?)"
  end
  local corner = s.kind == "corner" and string.format("the corner at (%.1f, %.1f)", s.at.x, s.at.y)
    or string.format("the missed waypoint (%.1f, %.1f)", s.at.x, s.at.y)
  local r = {
    status = "failed",
    detail = string.format(
      "stopped the %s at (%.1f, %.1f), shunting at %s: %s (%d shunting moves there, %d this drive; "
      .. "limits %d per corner, %d per drive); %s — clear the way, or exit_vehicle and walk",
      car.name, car.position.x, car.position.y, corner, why, s.moves, d.shunt_total or 0,
      SHUNT_MAX_PER_CORNER, SHUNT_MAX_PER_DRIVE, what),
    shunt = { moves = d.shunt_total or 0, corner_moves = s.moves, corner = { x = s.at.x, y = s.at.y } },
  }
  if hit then r.blocked = { name = hit.name, x = hit.position.x, y = hit.position.y } end
  if near then r.nearest = { name = near.name, x = near.position.x, y = near.position.y } end
  return r
end

-- The lane a move keeps clear beyond the nose (tail): a crawl stops well within.
-- (checked every tick: two ticks of reaction, then braking)
local function shunt_reach(speed_tps)
  return SHUNT_LANE_REACH + 2 * speed_tps / 60 + speed_tps * speed_tps / (2 * BRAKE_DECEL)
end

-- Simulate one move from `pose` {x, y, o}: `gear` (1 forward, -1 back) with
-- the steering `turn` (1 right, -1 left, 0 straight) at crawl speed, the way
-- the vehicle turns (see the header), under the same guard the move gets on
-- every tick: no own building touched, none that is clear now comes within
-- TURN_MARGIN ahead or behind or SHUNT_SIDE_KEEP beside the body (so it never
-- ends wedged), none in the lane SHUNT_LANE_REACH beyond the nose
-- (tail). The move ends there, after SHUNT_MOVE_DIST tiles or SHUNT_MOVE_TICKS,
-- facing `target` or turned past it. Returns the end pose and the ticks
-- driven (0: it can't start), and the building that stopped it.
local function simulate_move(car, list, clear_now, pose, gear, turn, target)
  local hl, hw = half_size(car)
  local v = SHUNT_SPEED_TPS / 60
  local sense = 0
  if turn ~= 0 then
    sense = M.rotation_sense(car, turn, gear * v)
    if not sense then return pose, 0 end -- unknown: no turning backward
  end
  local rate = M.rotation_rate(car, v)
  local reach = shunt_reach(SHUNT_SPEED_TPS)
  local x, y, o = pose.x, pose.y, pose.o
  local toward = sense ~= 0 and wrap(target - o) * sense > 0
  local moved = 0
  local trail = { { x = x, y = y, o = o } }
  for k = 1, SHUNT_MOVE_TICKS do
    local mx, my = heading(o + sense * rate / 2)
    local nx, ny, no = x + mx * v * gear, y + my * v * gear, o + sense * rate
    local touch = body_rect(nx, ny, no, hl, hw, 0)
    local near = body_rect(nx, ny, no, hl, hw, TURN_MARGIN, SHUNT_SIDE_KEEP)
    local lane = M.swept_lane({ x = nx, y = ny }, no, hl, hw, gear, reach, GUARD_SIDE_MARGIN, true)
    for i, ob in ipairs(list) do
      local bx = ob.box
      if M.lane_hits_box(touch, bx[1], bx[2], bx[3], bx[4])
        or (clear_now[i] and M.lane_hits_box(near, bx[1], bx[2], bx[3], bx[4]))
        or M.lane_hits_box(lane, bx[1], bx[2], bx[3], bx[4]) then
        -- the move's guard looks TURN_TICKS ahead, so it ends that much earlier
        local n = math.max(0, k - 1 - TURN_TICKS)
        return trail[n + 1], n, seen(car, ob.e)
      end
    end
    x, y, o = nx, ny, no
    trail[k + 1] = { x = x, y = y, o = o }
    moved = moved + v
    local diff = wrap(target - o)
    if math.abs(diff) <= SHUNT_TOLERANCE or moved >= SHUNT_MOVE_DIST or (toward and diff * sense < 0) then
      return { x = x, y = y, o = o }, k
    end
  end
  return { x = x, y = y, o = o }, SHUNT_MOVE_TICKS
end

-- The next move: of the moves that can start now (forward and back; turning
-- toward the next stretch, straight for room, or turning away to get out of
-- a tight spot), the one that leaves the vehicle facing closest to it after
-- this move and the best turning move after it; ties go to turning toward
-- it, in the other gear than the last move (so a manoeuvre usually
-- alternates back and forward; the same gear again wins only on a better
-- score, e.g. when the other gear has no room). Returns {gear, turn, ticks} or nil and the building in the
-- way of the most promising move.
local function plan_move(c, car, s, target)
  local hl, hw = half_size(car)
  local list = own_obstacles(c, car, hl + hw + 2 * SHUNT_MOVE_DIST + shunt_reach(SHUNT_SPEED_TPS) + 1)
  local p, o = car.position, car.orientation or 0
  local pose = { x = p.x, y = p.y, o = o }
  local now = body_rect(p.x, p.y, o, hl, hw, TURN_MARGIN, SHUNT_SIDE_KEEP)
  local clear_now = {}
  for i, ob in ipairs(list) do
    local b = ob.box
    clear_now[i] = not M.lane_hits_box(now, b[1], b[2], b[3], b[4])
  end
  local start = math.abs(wrap(target - o))
  local sense = wrap(target - o) > 0 and 1 or -1
  local first = s.last and -s.last or 1
  local best, best_score, hit
  local order = 0
  -- the strip each gear drives into from where it stands now: the
  -- simulation starts one tick on, a turn can swing that strip off a pole
  local reach = shunt_reach(SHUNT_SPEED_TPS)
  local strip_now = { [1] = M.blocker(c, car, 1, reach, true), [-1] = M.blocker(c, car, -1, reach, true) }
  for _, kind in ipairs({ "toward", "straight", "away" }) do
    for _, gear in ipairs({ first, -first }) do
      order = order + 1
      local turn = 0
      if kind ~= "straight" then
        turn = M.steer_for(car, kind == "toward" and sense or -sense, gear)
      end
      if turn and strip_now[gear] then
        hit = hit or strip_now[gear]
        turn = nil
      end
      if turn then
        local pose_after, ticks, stopper = simulate_move(car, list, clear_now, pose, gear, turn, target)
        hit = hit or stopper
        if ticks > 0 and (math.abs(wrap(pose_after.o - o)) >= SHUNT_MIN_TURN
          or dist_sq(pose_after, pose) >= SHUNT_MIN_DIST ^ 2) then
          local after = math.abs(wrap(target - pose_after.o))
          -- and the best turning move after it
          local next_sense = wrap(target - pose_after.o) > 0 and 1 or -1
          for _, next_gear in ipairs({ -gear, gear }) do
            local next_turn = M.steer_for(car, next_sense, next_gear)
            if next_turn and after > SHUNT_TOLERANCE and s.moves + 1 < SHUNT_MAX_PER_CORNER then
              local next_pose, next_ticks = simulate_move(car, list, clear_now, pose_after, next_gear, next_turn,
                target)
              if next_ticks > 0 then after = math.min(after, math.abs(wrap(target - next_pose.o))) end
            end
          end
          -- a move that doesn't turn toward it has to pay off clearly
          local score = math.min(after, math.abs(wrap(target - pose_after.o))) + (kind == "toward" and 0 or 0.03)
            + order * 0.002
          if after < start - 0.002 and (not best or score < best_score) then
            best, best_score = { gear = gear, turn = turn, ticks = ticks }, score
          end
        end
      end
    end
  end
  return best, hit
end

-- Has the vehicle stood (moved under 0.05 tiles) for SHUNT_STALL_TICKS
-- while it was driven? Measured on its position, so a vehicle inching
-- against something counts as standing.
local function stalled(car, s)
  local p = car.position
  if not s.still_at or dist_sq(p, s.still_at) >= 0.05 * 0.05 then
    s.still_at, s.still_tick = { x = p.x, y = p.y }, game.tick
    return false
  end
  return game.tick - s.still_tick >= SHUNT_STALL_TICKS
end

-- The pedal for crawling at SHUNT_SPEED_TPS: `v` is the speed (tiles/tick)
-- along the way it crawls, `go` the pedal that drives it that way. Rolling
-- the other way, or far too fast: brake; at crawl speed: coast.
local function crawl_pedal(v, go)
  local acc = defines.riding.acceleration
  local crawl_v = SHUNT_SPEED_TPS / 60
  if v < -0.002 or v > 2 * crawl_v then return acc.braking end
  if v >= crawl_v then return acc.nothing end
  return go
end

-- One tick of crawling forward to s.goal (up to the corner, or on out of
-- it), guarded like a move: the strip beyond the nose (the tail while it
-- still rolls back), the body's swing (a turn that isn't clear is driven
-- straight), a stall against a building. It doesn't count as a move.
-- "there" when there (approach: within SHUNT_ARRIVE; leave: there, or the
-- drive's own lane is clear at the corner speed), "stopped" when blocked,
-- off to the side, stalled or out of time (SHUNT_APPROACH_TICKS); nil while
-- it goes on; or a failure table.
local function crawl(c, car, s)
  local acc = defines.riding.acceleration
  local speed = car.speed or 0
  local ticks = game.tick - s.stage_tick
  local dist = math.sqrt(dist_sq(car.position, s.goal))
  local off = wrap(desired_orientation(car.position, s.goal) - (car.orientation or 0))
  if dist <= SHUNT_ARRIVE or s.stage == "leave"
    and M.blocker(c, car, 1, M.stopping_distance(M.corner_speed(car))) == nil then
    return "there"
  end
  if ticks >= SHUNT_APPROACH_TICKS or math.abs(off) > 0.2 then return "stopped" end
  if stalled(car, s) then
    local hit = M.touching(c, car)
    if hit then return touched_result(c, car, hit) end
    return "stopped"
  end
  -- the strip it rolls into: ahead, or behind while it still rolls back
  local sign = speed < -0.002 and -1 or 1
  local lane = M.blocker(c, car, sign, shunt_reach(math.abs(speed) * 60), true)
  if lane then s.hit = lane return "stopped" end
  local turn = sign > 0 and math.abs(off) > 0.01 and (off > 0 and 1 or -1) or 0
  local v = sign > 0 and math.max(speed, SHUNT_SPEED_TPS / 60) or speed
  if turn ~= 0 and M.turn_blocker(c, car, turn, v) then turn = 0 end
  local swing = M.turn_blocker(c, car, turn, v)
  if swing then s.hit = swing return "stopped" end
  local w = M.wedged(c, car)
  if w then return wedged_result(c, car, w) end
  ride(c, car, s, crawl_pedal(speed, acc.accelerating), dir_of(turn))
  return nil
end

-- One tick of shunting. Returns nil while it goes on, "aligned" when the
-- vehicle faces along the next stretch and stands (or has crawled on out of
-- the corner as far as it could), "stuck" when the route should go on as it
-- would have without shunting (no move can start; a missed waypoint out of
-- moves or not stopping), or a failure table (only at a detected corner,
-- and for wedged, bumped or unreadable collision data).
local function shunt_step(c, car, d)
  local acc = defines.riding.acceleration
  local rdir = defines.riding.direction
  local s = d.shunt
  local speed = car.speed or 0
  if guard_blind(car) then
    -- the guard can't tell what the vehicle would hit: no crawl, no move
    return shunt_failed(c, car, d, s, "its collision data can't be read, so no move can be guarded")
  end
  local bumped, halted = contact(c, car, s, CONTACT_CRAWL_SPEED)
  if bumped then return touched_result(c, car, bumped) end
  local diff = wrap(s.heading - (car.orientation or 0))
  local corner = s.kind == "corner"

  if s.stage == "move" then
    local m = s.move
    local moved = math.sqrt(dist_sq(car.position, m.from))
    local ticks = game.tick - m.tick
    -- as planned: facing along the next stretch, turned past it (a move
    -- turning away ends where the plan ended it), its distance or its time;
    -- or it stopped short against something
    local done = halted or math.abs(diff) <= SHUNT_TOLERANCE or moved >= SHUNT_MOVE_DIST
      or ticks >= SHUNT_MOVE_TICKS or (m.sense and m.toward and diff * m.sense < 0)
      or moved >= m.ticks * SHUNT_SPEED_TPS / 60
    if not done and stalled(car, s) then
      -- driving and not moving (any more): against something
      local hit = M.touching(c, car)
      if hit then return touched_result(c, car, hit) end
      done = true
    end
    if not done then
      -- right before every tick of the move: its lane and the body's swing
      local hit = M.blocker(c, car, m.gear, shunt_reach(math.abs(speed) * 60), true)
      -- the body over the next ticks (straight moves too: drift)
      hit = hit or M.turn_blocker(c, car, m.turn, (math.abs(speed) > 0.002 and speed or m.gear * SHUNT_SPEED_TPS / 60))
      if hit then s.hit, done = hit, true end
    end
    if not done then
      local w = M.wedged(c, car)
      if w then return wedged_result(c, car, w) end
      ride(c, car, s, crawl_pedal(speed * m.gear, m.gear > 0 and acc.accelerating or acc.reversing), dir_of(m.turn))
      return nil
    end
    s.stage, s.stage_tick = "stop", game.tick
  end

  if s.stage == "approach" or s.stage == "leave" then
    -- stopped short against something: the crawl ends on this tick
    local r = halted and "stopped" or crawl(c, car, s)
    if r ~= "there" and r ~= "stopped" then return r end
    if s.stage == "leave" then
      -- out of the corner as far as it could crawl: the route goes on from
      -- here, guarded as ever (it names a building in the way, or asks again)
      M.brake(c)
      return "aligned"
    end
    s.stage, s.stage_tick, s.approached = "stop", game.tick, true
    if halted then
      ride(c, car, s, acc.braking, rdir.straight)
      return nil
    end
  end

  if s.stage == "stop" then
    if math.abs(speed) >= 0.003 then
      if game.tick - s.stage_tick > SHUNT_STOP_TICKS then
        if not corner then M.brake(c) return "stuck" end
        return shunt_failed(c, car, d, s, "it didn't come to a stop to shunt")
      end
      ride(c, car, s, acc.braking, rdir.straight)
      return nil
    end
    ride(c, car, s, acc.nothing, rdir.straight)
    if corner and not s.approached then
      local w = M.wedged(c, car)
      if w then return wedged_result(c, car, w) end
      s.stage, s.stage_tick, s.still_at, s.approached = "approach", game.tick, nil, true
      s.from, s.goal = { x = car.position.x, y = car.position.y }, s.at
      return nil
    end
    s.stage = "decide"
  end

  -- standing: facing along the next stretch (then on at a crawl until the
  -- drive's own guard has room), or the next move
  if math.abs(diff) <= SHUNT_TOLERANCE then
    if not corner or M.blocker(c, car, 1, M.stopping_distance(M.corner_speed(car))) == nil then
      return "aligned"
    end
    local w = M.wedged(c, car)
    if w then return wedged_result(c, car, w) end
    local fx, fy = heading(s.heading)
    local hl = half_size(car)
    s.stage, s.stage_tick, s.still_at = "leave", game.tick, nil
    s.from = { x = car.position.x, y = car.position.y }
    s.goal = { x = car.position.x + fx * (2 * hl + 1), y = car.position.y + fy * (2 * hl + 1) }
    return nil
  end
  local out_of_moves
  if s.moves >= SHUNT_MAX_PER_CORNER then
    out_of_moves = string.format(
      "out of shunting moves for this corner (%d) before it faced along the next stretch", SHUNT_MAX_PER_CORNER)
  elseif (d.shunt_total or 0) >= SHUNT_MAX_PER_DRIVE then
    out_of_moves = string.format(
      "out of shunting moves for this drive (%d) before it faced along the next stretch", SHUNT_MAX_PER_DRIVE)
  end
  if out_of_moves then
    if not corner then M.brake(c) return "stuck" end
    return shunt_failed(c, car, d, s, out_of_moves)
  end
  local w = M.wedged(c, car)
  if w then return wedged_result(c, car, w) end
  local plan, hit = plan_move(c, car, s, s.heading)
  if plan then
    -- right before it starts: the strip it drives into and the body's swing
    -- from where it stands now (the plan looked one tick on)
    local now = M.blocker(c, car, plan.gear, shunt_reach(SHUNT_SPEED_TPS), true)
      or M.turn_blocker(c, car, plan.turn, plan.gear * SHUNT_SPEED_TPS / 60)
    if now then plan, hit = nil, now end
  end
  if not plan then
    s.hit = hit or s.hit
    if corner and math.abs(diff) >= CORNER_MIN_TURN then
      -- no move that keeps clear, and still a corner's worth to go: give up
      -- here. Less than that is a bend the drive follows (and guards) as
      -- before.
      return shunt_failed(c, car, d, s, "no shunting move left that keeps clear of your buildings")
    end
    M.brake(c)
    return "stuck"
  end
  local gear, turn = plan.gear, plan.turn
  if speed * gear < -0.0001 then
    -- still rolling the other way: a car would steer with the other sense
    -- for that tick; wait for the standstill, the move isn't counted yet
    ride(c, car, s, acc.braking, rdir.straight)
    s.stage, s.stage_tick = "stop", game.tick
    return nil
  end
  -- a guard found an unknown entity this tick: no move is counted or started
  -- (shunt_tick ends the drive with it)
  if unknown_seen then return nil end
  s.moves = s.moves + 1
  d.shunt_total = (d.shunt_total or 0) + 1
  s.last = gear
  local msense = turn ~= 0 and M.rotation_sense(car, turn, gear) or nil
  s.move = { gear = gear, turn = turn, sense = msense, toward = msense ~= nil and diff * msense > 0,
    from = { x = car.position.x, y = car.position.y }, tick = game.tick, ticks = plan.ticks }
  s.stage, s.still_at = "move", nil
  ride(c, car, s, gear > 0 and acc.accelerating or acc.reversing, dir_of(turn))
  return nil
end

-- One tick of driving `car` toward `goal`: continuous steering, braking near
-- the goal, reversing when stuck, never into an own building. `d` keeps the
-- state between ticks. Returns "arrived" once stopped within arrive_within
-- (opts.pass_through: as soon as it is within, still rolling — for route
-- waypoints; opts.final names the real destination in failures), nil while driving, or a {status = "failed"} table; a failure
-- caused by an own building carries `blocked = {name, x, y}`. Shared with
-- vehicle combat (vehicle_fight.lua).
local function steer_step(c, car, goal, arrive_within, d, opts)
  local acc = defines.riding.acceleration
  local rdir = defines.riding.direction
  local pos = car.position
  local dist = math.sqrt(dist_sq(pos, goal))
  local speed_tps = math.abs(car.speed) * 60 -- tiles per second

  -- the guard needs the vehicle's collision mask: unreadable, no driving (#74)
  if guard_blind(car) then return unreadable_result(c, car) end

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
        -- the nose still turns toward the goal: a car backing up needs the
        -- wheel the other way
        local back = rdir.straight
        if not d.reverse_straight and steer ~= rdir.straight then
          back = dir_of(M.steer_for(car, steer == rdir.right and 1 or -1, -1))
        end
        ride(c, car, d, acc.reversing, back)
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
  if opts and opts.cap then cap = math.min(cap or math.huge, opts.cap) end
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
local function steer_back_step(c, car, goal, arrive_within, d, opts)
  local acc = defines.riding.acceleration
  local rdir = defines.riding.direction
  local pos = car.position
  local dist = math.sqrt(dist_sq(pos, goal))
  local speed_tps = math.abs(car.speed) * 60

  -- the guard needs the vehicle's collision mask: unreadable, no driving (#74)
  if guard_blind(car) then return unreadable_result(c, car) end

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

  -- the rear points at the goal: the body turns clockwise for diff > 0, which
  -- a tank does steering right and a car backing up steering left (unknown:
  -- straight)
  local diff = (desired_orientation(pos, goal) - (car.orientation + 0.5) + 0.5) % 1 - 0.5
  local steer = rdir.straight
  if diff > 0.01 then
    steer = dir_of(M.steer_for(car, 1, -1))
  elseif diff < -0.01 then
    steer = dir_of(M.steer_for(car, -1, -1))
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

-- The unknown entity a guard found during this tick (see `seen`), cleared.
local function take_unknown()
  local e = unknown_seen
  unknown_seen = nil
  if e and e.valid then return e end
  return nil
end

-- steer, steer_back and shunt_tick run their tick, then hold on an unknown
-- entity any guard found in it: a failure the tick made anyway stays (marked
-- `unreadable`: no recovery after it), anything else becomes the report.
local function held(c, car, r, e, report)
  if not e then return r end
  if type(r) == "table" and r.status == "failed" then
    r.unreadable = true
    -- the text is all the caller sees: name the unreadable one too, unless
    -- the failure names it already
    local named = string.format("%s at (%.1f, %.1f)%s", e.name, e.position.x, e.position.y, UNKNOWN_NOTE)
    if type(r.detail) == "string" and not r.detail:find(named, 1, true) then
      r.detail = r.detail .. string.format(
        "; a guard also found your %s at (%.1f, %.1f), whose collision data can't be read, so I count it as solid "
        .. "and hold here", e.name, e.position.x, e.position.y)
    end
    return r
  end
  return report()
end

function M.steer(c, car, goal, arrive_within, d, opts)
  unknown_seen = nil
  local r = steer_step(c, car, goal, arrive_within, d, opts)
  local e = take_unknown()
  return held(c, car, r, e, function() return blocked_result(c, car, e, (opts and opts.final) or goal, true) end)
end

function M.steer_back(c, car, goal, arrive_within, d, opts)
  unknown_seen = nil
  local r = steer_back_step(c, car, goal, arrive_within, d, opts)
  local e = take_unknown()
  return held(c, car, r, e, function() return blocked_result(c, car, e, (opts and opts.final) or goal, true) end)
end

function M.shunt_tick(c, car, d)
  unknown_seen = nil
  local r = shunt_step(c, car, d)
  local e = take_unknown()
  return held(c, car, r, e, function()
    d.shunt.hit = e
    local f = shunt_failed(c, car, d, d.shunt, "a building in the way can't be read")
    f.unreadable = true
    return f
  end)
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
