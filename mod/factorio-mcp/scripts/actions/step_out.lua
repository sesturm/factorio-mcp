-- Step out of ground fire before a job acts (#96). A character placing
-- turrets, inserting ammo, waiting or on defend duty doesn't move by itself,
-- so it used to stand in spitter acid until it died. tasks.lua calls
-- M.guard right before every runner tick (rule A.1: checked at the moment of
-- action); movement jobs (walk_to, drive_to, follow_player while its own
-- walk is under way), drivers and a fight below its flee_below health (its
-- own retreat walks it away) are left alone. Any other fight steps out too.
--
-- The step out is one straight walk in one of the 8 directions the engine
-- walks in, set directly through walking_state (no pathfinder: every phase
-- of a general walker was one more edge case). While the character stands in
-- a fire (a fire reaching its position, or a fire hit felt right there:
-- hazards.standing_in), the runner is held and, for each direction, the
-- first point along the ray RAY_MIN..RAY_MAX tiles out (every RAY_STEP) that
-- is out of fire (no fire and no recorded hit within hazards.CLEAR_RADIUS)
-- is a candidate. A candidate counts only when the whole straight segment
-- from the character to it, sampled every SAMPLE tiles, passes:
--   * fit: known ground a character can stand on, none of our own entities
--     on it (belts too: they carry a character); inside a building the
--     character is stuck in at the start (one that collides with a
--     character) only the room check is skipped, and only that building is
--     no footprint (the target lies outside it, so the segment leaves it);
--     our own entities it stands on at the start without colliding (a
--     rail) are no footprint either, only those very ones;
--   * enemies (the visible ones, and enemy turrets and worms on charted
--     ground even in fog), strictly against the step's ORIGIN (where it
--     began; never against where the character stands now, so a zig-zag
--     can't creep): no sample closer than the origin minus ENEMY_SLACK =
--     0.25 (an accepted tolerance) to the nearest enemy or to any whose
--     range reaches the origin, and none in the range of one whose range
--     doesn't (prototype range, capped at RANGE_CAP, plus RANGE_MARGIN; an
--     unreadable range counts as RANGE_CAP, spawners 0);
--   * fire: the fires the character stands in (at the origin or now), and
--     the hits around it, may be crossed only moving away from them: the
--     distance to their centre never drops more than ENEMY_SLACK below the
--     one at first sight in the step (fixed, so new picks can't add it up;
--     the origin's for those there when the step began, the one from where
--     it stood for a fire that landed later);
--     every other fire and hit keeps CLEAR_RADIUS.
-- The nearest candidate wins, ties going to the one farther from the
-- nearest enemy. Every tick of the step the rest of the segment (from where
-- the character stands, in the chosen direction, up to the target) is
-- checked again the same way, then walking_state is set; when that fails, or
-- the body doesn't move, the character stops and a new direction is picked
-- from where it stands (same origin), at most MAX_REPICKS times.
--
-- Bounded: no candidate, too many picks or not out within STEP_TICKS of the
-- first sight of the fire fails the job with the acid reason and the
-- refusals per kind. A job whose runner keeps taking the character back
-- into fire ends too: a step-out counts as a re-entry only when the runner
-- moved it more than REENTRY_MOVE (summed tick by tick) since the last
-- step-out ended and the fire is one it already stepped out of in this job
-- or was already there then (KNOWN_RADIUS around the end; unreadable counts
-- as there). Standing still never counts, whatever lands or spreads. At the
-- MAX_REENTRIES-th re-entry within REENTRY_WINDOW_TICKS the character still
-- steps out by the rules above, and only then the job fails; it never ends
-- standing in fire. A body, ground, enemies or fire that can't be read
-- hold the step for MAX_UNREAD_TICKS, then the job fails with that reason;
-- with no body at all (dead) the guard stands back. The runner resumes
-- where it left off once the character is out; however the job ends,
-- M.stop stops the character and drops the step.
local hazards = require("scripts.hazards")
local vision = require("scripts.vision")
local events = require("scripts.events")
local companion = require("scripts.companion")

