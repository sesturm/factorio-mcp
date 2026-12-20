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
-- and whose way passes is the candidate (a way refused only because its
-- target touches a rail goes on along the ray). A way passes when the whole
-- straight segment from the character to it, sampled every SAMPLE tiles,
-- passes:
--   * fit: known ground a character can stand on (the body's own spot
--     exempt), none of our own buildings that collide with a character on
--     it, and no belt (belts block because they carry a character; other
--     non-colliding entities are walkable, rails see below), checked right next to
--     the body as well; inside a building the character is stuck in at the
--     start only the room check is skipped, and only that building is no
--     footprint (the target lies outside it, so the segment leaves it); the
--     own belt on the character's current tile (checked every time) is
--     exempt, any other belt blocks, including one on a tile it has left
--     (belt types: scripts/belt_types.lua);
--   * rails: never crossed or entered (trains kill, whether one comes can't
--     be told cheaply), checked over the whole way between samples, not only
--     at them; a rail the character stands on now may only be left
--     (each sample touching it farther from its position than the last),
--     and the target touches no rail at all (with room for stopping a tick
--     short), so every step ends off the track; out of fire but on a rail,
--     a new way is picked, and with none the job fails; rails under it that
--     can't be read hold the step, then fail it with that (no rail claimed);
--   * enemies (the visible ones, and enemy turrets and worms on charted
--     ground even in fog), strictly against the step's ORIGIN (where it
--     began; never against where the character stands now, so a zig-zag
--     can't creep), over the whole way (the nearest point of each piece
--     between samples): no point closer than the origin minus ENEMY_SLACK =
--     0.25 (an accepted tolerance) to the nearest enemy or to any whose
--     range reaches the origin, and none in the range of one whose range
--     doesn't (prototype range, capped at RANGE_CAP, plus RANGE_MARGIN; an
--     unreadable range counts as RANGE_CAP, spawners 0); enemies count where
--     they are now, measured from the fixed origin; where the character
--     already is below a floor or in a range (it drifted, or the enemy ran
--     up), a way only moving away from that enemy is allowed (never closer
--     than now), so our own walking never takes it closer than the origin
--     floor;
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
-- refusals per kind. A job is also bounded in how often it steps out: a
-- detection that would be its (MAX_STEPS + 1)-th step-out within the sliding
-- STEPS_WINDOW_TICKS still steps out by the rules above, and once the
-- character is out the job fails. One rule, no guessing whether the runner
-- or a spitter put it there: a passive wait under one spitter steps out
-- about 20 times a minute; the cap of 40 is about twice that and only ends
-- a job that keeps going back in, or that's under fire heavier than one
-- companion should stand in. The cap itself never ends a job in fire (its
-- last step can, like any step that finds no way). A body, ground, rails,
-- enemies or fire that can't be read hold the step for MAX_UNREAD_TICKS,
-- then the job fails with that reason;
-- with no body at all (dead) the guard stands back. The runner resumes
-- where it left off once the character is out; however the job ends,
-- M.stop stops the character and drops the step.
--
-- The step-out itself (M.tick) runs on a state its owner hands in and
-- reports what happened; M.guard is the job as that owner: it decides which
-- jobs are left alone, fails the job and words the event (see "the engine").
-- M.idle is the other owner, a companion without a job (see "idle", #106).
local hazards = require("scripts.hazards")
local vision = require("scripts.vision")
local events = require("scripts.events")
local companion = require("scripts.companion")
local belt_types = require("scripts.belt_types")

local M = {}

M.STEP_TICKS = 5 * 60
-- the reason when the ground under the character can't be checked
M.GROUND_UNREADABLE = "couldn't check the ground under me for acid or fire: "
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
-- a job steps out at most this many times in this sliding window (then once more, and it fails)
M.MAX_STEPS, M.STEPS_WINDOW_TICKS = 40, 60 * 60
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

-- Belts block a way although a character could walk on them, because they
-- carry it; other own entities that don't collide with a character are
-- walkable (rails apart: see RAIL_TYPES).
local BELT_TYPES = belt_types.SET

-- The own belt on the character's current tile, plus `stuck`: leaving them
-- is no footprint; any other belt blocks, also one on a tile it has left.
-- "On the tile": found in the tile inset by TILE_INSET (a belt's box is
-- only +-0.4, so the gap between two belts still belongs to one tile), and
-- its box holding the tile's centre or its position on the tile (belts are
-- axis-aligned). An unreadable scan exempts nothing more.
local TILE_INSET = 0.01
local function under_centre(c, stuck)
  local out = {}
  for _, st in ipairs(stuck) do out[#out + 1] = st end
  local ok, list = pcall(function()
    local x0, y0 = math.floor(c.position.x), math.floor(c.position.y)
    return c.surface.find_entities_filtered({ area = { { x0 + TILE_INSET, y0 + TILE_INSET },
      { x0 + 1 - TILE_INSET, y0 + 1 - TILE_INSET } }, force = c.force })
  end)
  if not ok or type(list) ~= "table" then return out end
  local tx, ty = math.floor(c.position.x), math.floor(c.position.y)
  local mid = { x = tx + 0.5, y = ty + 0.5 }
  local function on_tile(e)
    local okb, b = pcall(function() return e.bounding_box end)
    if okb and type(b) == "table" and b.left_top and b.right_bottom
      and mid.x >= b.left_top.x and mid.x <= b.right_bottom.x
      and mid.y >= b.left_top.y and mid.y <= b.right_bottom.y then return true end
    local okp, p = pcall(function() return e.position end)
    return okp and type(p) == "table" and math.floor(p.x) == tx and math.floor(p.y) == ty
  end
  for _, e in ipairs(list) do
    local okt, t = pcall(function() return e.type end)
    if okt and e ~= c and BELT_TYPES[t] and on_tile(e) then
      out[#out + 1] = { entity = e }
    end
  end
  return out
end

-- Is one of our own entities that blocks (one colliding with a character,
-- or a belt; not a character, robot or fire) under a character at p? Only a real overlap counts (a building the character is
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
    if e ~= c and not NOT_FOOTPRINT[t] and not skip and (BELT_TYPES[t] or collides(e)) then return true end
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

-- The distance from e to the nearest point of the segment a-b.
local function seg_dist(a, b, e)
  local vx, vy = b.x - a.x, b.y - a.y
  local l2 = vx * vx + vy * vy
  local t = 0
  if l2 > 0 then t = math.max(0, math.min(1, ((e.x - a.x) * vx + (e.y - a.y) * vy) / l2)) end
  return dist({ x = a.x + vx * t, y = a.y + vy * t }, e)
end

-- Trains kill, and whether one comes can't be told cheaply: a step-out
-- never crosses or enters a rail (any kind, any force). The rails the
-- character stands on now may only be left: a sample touching one passes
-- only while its distance to that rail's position grows along the way.
local RAIL_TYPES = { "straight-rail", "curved-rail-a", "curved-rail-b", "half-diagonal-rail", "legacy-straight-rail",
  "legacy-curved-rail", "elevated-straight-rail", "elevated-curved-rail-a", "elevated-curved-rail-b",
  "elevated-half-diagonal-rail", "rail-ramp" }

local function speed(c)
  local ok, v = pcall(function() return c.character_running_speed end)
  if ok and type(v) == "number" and v > 0 then return v end
  return 0.15
end

-- The rails touching a character's footprint at p (within `half` of it,
-- FOOT_HALF by default), or (with q) anywhere on its way from p to q: the
-- box around both footprints (more than the swept footprint on a diagonal,
-- never less). A list, or nil when they can't be read.
local function rails_at(c, p, half, q)
  half = half or FOOT_HALF
  q = q or p
  local ok, list = pcall(function()
    return c.surface.find_entities_filtered({ area = {
      { math.min(p.x, q.x) - half, math.min(p.y, q.y) - half },
      { math.max(p.x, q.x) + half, math.max(p.y, q.y) + half } }, type = RAIL_TYPES })
  end)
  if not ok or type(list) ~= "table" then return nil end
  return list
end

-- The straight segment from `from` along unit vector (dx, dy) for `len`
-- tiles: nil when it passes, else the kind of refusal (fire, enemy, blocked,
-- unknown).
local function refusal(c, s, v, from, dx, dy, len)
  -- enemies where they are now, measured from the fixed origin: one that
  -- runs up lowers its own floor, the character drifting changes nothing.
  -- An owner's anchor (s.enemy_origin, idle) adds the same rules measured
  -- from it: a way has to pass both, never only the looser one.
  -- Each enemy's rule for this way, set from where the character stands:
  -- not below its floor (from the origin), or, already below it (it drifted,
  -- or the enemy ran up), only moving away (never closer than now). So our
  -- own walking never brings it closer to an enemy than the origin floor.
  local function rule(e, floor, strict)
    local d_here = dist(from, e)
    if (strict and d_here <= floor) or (not strict and d_here < floor) then
      return { min = d_here - 1e-6 }
    end
    return { min = floor, strict = strict }
  end
  local checks = {} -- {enemy, rule}: the nearest one's floor first, then each one's own rule
  local origins = { s.origin }
  if s.enemy_origin and (s.enemy_origin.x ~= s.origin.x or s.enemy_origin.y ~= s.origin.y) then
    origins[2] = s.enemy_origin
  end
  for _, o in ipairs(origins) do
    local foe, foe_d = nearest(v.enemies, o)
    if foe then checks[#checks + 1] = { foe, rule(foe, foe_d - ENEMY_SLACK) } end
    for _, e in ipairs(v.enemies) do
      local r, d_o = e.range + RANGE_MARGIN, dist(o, e)
      -- out of its range at the origin: never into it; else its floor
      if d_o > r then checks[#checks + 1] = { e, rule(e, r, true) }
      else checks[#checks + 1] = { e, rule(e, d_o - ENEMY_SLACK) } end
    end
  end
  local function breaks(d, ru) return (ru.strict and d <= ru.min) or (not ru.strict and d < ru.min) end
  -- our own entities on the tile of the character's centre right now, and a
  -- building it was stuck in at the origin, are no footprint
  local exempt = under_centre(c, s.stuck)
  -- the rails it stands on now (compared with ==: every find hands out new
  -- objects); unreadable: none, so any rail touched is refused
  local own_rails = rails_at(c, c.position) or {}
  local n = math.max(1, math.ceil(len / SAMPLE - 1e-9))
  local prev = from
  local prev_rail = from
  for i = 1, n do
    local t = math.min(i * SAMPLE, len)
    local p = { x = from.x + dx * t, y = from.y + dy * t }
    -- enemies, over the whole way (the nearest point of each piece between
    -- samples): never closer to the nearest one, nor to any whose range
    -- reaches the origin; never into a range that doesn't
    for _, ch in ipairs(checks) do
      if breaks(seg_dist(prev, p, ch[1]), ch[2]) then return "enemy" end
    end
    prev = p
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
    -- the character's own body (room check only) and a building it started inside are exempt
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
    -- our entities: always checked, the body is no exemption here
    if own_footprint(c, p, exempt) then return "blocked" end
    -- rails: never entered (checked over the whole piece since the last
    -- sample, not only at the samples); the ones it stands on only left,
    -- and the way ends off every rail, with room for stopping up to a tick
    -- short of the target (the only refusal a longer way along the ray may
    -- not share)
    local rails = rails_at(c, prev_rail, nil, p)
    if not rails then return "unknown" end
    if i == n then
      local around = rails_at(c, p, FOOT_HALF + speed(c))
      if not around then return "unknown" end
      if #around > 0 then return "blocked", true end
    end
    for _, r in ipairs(rails) do
      local own = false
      for _, o in ipairs(own_rails) do
        if o == r then own = true break end
      end
      if not own then return "blocked" end
      local okp, rp = pcall(function() return r.position end)
      if not (okp and type(rp) == "table") or dist(p, rp) <= dist(prev_rail, rp) + 1e-9 then return "blocked" end
    end
    prev_rail = p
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
    -- the first point along the ray that is out of fire and whose way
    -- passes; a way refused only at its end (the target on a rail) goes on
    -- along the ray, any other refusal holds for every longer way too
    local target, len, refused = nil, nil, "fire"
    for k = 0, steps do
      local l = M.RAY_MIN + k * M.RAY_STEP
      local p = { x = here.x + d[2] * l, y = here.y + d[3] * l }
      if out_of_fire(v, p) then
        local r, at_end = refusal(c, s, v, here, d[2], d[3], l)
        if not r then target, len, refused = p, l, nil break end
        refused = r
        if not at_end then break end
      end
    end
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

-- ---------------------------------------------------------------- the engine
-- The engine works on a state its owner hands in, not on a job (#105): a job
-- today (M.guard below), any other owner the same way. One table, so it can be
-- handed on whole:
--   st.step    the step-out under way, or nil: {label, origin, started,
--              deadline, body, picks, stuck, cap, dir, dx, dy, target, last,
--              still, ref, at_start}
--   st.steps   the ticks of the recent step-outs (the MAX_STEPS window)
--   st.unread  read failures in a row per kind (scan, route, rail)
--   st.count_out  set by the owner: count only step-outs that end out
--              (see count_step); unset, every step-out counts when it starts
--   st.keep_anchor  set by the owner: the first step of a fire episode keeps
--              its origin as st.anchor, and every later step checks enemies
--              against that anchor as well as against its own origin
--              (s.enemy_origin), so repeated steps can't creep toward an
--              enemy; the owner ends the episode by clearing st.anchor. Unset
--              (a job): every step checks enemies against its own origin only
-- M.new_state() makes an empty one. M.tick(st, c) returns nil (nothing to
-- do), "hold" (stepping out: the owner doesn't act this tick) or an outcome:
--   {outcome = "out", label, x, y, ticks, cap}: out of the fire, standing at
--     (x, y); cap = {count, seconds} when this step-out was one more than
--     MAX_STEPS within the window (it still happened);
--   {outcome = "failed", cause, kind, detail, why}: the character stands;
--     cause "unread": something couldn't be read for MAX_UNREAD_TICKS, kind
--       "body" (the character), "vehicle" (whether it drives), "scan" (the
--       ground under it), "route" (fire and enemies around) or "rail" (the
--       rails under it);
--     cause "step": the step ended without getting out, kind "no_way" (no
--       direction passes; why = {fire, enemy, blocked, unknown}, the
--       directions refused per kind), "picks" (the way kept closing,
--       MAX_REPICKS), "timeout" (not out within STEP_TICKS) or "on_rail"
--       (out of the fire but stopped on a rail).
--     Every kind is one of a kind; cause groups them (read or step).
-- The engine pushes no event and fails nothing: what an outcome means, and
-- how it is worded, is the owner's.

function M.new_state() return { steps = {}, unread = {} } end

local function failure(cause, kind, detail, why)
  return { outcome = "failed", cause = cause, kind = kind, detail = detail, why = why }
end

-- Read failures hold the step (the character stands), then fail it with the
-- reason (A.2, A.3). Separate counters: the body and the ground under it
-- (scan), the way out (route: fire and enemies around), the rails (rail).
-- `kind` names what couldn't be read for the outcome (body and vehicle share
-- the scan counter).
local function hold_unread(st, c, counter, kind, text)
  if c then stand(c) end
  st.unread[counter] = (st.unread[counter] or 0) + 1
  if st.unread[counter] >= MAX_UNREAD_TICKS then
    st.unread[counter] = nil
    st.step = nil
    return failure("unread", kind, text)
  end
  return "hold"
end

local function unread_route(st, c, why)
  return hold_unread(st, c, "route", "route", "couldn't check the way out of the fire: " .. why)
end

local function unread_scan(st, c, kind, text)
  return hold_unread(st, c, "scan", kind, text)
end

-- Counts this step-out; returns {count, seconds} of the earlier ones when it
-- is one more than MAX_STEPS within the window, else nil. A job counts every
-- step-out when it starts; an owner that sets st.count_out counts only the
-- ones that end out of the fire (done), so failed tries never fill the window.
local function count_step(st)
  local recent = {}
  for _, t in ipairs(st.steps) do
    if game.tick - t < M.STEPS_WINDOW_TICKS then recent[#recent + 1] = t end
  end
  local cap
  if #recent >= M.MAX_STEPS then
    cap = { count = #recent, seconds = math.ceil((game.tick - recent[1]) / 60) }
  end
  recent[#recent + 1] = game.tick
  st.steps = recent
  return cap
end

local function done(st, c, s)
  st.step = nil
  stand(c)
  if st.count_out then s.cap = count_step(st) end
  return { outcome = "out", label = s.label, x = c.position.x, y = c.position.y, ticks = game.tick - s.started,
    cap = s.cap }
end

-- Is the character on a rail? nil: that can't be read.
local function on_rail(c)
  local r = rails_at(c, c.position)
  if r == nil then return nil end
  return #r > 0
end

-- The rails under the character couldn't be read: it stands, then the step
-- fails with that (no rail contact is claimed).
local function unread_rail(st, c)
  return hold_unread(st, c, "rail", "rail", string.format(
    "couldn't check the rails under me at (%.1f, %.1f)", c.position.x, c.position.y))
end

-- Out of the fire: done, unless it still stands on a rail; then the step
-- fails with that (it never ends a step on the track).
local function finish_out(st, c, s)
  local rail = on_rail(c)
  if rail == nil then return unread_rail(st, c) end
  st.unread.rail = nil
  if not rail then return done(st, c, s) end
  st.step = nil
  stand(c)
  return failure("step", "on_rail", string.format(
    "out of %s, but stopped on a rail at (%.1f, %.1f): no safe straight way off it", s.label, c.position.x,
    c.position.y))
end

local function fail_step(st, c, s, kind, text, why)
  st.step = nil
  stand(c)
  return failure("step", kind, string.format("standing in %s at (%.1f, %.1f); %s", s.label, c.position.x,
    c.position.y, text), why)
end

-- Choose a direction from where the character stands (the first time, or
-- after the way closed). `fire` is what it stands in now (nil when out).
-- Returns false when the step walks on, else true and what the engine returns.
local function repick(st, c, s, v, fire)
  stand(c)
  if s.picks > M.MAX_REPICKS then
    if not fire then return true, finish_out(st, c, s) end
    return true, fail_step(st, c, s, "picks", string.format("couldn't walk out: the way kept closing (%d new picks)",
      M.MAX_REPICKS))
  end
  s.picks = s.picks + 1
  local p, why = pick(c, s, v)
  if not p then
    if not fire then return true, finish_out(st, c, s) end -- already out: the step ends where it stands
    return true, fail_step(st, c, s, "no_way", string.format("no safe straight way out within %s tiles (fire %d, "
      .. "enemy %d, blocked %d, unknown %d)", tostring(M.RAY_MAX), why.fire, why.enemy, why.blocked, why.unknown), why)
  end
  s.dir, s.dx, s.dy, s.target = p.dir, p.dx, p.dy, p.target
  s.last, s.still = { x = c.position.x, y = c.position.y }, 0
  return false
end

-- What is left of the way: along the chosen direction, up to the target.
local function left_of(c, s)
  local here = c.position
  return (s.target.x - here.x) * s.dx + (s.target.y - here.y) * s.dy
end

-- One tick of a step under way. `fire` is what the character stands in now.
local function step(st, c, s, fire)
  if game.tick > s.deadline then
    if not fire then return finish_out(st, c, s) end
    return fail_step(st, c, s, "timeout", string.format("couldn't walk out within %d s", M.STEP_TICKS / 60))
  end
  local v, vwhy = look(c, s)
  if not v then return unread_route(st, c, vwhy) end
  st.unread.route = nil

  if not s.dir then
    local stop, value = repick(st, c, s, v, fire)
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
      if not again then
        local rail = on_rail(c)
        if rail == nil then return unread_rail(st, c) end
        st.unread.rail = nil
        if not rail then return done(st, c, s) end
      end
      -- still in fire, or out of it but on a rail: a new way from here
      local stop, value = repick(st, c, s, v, again)
      if stop then return value end
    elseif s.still >= STUCK_TICKS or refusal(c, s, v, v.here, s.dx, s.dy, left_of(c, s)) then
      local stop, value = repick(st, c, s, v, fire)
      if stop then return value end
    end
  end
  c.walking_state = { walking = true, direction = defines.direction[s.dir] }
  return "hold"
end


-- Drops the step under way (the character c, when given and a step was under
-- way, stops) and the read-failure counters; the step count in the window stays.
function M.release(st, c)
  if st.step and c then stand(c) end
  st.step = nil
  st.unread = {}
end

-- One tick of the engine for the character c (see the block above for what
-- it returns). stand_back(c), when given, is the owner's own reason to stay
-- out this tick (asked only after the body and the vehicle were read); like
-- a driver, it drops the step under way.
function M.tick(st, c, stand_back)
  st.steps, st.unread = st.steps or {}, st.unread or {}
  -- no body at all (dead): nothing stands in fire
  if c == nil then return nil end
  -- a body that can't be read: don't act blind (A.2)
  local okv, valid = pcall(function() return c.valid end)
  if not (okv and valid) then
    return unread_scan(st, nil, "body", "couldn't read my character (it is invalid)")
  end
  local okd, driving = pcall(function() return c.vehicle ~= nil end)
  if not okd then return unread_scan(st, c, "vehicle", "couldn't read whether I'm in a vehicle") end
  if driving or (stand_back and stand_back(c)) then
    -- a driver doesn't take ground acid the same way
    M.release(st, c)
    return nil
  end
  local s = st.step
  -- a new body (death and respawn) starts over
  if s and s.body ~= body_id(c) then s = nil end
  local fire, why = hazards.standing_in(c)
  if why then return unread_scan(st, c, "scan", M.GROUND_UNREADABLE .. why) end
  st.unread.scan = nil

  if not s then
    st.step = nil
    if not fire then return nil end
    local origin = { x = c.position.x, y = c.position.y }
    s = { label = hazards.label(fire.name), origin = origin, started = game.tick,
      deadline = game.tick + M.STEP_TICKS, body = body_id(c), picks = 0, stuck = stuck_in(c, origin) }
    if st.keep_anchor then
      st.anchor = st.anchor or origin
      s.enemy_origin = st.anchor
    end
    -- one step-out too many in the window: this one still happens; the
    -- outcome carries the cap, the owner decides (a job ends, A.3)
    if not st.count_out then s.cap = count_step(st) end
    st.step = s
  end
  return step(st, c, s, fire)
end

-- ---------------------------------------------------------------- in a job
-- The job's side: which jobs are left alone, what an outcome means for the
-- job (a failure fails it, the cap ends it once out) and the job's wording of
-- the stepped_out event. The state lives on the task as task._step_out.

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
  local st = task._step_out
  if not st then return end
  M.release(st, st.step and companion.get() or nil)
end

-- Returns nil (run the job's tick), "hold" (the character is stepping out;
-- skip the runner this tick) or {status = "failed", detail = ...}.
function M.guard(task, c)
  if M.EXEMPT[task.type] then return nil end
  -- follow_player walks by itself while it catches up; standing by the player it is guarded
  if task.type == "follow_player" and type(task._follow) == "table" and task._follow.walk then return nil end
  task._step_out = task._step_out or M.new_state()
  -- a fight at low health runs its own retreat
  local r = M.tick(task._step_out, c, function(body) return fight_retreating(task, body) end)
  if type(r) ~= "table" then return r end
  if r.outcome ~= "out" then return failed(r.detail) end
  -- out of the fire: the job goes on, or (one step-out too many) stops
  local stop = r.cap and string.format("standing in %s again and again: stepped out %d times in %d s; stopped "
    .. "(out at (%.1f, %.1f))", r.label, r.cap.count, r.cap.seconds, r.x, r.y)
  pcall(events.push, "stepped_out", string.format("%s moved out of %s to (%.1f, %.1f); job #%s (%s) %s",
    companion.context(), r.label, r.x, r.y, tostring(task.id), tostring(task.type),
    stop and "stops: it stood in fire too often" or "goes on"),
    { companion = companion.context(), job_id = task.id, ticks = r.ticks })
  if stop then return failed(stop) end
  return nil
end

-- ---------------------------------------------------------------- idle
-- A companion with no active job and an empty queue (or no lane at all) is
-- the owner itself (#106, ADR 0004): tasks.on_tick calls M.idle every tick
-- for every live companion that has no job to run. Same engine, same rules;
-- the state is the companion's, in storage.step_out_idle[name], never a job:
-- nothing shows in job_status, no queue is blocked or cancelled.
--   * out: stepped_out "<name> moved out of <fire> to (x, y) while idle"
--     (no job id). Only step-outs that end out (off rails) count toward MAX_STEPS
--     (st.count_out); at the mark one summary event (capped = {count,
--     seconds}), then no single events until a step-out comes without the
--     cap; it keeps stepping out either way (no job to end, A.3 holds per
--     step: STEP_TICKS, MAX_REPICKS);
--   * a failed step, or ground, route or rails unreadable: step_out_refused
--     with the reason, once: the same reason (cause and kind) is not
--     reported again until the reason changes, a step-out ended out, it
--     drives, or no fire was found for ANCHOR_CALM_TICKS in a row. It keeps trying silently,
--     RETRY_TICKS apart, at once when the situation changes (situation());
--   * enemies: one anchor per fire episode (st.keep_anchor), from the first
--     try that finds fire until no fire was found for ANCHOR_CALM_TICKS in a
--     row (or it drives, respawns or a job takes over); every step checks
--     enemies against the anchor and against its own origin, so repeated
--     steps can't creep toward an enemy;
--   * the events go to the companion's own ring (events.push_own, ADR 0003);
--   * stopped on a rail out of the fire: reported once, without a retry
--     promise (out of the fire there is nothing to retry; the agent moves it);
--   * a body or vehicle that can't be read: given up quietly (the engine held
--     MAX_UNREAD_TICKS), the same wait before the next try;
--   * a driver: the engine stands back; no body (dead): the state is dropped,
--     and a new body starts fresh.
-- No return: once out the companion stays where it stepped to.
M.RETRY_TICKS = 60
-- a fire episode (one enemy anchor) ends after this long with no fire under
-- the companion; driving, a new body and a job end it at once
M.ANCHOR_CALM_TICKS = 600

local function idle_root()
  storage.step_out_idle = storage.step_out_idle or {}
  return storage.step_out_idle
end

-- The fires reaching the character (their positions, sorted; standing_in's
-- own scan, so the wait costs no more than the check) and where fire hit
-- this body lately. The refusal's snapshot (`snapshot` true) also counts the
-- spot it stands on as hit: a hit there is the fire it already stood in.
-- nil: unreadable.
local function situation(c, snapshot)
  local pos = c.position
  local fires = hazards.fires(c, pos, hazards.IN_RADIUS + 1)
  if not fires then return nil end
  local keys = {}
  for _, f in ipairs(fires) do
    if hazards.covers(f, pos) then
      local p = fire_pos(f)
      keys[#keys + 1] = p and string.format("%.2f,%.2f", p.x, p.y) or "?"
    end
  end
  table.sort(keys)
  local spots = snapshot and { { x = pos.x, y = pos.y } } or {}
  for _, h in ipairs(hazards.recent_hits(c)) do spots[#spots + 1] = { x = h.x, y = h.y } end
  return { fires = table.concat(keys, ";"), hits = spots }
end

-- Has the situation changed since the refusal: a different set of fires
-- reaching it, or a fire hit at a new spot (farther than hazards.HIT_NEAR
-- from where it stood at the refusal and from every spot hit before). Hits
-- on the same spot (a puddle burning it every tick) and moving alone (a
-- belt) are no change; unreadable is no change (the wait runs out).
local function changed(seen, c)
  if not seen then return false end
  local now = situation(c, false)
  if not now then return false end
  if now.fires ~= seen.fires then return true end
  for _, h in ipairs(now.hits) do
    local known = false
    for _, k in ipairs(seen.hits) do
      if dist(h, k) <= hazards.HIT_NEAR then known = true break end
    end
    if not known then return true end
  end
  return false
end

function M.clean_error(err)
  return (tostring(err):gsub("^__[%w%-_]+__/[%w%-_/%.]+:%d+: ", ""))
end

-- What makes two refusals the same reason: cause and kind (the counts per
-- kind flip as puddles and biters come and go; the text shows them anyway).
local function reason_key(r)
  return tostring(r.cause) .. "|" .. tostring(r.kind)
end

local function refused(name, c, rec, r)
  rec.retry_at = game.tick + M.RETRY_TICKS
  local ok, seen = pcall(situation, c, true)
  rec.seen = ok and seen or nil
  -- a body or vehicle that can't be read: no event, just the wait
  if r.cause == "unread" and (r.kind == "body" or r.kind == "vehicle") then return end
  local key = reason_key(r)
  if rec.reported == key then return end -- said once; the tries go on silently
  rec.reported = key
  local text
  if r.kind == "on_rail" then
    text = string.format("%s didn't finish stepping out while idle: %s; it is out of the fire but stands on a rail "
      .. "and won't move by itself: move it off the rail", name, r.detail)
  else
    text = string.format("%s didn't step out while idle: %s; it keeps trying every second and reports again only if "
      .. "the reason changes, after it got out, or after 10 s clear of fire", name, r.detail)
  end
  pcall(events.push_own, "step_out_refused", text,
    { companion = name, reason = r.kind, cause = r.cause, refusals = r.why })
end

local function out(name, rec, r)
  rec.reported = nil -- out: a later refusal is news again
  if r.cap then
    if rec.capped then return end
    rec.capped = true
    pcall(events.push_own, "stepped_out", string.format("%s stood in %s again and again while idle: stepped out %d "
      .. "times within %d s, now at (%.1f, %.1f); it keeps stepping out, and further step-outs are not reported one "
      .. "by one until fewer than %d fall within %d s", name, r.label, r.cap.count + 1, r.cap.seconds, r.x, r.y,
      M.MAX_STEPS, M.STEPS_WINDOW_TICKS / 60),
      { companion = name, ticks = r.ticks, capped = { count = r.cap.count + 1, seconds = r.cap.seconds } })
    return
  end
  rec.capped = nil
  pcall(events.push_own, "stepped_out", string.format("%s moved out of %s to (%.1f, %.1f) while idle", name, r.label,
    r.x, r.y), { companion = name, ticks = r.ticks, routine = true })
end

-- One tick for the idle companion `name` with body c (nil: no body). Returns
-- true when it made a full try (no fire found, or a step-out ended either
-- way), false while a step is under way, nil while it waits.
function M.idle(name, c)
  local root = idle_root()
  if c == nil then
    root[name] = nil -- dead: a new body starts fresh
    return
  end
  local id = body_id(c)
  local rec = root[name]
  if not rec or rec.body ~= id then
    rec = { body = id, st = M.new_state() }
    rec.st.count_out, rec.st.keep_anchor = true, true
    root[name] = rec
  end
  -- driving ends the fire episode at once, also during the refusal wait
  -- (changed() only looks at fire and hits): the anchor, the reported
  -- reasons and the wait go, the engine below stands back for the driver
  local okd, driving = pcall(function() return c.vehicle ~= nil end)
  if okd and driving then
    rec.st.anchor, rec.reported, rec.retry_at, rec.seen, rec.calm_since = nil, nil, nil, nil, nil
  end
  if rec.retry_at then
    if game.tick < rec.retry_at then
      local okc, moved_on = pcall(changed, rec.seen, c)
      if not (okc and moved_on) then return end -- unreadable: no change, the wait runs out
    end
    rec.retry_at, rec.seen = nil, nil
  end
  -- an error in the engine is no read failure: it goes up to tasks.on_tick,
  -- which reports it as an error (M.idle_error)
  local r = M.tick(rec.st, c)
  if r == nil then
    -- no fire (or driving). The fire episode (its enemy anchor, and the
    -- reasons already reported) ends once no fire was found for
    -- ANCHOR_CALM_TICKS in a row, at once when it drives: a spitter spitting
    -- again within that time (a felt hit lasts 30 ticks, so the fire
    -- flickers between spits) neither starts a new anchor where the last
    -- step ended nor makes the same refusal news again.
    rec.calm_since = rec.calm_since or game.tick
    if (okd and driving) or game.tick - rec.calm_since >= M.ANCHOR_CALM_TICKS then
      rec.st.anchor, rec.reported = nil, nil
    end
    return true
  end
  rec.calm_since = nil
  if type(r) ~= "table" then return false end
  if r.outcome == "out" then out(name, rec, r) else refused(name, c, rec, r) end
  return true
end

-- A job takes the companion (it has an active job or a queue): the whole
-- idle state is dropped (a step under way stops the body; the refusal wait,
-- the reported reason, the cap note and the step window go too) and the
-- job's own guard starts fresh. Interim rule until the handover (#107).
function M.idle_drop(name, c)
  -- the idle check's error wait and text belong to the idle state too
  local errs = storage.step_out_idle_errors and storage.step_out_idle_errors[name]
  if type(errs) == "table" then errs.idle = nil end
  local rec = storage.step_out_idle and storage.step_out_idle[name]
  if rec then
    M.release(rec.st, c)
    storage.step_out_idle[name] = nil
  end
  return true
end

-- tasks.on_tick caught an error in M.idle (path "idle") or M.idle_drop
-- (path "drop"): the step under way is released (the body stops, the idle
-- state is dropped) and the error is reported as step_out_refused (reason
-- "error"), once per error text, path and companion, so a lasting error
-- can't flood the events. After an error in the idle check the next one comes
-- RETRY_TICKS later at the earliest (M.idle_waits). M.idle_ok clears it.
local function errors_of(name)
  storage.step_out_idle_errors = storage.step_out_idle_errors or {}
  local e = storage.step_out_idle_errors[name]
  if type(e) ~= "table" then
    e = {}
    storage.step_out_idle_errors[name] = e
  end
  return e
end

function M.idle_error(name, c, err, path)
  local root = idle_root()
  local rec = root[name]
  if rec then pcall(M.release, rec.st, c) end
  if c then stand(c) end
  root[name] = nil
  local text = M.clean_error(err)
  local errs = errors_of(name)
  local last = errs[path]
  errs[path] = { text = text, retry_at = path == "idle" and game.tick + M.RETRY_TICKS or nil, body = c and body_id(c) }
  if last and last.text == text then return end
  local msg
  if path == "drop" then
    msg = string.format("%s: a job took over, but its idle step-out couldn't be dropped: internal error: %s; the "
      .. "body was stopped and the job runs with its own step-out guard; reported again only after a different error "
      .. "or a drop that worked", name, text)
  else
    msg = string.format("%s doesn't step out while idle: internal error in its fire check: %s; it tries again every "
      .. "second and reports again only after a different error or a check that worked", name, text)
  end
  pcall(events.push_own, "step_out_refused", msg, { companion = name, reason = "error", cause = "error" })
end

-- Is the idle check of `name` (body c) waiting after an internal error? The
-- wait and the remembered text belong to the body that had the error: a new
-- body (respawn) starts without them.
function M.idle_waits(name, c)
  local errs = storage.step_out_idle_errors and storage.step_out_idle_errors[name]
  local e = type(errs) == "table" and errs.idle
  if not e then return false end
  if c and e.body ~= body_id(c) then
    errs.idle = nil
    return false
  end
  return e.retry_at ~= nil and game.tick < e.retry_at
end

-- The idle check (path "idle") made a full try, or the drop ("drop") ran,
-- without an error: a later error there is news. A tick that only held a
-- step under way doesn't count (an error on the next tick of every step
-- would be reported again and again).
function M.idle_ok(name, path)
  local errs = storage.step_out_idle_errors and storage.step_out_idle_errors[name]
  if type(errs) == "table" and errs[path] then errs[path] = nil end
end

-- The companion is retired: its idle state goes with it.
function M.forget(name)
  if storage.step_out_idle then storage.step_out_idle[name] = nil end
  if storage.step_out_idle_errors then storage.step_out_idle_errors[name] = nil end
end

return M