local M = {}

M.STEP_TICKS = 5 * 60
M.RAY_MIN, M.RAY_MAX, M.RAY_STEP = 1.5, 6, 0.5
M.MAX_REPICKS = 8
local SAMPLE = 0.5
local ENEMY_SLACK = 0.25        -- accepted tolerance against the one fixed origin
local MAX_UNREAD_TICKS = 3      -- an unreadable check holds this often, then the job fails
local STUCK_TICKS = 15          -- the body doesn't move this long: pick again
local RANGE_CAP = 60            -- attack ranges are capped here; an unreadable one counts as this
local RANGE_MARGIN = 1          -- the character's own size and a little room
local CHAR_HALF = 0.2           -- half the character's collision box
local ENEMY_TYPES = { "unit", "unit-spawner", "turret", "spider-unit", "segmented-unit" }
-- enemies that don't move: known (charted) ones count even in fog
local STATIC_TYPES = { "turret", "ammo-turret", "fluid-turret", "electric-turret" }
-- a runner taking the character back into fire: at most this many re-entries in this window
M.MAX_REENTRIES, M.REENTRY_WINDOW_TICKS = 5, 60 * 60
local REENTRY_MOVE = 0.1        -- the runner moved it more than this since the last step-out: it walked in
local KNOWN_RADIUS = 32         -- fires around the end of a step-out that count as known there
local SAME_FIRE = 0.05          -- fires don't move: one at the same place is the same fire
-- jobs that move the character themselves (follow_player only while its own walk is under way)
M.EXEMPT = { walk_to = true, drive_to = true }
-- our things that are no footprint to keep off (they move, or are no building)
local NOT_FOOTPRINT = { character = true, ["character-corpse"] = true, fire = true, sticker = true, stream = true,
  projectile = true, ["construction-robot"] = true, ["logistic-robot"] = true, ["combat-robot"] = true,
  ["item-entity"] = true, ["smoke-with-trigger"] = true }

local D = 1 / math.sqrt(2)
-- the 8 walking directions: name in defines.direction and unit vector (y grows south)
local DIRECTIONS = {
  { "north", 0, -1 }, { "northeast", D, -D }, { "east", 1, 0 }, { "southeast", D, D },
  { "south", 0, 1 }, { "southwest", -D, D }, { "west", -1, 0 }, { "northwest", -D, -D },
}

local function dist(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) end
local function failed(detail) return { status = "failed", detail = detail } end

local function body_id(c)
  local id
  pcall(function() id = c.unit_number end)
  return id
end

local function stand(c) pcall(function() c.walking_state = { walking = false } end) end

-- why directions were refused, for the failure text
local function counters() return { fire = 0, enemy = 0, blocked = 0, unknown = 0 } end

-- An enemy's attack range from its prototype, capped; spawners don't attack
-- themselves. Unreadable counts as RANGE_CAP (A.2).
local function attack_range(e)
  local okt, t = pcall(function() return e.type end)
  if okt and t == "unit-spawner" then return 0 end
  local ok, r = pcall(function() return e.prototype.attack_parameters.range end)
  if ok and type(r) == "number" and r >= 0 then return math.min(r, RANGE_CAP) end
  return RANGE_CAP
end

-- The enemies around pos as {x, y, range}, or nil and why: the visible
-- ones, and turrets and worms on known ground even in fog (they don't move;
-- as vehicle_fight's known worms).
local function enemies_around(c, pos)
  local radius = RANGE_CAP + RANGE_MARGIN + M.RAY_MAX + 1
  local ok, list = pcall(function()
    return c.surface.find_entities_filtered({ position = pos, radius = radius, force = "enemy", type = ENEMY_TYPES })
  end)
  if not ok or type(list) ~= "table" then return nil, "the enemies around couldn't be read" end
  local ok2, seen = pcall(vision.filter_visible, list, c.surface, c.force)
  if not ok2 or type(seen) ~= "table" then return nil, "the enemies around couldn't be checked for visibility" end
  local ok3, statics = pcall(function()
    return c.surface.find_entities_filtered({ position = pos, radius = radius, force = "enemy", type = STATIC_TYPES })
  end)
  if not ok3 or type(statics) ~= "table" then return nil, "the enemy turrets around couldn't be read" end
  local ok4, known = pcall(vision.filter_known, statics, c.surface, c.force)
  if not ok4 or type(known) ~= "table" then return nil, "the enemy turrets around couldn't be checked for charting" end
  local out, have = {}, {}
  for _, l in ipairs({ seen, known }) do
    for _, e in ipairs(l) do
      if not have[e] then
        have[e] = true
        local okp, p = pcall(function() return e.position end)
        if not okp or type(p) ~= "table" then return nil, "an enemy's position couldn't be read" end
        out[#out + 1] = { x = p.x, y = p.y, range = attack_range(e) }
      end
    end
  end
  return out
end

local function nearest(enemies, pos)
  local best, best_d
  for _, e in ipairs(enemies) do
    local d = dist(e, pos)
    if not best_d or d < best_d then best, best_d = e, d end
  end
  return best, best_d
end

-- Where a fire's centre is, or nil when it can't be read.
local function fire_pos(f)
  local ok, p = pcall(function() return f.position end)
  if ok and type(p) == "table" then return p end
  return nil
end

local CLEAR_MARGIN = hazards.CLEAR_RADIUS - hazards.IN_RADIUS

-- What a pick or re-check needs, read once: the fires and hits around,
-- split into the ones the character stands in (left only moving away) and
-- the others, and the visible enemies. Returns the view, or nil and why it
-- couldn't be read.
local function look(c, s)
  local here = c.position
  local fires, fwhy = hazards.fires(c, here, M.RAY_MAX + hazards.CLEAR_RADIUS + 2)
  if not fires then return nil, fwhy end
  local enemies, ewhy = enemies_around(c, here)
  if not enemies then return nil, ewhy end
  -- the fires and hits the character is in are left only moving away from
  -- them; each one's distance at first sight in this step is kept as the
  -- fixed reference, so new picks can't add up the tolerance: for those there
  -- when the step began the origin's (or here, if nearer), for one that
  -- landed later the distance from where the character stood then
  s.ref = s.ref or {}
  if not s.at_start then
    -- the fires and hits there when the step began (its first look)
    s.at_start = {}
    for _, f in ipairs(fires) do
      local fp = fire_pos(f)
      if fp then s.at_start[fp.x .. "," .. fp.y] = true end
    end
    for _, h in ipairs(hazards.recent_hits(c)) do s.at_start[h.x .. "," .. h.y] = true end
  end
  local function own_entry(centre)
    local k = centre.x .. "," .. centre.y
    if not s.ref[k] then
      s.ref[k] = s.at_start[k] and math.min(dist(here, centre), dist(s.origin, centre)) or dist(here, centre)
    end
    return { x = centre.x, y = centre.y, ref = s.ref[k] }
  end
  local own, other = {}, {}
  for _, f in ipairs(fires) do
    if hazards.covers(f, here, CLEAR_MARGIN) or hazards.covers(f, s.origin, CLEAR_MARGIN) then
      local fp = fire_pos(f)
      local o = fp and own_entry(fp) or { unknown = true } -- no position: no telling which way is away
      o.entity = f
      own[#own + 1] = o
    else
      other[#other + 1] = f
    end
  end
  local own_hits, other_hits = {}, {}
  for _, h in ipairs(hazards.recent_hits(c)) do
    if dist(h, here) <= hazards.CLEAR_RADIUS or dist(h, s.origin) <= hazards.CLEAR_RADIUS then
      own_hits[#own_hits + 1] = own_entry(h)
    else
      other_hits[#other_hits + 1] = h
    end
  end
  return { here = { x = here.x, y = here.y }, own_fires = own, other_fires = other, own_hits = own_hits,
    other_hits = other_hits, enemies = enemies }
end

-- Is p out of fire (a ray's target): no fire and no hit within CLEAR_RADIUS.
local function out_of_fire(v, p)
  if hazards.fire_at(v.other_fires, p, CLEAR_MARGIN) then return false end
  for _, f in ipairs(v.own_fires) do
    if hazards.fire_at({ f.entity }, p, CLEAR_MARGIN) then return false end
  end
  for _, list in ipairs({ v.own_hits, v.other_hits }) do
    for _, h in ipairs(list) do
      if dist(h, p) <= hazards.CLEAR_RADIUS then return false end
    end
  end
  return true
end

-- Does a character at p overlap the box?
local function in_box(box, p)
  return p.x + CHAR_HALF > box.left_top.x and p.x - CHAR_HALF < box.right_bottom.x
    and p.y + CHAR_HALF > box.left_top.y and p.y - CHAR_HALF < box.right_bottom.y
end

-- Does the entity collide with a character (walk.lua's test: a shared
-- collision layer; an unreadable mask counts as colliding)?
local function collides(e)
  local layers
  pcall(function() layers = e.prototype.collision_mask.layers end)
  if type(layers) ~= "table" then return true end
  local mine
  pcall(function() mine = prototypes.entity["character"].collision_mask.layers end)
  if type(mine) ~= "table" then return true end
  for layer in pairs(layers) do
    if mine[layer] then return true end
  end
  return false
end

-- The buildings the character is stuck in at p (the step's start): ones
-- that collide with it and overlap its box, as {entity, box}.
local function stuck_in(c, p)
  local out = {}
  local ok, list = pcall(function()
    return c.surface.find_entities_filtered({ area = { { p.x - CHAR_HALF, p.y - CHAR_HALF },
      { p.x + CHAR_HALF, p.y + CHAR_HALF } } })
  end)
  if not ok or type(list) ~= "table" then return out end
  for _, e in ipairs(list) do
    local okt, t = pcall(function() return e.type end)
    local okb, b = pcall(function() return e.bounding_box end)
    if okt and okb and e ~= c and t ~= "character" and t ~= "fire" and type(b) == "table" and b.left_top
      and in_box(b, p) and collides(e) then
      out[#out + 1] = { entity = e, box = b }
    end
  end
  return out
end

local FOOT_HALF = CHAR_HALF - 0.05

-- Our own entities under the character at p (the step's start) that it
-- doesn't collide with (rails, say): leaving them is no footprint, but only
-- these very entities; an unreadable scan ignores none but `stuck`.
local function under(c, p, stuck)
  local out = {}
  local ok, list = pcall(function()
    return c.surface.find_entities_filtered({ area = { { p.x - FOOT_HALF, p.y - FOOT_HALF },
      { p.x + FOOT_HALF, p.y + FOOT_HALF } }, force = c.force })
  end)
  if not ok or type(list) ~= "table" then return stuck end
  for _, st in ipairs(stuck) do out[#out + 1] = st end
  for _, e in ipairs(list) do
    local okt, t = pcall(function() return e.type end)
    local okb, b = pcall(function() return e.bounding_box end)
    if okt and okb and e ~= c and not NOT_FOOTPRINT[t] and type(b) == "table" and b.left_top then
      out[#out + 1] = { entity = e, box = b }
    end
  end
  return out
end

-- Is one of our own entities (not a character, robot or fire) under a
-- character at p? Only a real overlap counts (a building the character is
-- flush against is beside it, not under it). An unreadable scan counts as
-- occupied (fail safe).
local function own_footprint(c, p, ignore)
  local ok, list = pcall(function()
    return c.surface.find_entities_filtered({ area = { { p.x - FOOT_HALF, p.y - FOOT_HALF },
      { p.x + FOOT_HALF, p.y + FOOT_HALF } }, force = c.force })
  end)
  if not ok or type(list) ~= "table" then return true end
  for _, e in ipairs(list) do
    local okt, t = pcall(function() return e.type end)
    if not okt then return true end
    local skip = false
    for _, st in ipairs(ignore or {}) do
      if st.entity == e then skip = true break end
    end
    if e ~= c and not NOT_FOOTPRINT[t] and not skip then return true end
  end
  return false
end

local function standable(c, p)
  local ok, fits = pcall(function()
    return c.surface.can_place_entity({ name = "character", position = p, force = c.force })
  end)
  return ok and fits == true
end

-- Leaving a fire or hit the character is in: the way's distance to its
-- centre never drops below the fixed reference (see look) minus the tolerance.
local function moves_away(p, own)
  return dist(p, own) >= own.ref - ENEMY_SLACK
end

-- The straight segment from `from` along unit vector (dx, dy) for `len`
-- tiles: nil when it passes, else the kind of refusal (fire, enemy, blocked,
-- unknown).
local function refusal(c, s, v, from, dx, dy, len)
  local foe, foe_d = nearest(v.enemies, s.origin)
  local n = math.max(1, math.ceil(len / SAMPLE - 1e-9))
  for i = 1, n do
    local t = math.min(i * SAMPLE, len)
    local p = { x = from.x + dx * t, y = from.y + dy * t }
    -- enemies, strictly against the origin: never closer to the nearest one,
    -- nor to any whose range reaches the origin; never into a range that doesn't
    if foe and dist(p, foe) < foe_d - ENEMY_SLACK then return "enemy" end
    for _, e in ipairs(v.enemies) do
      local r, d_o = e.range + RANGE_MARGIN, dist(s.origin, e)
      if d_o > r then
        if dist(p, e) <= r then return "enemy" end
      elseif dist(p, e) < d_o - ENEMY_SLACK then
        return "enemy"
      end
    end
    -- fire: the ones the character is in only moving away, the others kept off
    for _, f in ipairs(v.own_fires) do
      if f.unknown or not moves_away(p, f) then return "fire" end
    end
    if hazards.fire_at(v.other_fires, p, CLEAR_MARGIN) then return "fire" end
    for _, h in ipairs(v.own_hits) do
      if not moves_away(p, h) then return "fire" end
    end
    for _, h in ipairs(v.other_hits) do
      if dist(h, p) <= hazards.CLEAR_RADIUS then return "fire" end
    end
    -- fit: known ground with room for a character and none of our buildings;
    -- the character's own body, and a building it started inside, are exempt
    local okk, known = pcall(vision.is_known, c.surface, c.force, p)
    if not (okk and known) then return "unknown" end
    local by_body = math.abs(p.x - from.x) < 2 * CHAR_HALF + 0.05 and math.abs(p.y - from.y) < 2 * CHAR_HALF + 0.05
    -- inside a building the character is stuck in: only the fit check is
    -- skipped there, and only that building is no footprint
    local inside = false
    for _, st in ipairs(s.stuck) do
      if in_box(st.box, p) then inside = true break end
    end
    if not by_body and not inside and not standable(c, p) then return "blocked" end
    if not by_body and own_footprint(c, p, s.under or s.stuck) then return "blocked" end
  end
  return nil
end

-- The best direction from where the character stands: {dir, dx, dy,
-- target}, or nil and the refusals per kind.
local function pick(c, s, v)
  local here = v.here
  local why = counters()
  local best, best_len, best_foe
  local steps = math.floor((M.RAY_MAX - M.RAY_MIN) / M.RAY_STEP + 1e-9)
  for _, d in ipairs(DIRECTIONS) do
    local target, len
    for k = 0, steps do
      local l = M.RAY_MIN + k * M.RAY_STEP
      local p = { x = here.x + d[2] * l, y = here.y + d[3] * l }
      if out_of_fire(v, p) then target, len = p, l break end
    end
    local refused = target and refusal(c, s, v, here, d[2], d[3], len) or (not target and "fire")
    if refused then
      why[refused] = why[refused] + 1
    else
      local _, foe_d = nearest(v.enemies, target)
      foe_d = foe_d or math.huge
      if not best or len < best_len - 1e-9 or (math.abs(len - best_len) < 1e-9 and foe_d > best_foe) then
        best, best_len, best_foe = { dir = d[1], dx = d[2], dy = d[3], target = target }, len, foe_d
      end
    end
  end
  if best then return best end
  return nil, why
end

-- Read failures hold the step (the character stands), then fail the job
-- with the reason (A.2, A.3). Two counters: the body and the ground under
-- it, and the way out (fire and enemies around).
local function hold_unread(task, c, counter, text)
  if c then stand(c) end
  task[counter] = (task[counter] or 0) + 1
  if task[counter] >= MAX_UNREAD_TICKS then
    task[counter] = nil
    task._hazard = nil
    return failed(text)
  end
  return "hold"
end

local function unread_route(task, c, why)
  return hold_unread(task, c, "_hazard_unread_route", "couldn't check the way out of the fire: " .. why)
end

local function unread_scan(task, c, text)
  return hold_unread(task, c, "_hazard_unread_scan", text)
end

-- The places of the fires within `radius` of pos, or nil when they can't be
-- read (then every fire counts as known, A.2).
local function fire_places(c, pos, radius, only_covering)
  local fires = hazards.fires(c, pos, radius)
  if not fires then return nil end
  local list = {}
  for _, f in ipairs(fires) do
    local p = fire_pos(f)
    if not p then return nil end
    if not only_covering or hazards.covers(f, pos) then list[#list + 1] = { x = p.x, y = p.y } end
  end
  return list
end

local function near_any(list, p, r)
  for _, q in ipairs(list) do
    if (q.x - p.x) ^ 2 + (q.y - p.y) ^ 2 <= r * r then return true end
  end
  return false
end

local function done(task, c, s)
  task._hazard = nil
  stand(c)
  local pos = { x = c.position.x, y = c.position.y }
  -- what the next detection is judged against (see is_reentry)
  task._hazard_last = { x = pos.x, y = pos.y, moved = 0, known = fire_places(c, pos, KNOWN_RADIUS) }
  local stop = s.cap and string.format("kept walking back into %s; out at (%.1f, %.1f); stopped after %d re-entries in %d s",
    s.label, pos.x, pos.y, s.cap.count, s.cap.seconds)
  pcall(events.push, "stepped_out", string.format("%s moved out of %s to (%.1f, %.1f); job #%s (%s) %s",
    companion.context(), s.label, pos.x, pos.y, tostring(task.id), tostring(task.type),
    stop and "stops: it kept walking back into fire" or "goes on"),
    { companion = companion.context(), job_id = task.id, ticks = game.tick - s.started })
  if stop then return failed(stop) end
  return nil
end

local function fail_step(task, c, s, text)
  task._hazard = nil
  stand(c)
  return failed(string.format("standing in %s at (%.1f, %.1f); %s", s.label, c.position.x, c.position.y, text))
end

-- Choose a direction from where the character stands (the first time, or
-- after the way closed). `fire` is what it stands in now (nil when out).
-- Returns false when the step walks on, else true and what the guard returns.
local function repick(task, c, s, v, fire)
  stand(c)
  if s.picks > M.MAX_REPICKS then
    if not fire then return true, done(task, c, s) end
    return true, fail_step(task, c, s, string.format("couldn't walk out: the way kept closing (%d new picks)",
      M.MAX_REPICKS))
  end
  s.picks = s.picks + 1
  local p, why = pick(c, s, v)
  if not p then
    if not fire then return true, done(task, c, s) end -- already out: the step ends where it stands
    return true, fail_step(task, c, s, string.format("no safe straight way out within %s tiles (fire %d, enemy %d, "
      .. "blocked %d, unknown %d)", tostring(M.RAY_MAX), why.fire, why.enemy, why.blocked, why.unknown))
  end
  s.dir, s.dx, s.dy, s.target = p.dir, p.dx, p.dy, p.target
  s.last, s.still = { x = c.position.x, y = c.position.y }, 0
  return false
end

local function speed(c)
  local ok, v = pcall(function() return c.character_running_speed end)
  if ok and type(v) == "number" and v > 0 then return v end
  return 0.15
end

-- What is left of the way: along the chosen direction, up to the target.
local function left_of(c, s)
  local here = c.position
  return (s.target.x - here.x) * s.dx + (s.target.y - here.y) * s.dy
end

-- One tick of a step under way. `fire` is what the character stands in now.
local function step(task, c, s, fire)
  if game.tick > s.deadline then
    if not fire then return done(task, c, s) end
    return fail_step(task, c, s, string.format("couldn't walk out within %d s", M.STEP_TICKS / 60))
  end
  local v, vwhy = look(c, s)
  if not v then return unread_route(task, c, vwhy) end
  task._hazard_unread_route = nil

  if not s.dir then
    local stop, value = repick(task, c, s, v, fire)
    if stop then return value end
  else
    -- the body doesn't move (pushed against something): pick again
    if dist(c.position, s.last) < 0.01 then s.still = s.still + 1 else s.still = 0 end
    s.last = { x = c.position.x, y = c.position.y }
    if left_of(c, s) <= speed(c) then
      -- there (one more tick would overshoot the checked way)
      stand(c)
      local again, awhy = hazards.standing_in(c)
      if awhy then return "hold" end -- unknown: the next tick's ground check counts it (bounded)
      if not again then return done(task, c, s) end
      local stop, value = repick(task, c, s, v, again)
      if stop then return value end
    elseif s.still >= STUCK_TICKS or refusal(c, s, v, v.here, s.dx, s.dy, left_of(c, s)) then
      local stop, value = repick(task, c, s, v, fire)
      if stop then return value end
    end
  end
  c.walking_state = { walking = true, direction = defines.direction[s.dir] }
  return "hold"
end

-- fight below its flee_below health retreats by itself: that walk away
-- wins over stepping out (an unreadable health doesn't count as low)
local function fight_retreating(task, c)
  if task.type ~= "fight" or type(task.flee_below) ~= "number" then return false end
  local ok, low = pcall(function() return (c.health or 0) / math.max(c.max_health or 250, 1) < task.flee_below end)
  return ok and low == true
end

-- The job ended (done, failed, cancelled, also from outside the guard): the
-- character stops and the step is dropped.
function M.stop(task)
  if task._hazard then
    local c = companion.get()
    if c then stand(c) end
  end
  task._hazard = nil
  task._hazard_unread_scan, task._hazard_unread_route = nil, nil
end

-- Is the fire just found under the character a re-entry? Only when the
-- runner moved it more than REENTRY_MOVE (summed tick by tick) since the
-- last step-out ended, and the fire is one it already stepped out of in this job or one
-- that was there when that step-out ended (a felt hit: within HIT_NEAR of
-- such a fire's reach). A place that can't be read counts as known.
local function is_felt(fire) return type(fire) == "table" and rawget(fire, "felt") == true end

local function is_reentry(task, fire, origin)
  local last = task._hazard_last
  if not last then return false end
  -- only the runner moving it counts: standing still, nothing is a re-entry
  if (last.moved or 0) <= REENTRY_MOVE then return false end
  local p = fire_pos(fire)
  if not p or not last.known then return true end
  local r = is_felt(fire) and (hazards.IN_RADIUS + hazards.HIT_NEAR) or SAME_FIRE
  return near_any(task._hazard_left or {}, p, r) or near_any(last.known, p, r)
end

-- Counts a re-entry; returns {count, seconds} once MAX_REENTRIES are reached
-- within the window, else nil.
local function count_reentry(task, c, fire, origin)
  if not is_reentry(task, fire, origin) then return nil end
  local recent = {}
  for _, t in ipairs(task._hazard_reentries or {}) do
    if game.tick - t < M.REENTRY_WINDOW_TICKS then recent[#recent + 1] = t end
  end
  recent[#recent + 1] = game.tick
  task._hazard_reentries = recent
  if #recent < M.MAX_REENTRIES then return nil end
  return { count = #recent, seconds = math.ceil((game.tick - recent[1]) / 60) }
end

-- The fires this step leaves (those reaching the origin, and the one found).
local function remember_left(task, c, fire, origin)
  local left = task._hazard_left or {}
  local p = fire_pos(fire)
  if p and not is_felt(fire) then left[#left + 1] = { x = p.x, y = p.y } end
  for _, q in ipairs(fire_places(c, origin, hazards.IN_RADIUS + 1, true) or {}) do left[#left + 1] = q end
  -- bounded: only the latest ones matter
  while #left > 64 do table.remove(left, 1) end
  task._hazard_left = left
end

-- Returns nil (run the job's tick), "hold" (the character is stepping out;
-- skip the runner this tick) or {status = "failed", detail = ...}.
function M.guard(task, c)
  if M.EXEMPT[task.type] then return nil end
  -- follow_player walks by itself while it catches up; standing by the player it is guarded
  if task.type == "follow_player" and type(task._follow) == "table" and task._follow.walk then return nil end
  -- no body at all (dead): nothing stands in fire; a job that needs a body
  -- says so itself, one that doesn't (say) goes on
  if c == nil then return nil end
  -- a body that can't be read: the job doesn't act blind (A.2)
  local okv, valid = pcall(function() return c.valid end)
  if not (okv and valid) then
    return unread_scan(task, nil, "couldn't read my character (it is invalid)")
  end
  local okd, driving = pcall(function() return c.vehicle ~= nil end)
  if not okd then return unread_scan(task, c, "couldn't read whether I'm in a vehicle") end
  if driving or fight_retreating(task, c) then
    -- a driver doesn't take ground acid the same way; a fight at low health
    -- runs its own retreat
    M.stop(task)
    return nil
  end
  local s = task._hazard
  -- a new body (death and respawn) starts over
  if s and s.body ~= body_id(c) then s = nil end
  -- the way the runner moved it since the last step-out ended, summed tick
  -- by tick (a short walk back counts, standing still doesn't)
  local last = task._hazard_last
  if last and not s then
    local p = c.position
    last.moved = (last.moved or 0) + dist(p, last)
    last.x, last.y = p.x, p.y
  end

  local fire, why = hazards.standing_in(c)
  if why then return unread_scan(task, c, "couldn't check the ground under me for acid or fire: " .. why) end
  task._hazard_unread_scan = nil

  if not s then
    task._hazard = nil
    if not fire then return nil end
    local origin = { x = c.position.x, y = c.position.y }
    s = { label = hazards.label(fire.name), origin = origin, started = game.tick,
      deadline = game.tick + M.STEP_TICKS, body = body_id(c), picks = 0, stuck = stuck_in(c, origin) }
    -- the runner taking it back into fire again and again: this step-out
    -- still happens, then the job ends with the reason (A.3)
    s.under = under(c, origin, s.stuck)
    s.cap = count_reentry(task, c, fire, origin)
    remember_left(task, c, fire, origin)
    task._hazard = s
  end
  return step(task, c, s, fire)
end

return M
