-- Step out of ground fire before a job acts (#96). A character placing
-- turrets, inserting ammo, waiting or on defend duty doesn't move by itself,
-- so it used to stand in spitter acid until it died. tasks.lua calls
-- M.guard right before every runner tick (rule A.1: checked at the moment of
-- action); movement jobs (walk_to, drive_to, follow_player) and drivers are
-- left alone. fight is not exempt (a fighting character steps out too),
-- except below its flee_below health: then fight's own retreat walks it away.
--
-- While the character stands in a fire (a fire reaching its position, or a
-- fire hit felt right there: hazards.standing_in), the runner is held and the
-- character walks (normal walking, no teleport) to the nearest tile that
--   * has no fire, and no place where fire hit it lately, within
--     hazards.CLEAR_RADIUS,
--   * is known ground a character can stand on (no water, nothing solid),
--   * isn't covered by one of our own entities (belts and ghosts included),
--   * is no closer to the nearest visible enemy than where the step began,
--     comes into the attack range of no visible enemy whose range doesn't
--     already cover that point (nor closer than that point to one whose
--     range does), and has no more visible enemies around it,
-- preferring tiles that keep the job's target within reach.
--
-- The way there is checked too, every tick: the stretch from the character
-- to the point the walker heads to (a path waypoint, the tile on the last
-- straight stretch, or the walker's escape spot when it first steps clear of
-- a building), sampled every ROUTE_SAMPLE tiles. It must not bring the
-- character into the range of an enemy that reaches neither where the step
-- began nor where it stands now (nor closer than both to one that reaches
-- either), nor among more enemies than at either point, nor closer than it
-- is now to any fire or recorded hit within CLEAR_RADIUS, the one it
-- started in too (the first WAYPOINT_SLACK around the character excepted).
-- The point it heads to may lie at most WAYPOINT_SLACK = 0.25 tiles closer to
-- the nearest visible enemy than where the step began or where it stands
-- now. That slack is an accepted tolerance (the pathfinder's first waypoints
-- sit around the start, off it by a fraction of a tile); the target tile
-- itself never comes closer than where the step began, which anchors the
-- step. Every straight line (ours, the walker's last stretch, its escape)
-- must also fit a character all along. Anything the walker takes up inside
-- walk.step (a path, a waypoint, an escape or its spot) is checked right
-- after it, before the engine moves the body. A tile or way that fails is
-- dropped and another tile chosen. While the pathfinder hasn't answered
-- yet, or when the walker's escape from a building leads somewhere unsafe,
-- the character walks straight toward the tile when that straight line
-- passes the same checks; otherwise it waits for the path (or, for the
-- escape, drops the tile). A path that arrives after such a hop skips the
-- waypoints the character has already left behind.
--
-- The step is bounded (STEP_TICKS from the first sight of the fire); without
-- a tile, or when the step doesn't finish in time, the job fails with the
-- reason. A body, ground, enemies or fire that can't be read hold the step
-- for MAX_UNREAD_TICKS, then the job fails with that reason; with no body at
-- all (dead) the guard stands back. The runner resumes where it left off
-- once the character is out; however the job ends, M.stop drops the step.
local hazards = require("scripts.hazards")
local walk = require("scripts.actions.walk")
local vision = require("scripts.vision")
local events = require("scripts.events")
local companion = require("scripts.companion")

local M = {}

M.SEARCH_RADIUS = 8
M.STEP_TICKS = 5 * 60
local ARRIVE_WITHIN = 0.3
-- Accepted tolerance: a waypoint may lie up to 0.25 tiles closer to the
-- nearest visible enemy than where the step began; the target tile never does.
local WAYPOINT_SLACK = 0.25
local ROUTE_SAMPLE = 0.5        -- the way is checked every this many tiles
local MAX_UNREAD_TICKS = 3      -- an unreadable check holds this often, then the job fails
local RANGE_CAP = 60            -- attack ranges are capped here; an unreadable one counts as this
local RANGE_MARGIN = 1          -- the character's own size and a little room
local ENEMY_RADIUS = RANGE_CAP + RANGE_MARGIN -- enemies are looked for this far out (plus the search radius)
local CROWD_RADIUS = 12         -- "more enemies around": counted this far from a point
local ENEMY_TYPES = { "unit", "unit-spawner", "turret", "spider-unit", "segmented-unit" }
-- jobs that move the character themselves
M.EXEMPT = { walk_to = true, drive_to = true, follow_player = true }
-- walker phases before the pathfinder's answer is in
local PENDING = { request = true, waiting = true, retry_wait = true }
-- our things that are no footprint to keep off (they move, or are no building)
local NOT_FOOTPRINT = { character = true, ["character-corpse"] = true, fire = true, sticker = true, stream = true,
  projectile = true, ["construction-robot"] = true, ["logistic-robot"] = true, ["combat-robot"] = true,
  ["item-entity"] = true, ["smoke-with-trigger"] = true }

local function dist_sq(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

local function failed(detail) return { status = "failed", detail = detail } end

-- drop a step's pending path request (a late answer is then not kept for nobody)
local function forget(s)
  if s and s.walk then pcall(walk.forget, s.walk) end
end

local function body_id(c)
  local id
  pcall(function() id = c.unit_number end)
  return id
end

local function tile_key(p) return p.x .. "," .. p.y end

-- why tiles were turned down, for the failure text
local function counters() return { fire = 0, enemy = 0, unknown = 0, blocked = 0, ours = 0, dropped = 0 } end

-- The job's map target, if it has one ({x, y} in position, target or center).
local function job_target(task)
  for _, k in ipairs({ "position", "target", "center" }) do
    local t = task[k]
    if type(t) == "table" and type(t.x) == "number" and type(t.y) == "number" then return t end
  end
  return nil
end

-- An enemy's attack range from its prototype, capped; spawners don't attack
-- themselves. Unreadable counts as RANGE_CAP (A.2).
local function attack_range(e)
  local okt, t = pcall(function() return e.type end)
  if okt and t == "unit-spawner" then return 0 end
  local ok, r = pcall(function() return e.prototype.attack_parameters.range end)
  if ok and type(r) == "number" and r >= 0 then return math.min(r, RANGE_CAP) end
  return RANGE_CAP
end

-- Visible enemies around pos as {x, y, range}, or nil and why they couldn't be read.
local function visible_enemies(c, pos)
  local ok, list = pcall(function()
    return c.surface.find_entities_filtered({ position = pos, radius = ENEMY_RADIUS + M.SEARCH_RADIUS,
      force = "enemy", type = ENEMY_TYPES })
  end)
  if not ok or type(list) ~= "table" then return nil, "the enemies around couldn't be read" end
  local ok2, seen = pcall(vision.filter_visible, list, c.surface, c.force)
  if not ok2 or type(seen) ~= "table" then return nil, "the enemies around couldn't be checked for visibility" end
  local out = {}
  for _, e in ipairs(seen) do
    local okp, p = pcall(function() return e.position end)
    if not okp or type(p) ~= "table" then return nil, "an enemy's position couldn't be read" end
    out[#out + 1] = { x = p.x, y = p.y, range = attack_range(e) }
  end
  return out
end

local function crowd(enemies, pos)
  local n, r2 = 0, CROWD_RADIUS * CROWD_RADIUS
  for _, p in ipairs(enemies) do
    if dist_sq(p, pos) <= r2 then n = n + 1 end
  end
  return n
end

local function nearest(enemies, pos)
  local best, best_d
  for _, p in ipairs(enemies) do
    local d = dist_sq(p, pos)
    if not best_d or d < best_d then best, best_d = p, d end
  end
  return best
end

-- Does p bring the character into an enemy's reach? Into the range of an
-- enemy whose range reaches neither `origin` (where the step began) nor
-- `here` (where the character stands now), or, for one whose range already
-- reaches either, closer to it than both (`slack` tiles allowed). Comparing
-- with `here` too lets a character walk on out of the range of an enemy
-- that closed in during the step.
local function into_range(enemies, origin, here, p, slack)
  for _, e in ipairs(enemies) do
    local r = e.range + RANGE_MARGIN
    local d_o, d_h, d_p = math.sqrt(dist_sq(origin, e)), math.sqrt(dist_sq(here, e)), math.sqrt(dist_sq(p, e))
    if d_o > r and d_h > r then
      if d_p <= r then return true end
    elseif d_p < math.min(d_o, d_h) - (slack or 0) then
      return true
    end
  end
  return false
end

-- more enemies around p than around where the step began and where the
-- character stands now
local function more_crowded(enemies, origin, here, p)
  return crowd(enemies, p) > math.max(crowd(enemies, origin), crowd(enemies, here))
end

-- Is one of our own entities (not a character, robot or fire) on the tile?
-- An unreadable scan counts as occupied (fail safe).
local function own_footprint(c, pos)
  local h = 0.25
  local ok, list = pcall(function()
    return c.surface.find_entities_filtered({ area = { { pos.x - h, pos.y - h }, { pos.x + h, pos.y + h } },
      force = c.force })
  end)
  if not ok or type(list) ~= "table" then return true end
  for _, e in ipairs(list) do
    local okt, t = pcall(function() return e.type end)
    if not okt then return true end
    if e ~= c and not NOT_FOOTPRINT[t] then return true end
  end
  return false
end

local function standable(c, pos)
  local ok, fits = pcall(function()
    return c.surface.can_place_entity({ name = "character", position = pos, force = c.force })
  end)
  return ok and fits == true
end

-- a fire within CLEAR_RADIUS of a point reaches it (fire_at adds the margin
-- to IN_RADIUS, the radius that counts as standing in a fire)
local CLEAR_MARGIN = hazards.CLEAR_RADIUS - hazards.IN_RADIUS

local function near_hit(hits, pos)
  local r2 = hazards.CLEAR_RADIUS * hazards.CLEAR_RADIUS
  for _, h in ipairs(hits) do
    if (h.x - pos.x) ^ 2 + (h.y - pos.y) ^ 2 <= r2 then return true end
  end
  return false
end

-- `walking_to`: the tile is the one the character is walking to; once its
-- body overlaps the tile, can_place_entity refuses it for that body alone
-- (measured live: the re-check then sent it on to the next tile, tile after
-- tile). Nothing new can be built there while the body stands on it, and
-- tiles don't change, so the standability check is skipped then.
local function on_tile(c, pos)
  local p = c.position
  return math.abs(p.x - pos.x) < 0.45 and math.abs(p.y - pos.y) < 0.45
end

-- Every check a tile must pass, against the situation right now. `from` is
-- where the step began, `enemies` the visible enemies, so the enemy rules
-- compare with that point; `why` counts the refusals.
local function tile_ok(c, pos, fires, hits, enemies, from, why, walking_to)
  if hazards.fire_at(fires, pos, CLEAR_MARGIN) or near_hit(hits, pos) then
    why.fire = why.fire + 1
    return false
  end
  -- strict against where the step began: the step never ends closer to the
  -- nearest enemy, however it went (this anchors the looser way checks)
  local foe = nearest(enemies, from)
  if foe and dist_sq(pos, foe) < dist_sq(from, foe) then why.enemy = why.enemy + 1 return false end
  local here = c.position
  if into_range(enemies, from, here, pos) or more_crowded(enemies, from, here, pos) then
    why.enemy = why.enemy + 1
    return false
  end
  local okk, known = pcall(vision.is_known, c.surface, c.force, pos)
  if not (okk and known) then why.unknown = why.unknown + 1 return false end
  if not (walking_to and on_tile(c, pos)) and not standable(c, pos) then
    why.blocked = why.blocked + 1
    return false
  end
  if own_footprint(c, pos) then why.ours = why.ours + 1 return false end
  return true
end

local function no_tile_text(why)
  local parts = {}
  for _, k in ipairs({ "fire", "enemy", "unknown", "blocked", "ours", "dropped" }) do
    if why[k] > 0 then
      parts[#parts + 1] = why[k] .. " " .. ({ fire = "near fire", enemy = "toward or among enemies",
        unknown = "unexplored", blocked = "water or blocked", ours = "our buildings",
        dropped = "whose way out was unsafe" })[k]
    end
  end
  return "no safe tile within " .. M.SEARCH_RADIUS .. " tiles" .. (#parts > 0 and (" (" .. table.concat(parts, ", ")
    .. ")") or "")
end

-- The tile to step to, or nil, why and whether it was a read failure. Tile
-- centres within SEARCH_RADIUS of the character and of `origin` (where the
-- step began: a re-plan doesn't wander off), not in `excluded` (tiles whose
-- way out was dropped), those keeping the job target in reach first, then
-- the nearest. The enemy rules compare with `origin`, as the re-check does.
function M.safe_spot(task, c, origin, excluded)
  local pos = c.position
  origin = origin or pos
  local fires, fwhy = hazards.fires(c, pos, M.SEARCH_RADIUS + hazards.CLEAR_RADIUS + 1)
  if not fires then return nil, fwhy, true end
  local enemies, ewhy = visible_enemies(c, pos)
  if not enemies then return nil, ewhy, true end
  local target = job_target(task)
  local reach
  pcall(function() reach = c.reach_distance end)
  local cx, cy = math.floor(pos.x) + 0.5, math.floor(pos.y) + 0.5
  local r = M.SEARCH_RADIUS
  local cands = {}
  local why = counters()
  for dx = -r, r do
    for dy = -r, r do
      local p = { x = cx + dx, y = cy + dy }
      local d2 = dist_sq(p, pos)
      if d2 <= r * r and dist_sq(p, origin) <= r * r and excluded and excluded[tile_key(p)] then
        why.dropped = why.dropped + 1
      elseif d2 <= r * r and dist_sq(p, origin) <= r * r then
        local in_reach = target and type(reach) == "number" and dist_sq(p, target) <= (reach - 0.5) ^ 2 or false
        cands[#cands + 1] = { p = p, d2 = d2, reach = in_reach }
      end
    end
  end
  table.sort(cands, function(a, b)
    if a.reach ~= b.reach then return a.reach end
    return a.d2 < b.d2
  end)
  local hits = hazards.recent_hits(c)
  for _, cand in ipairs(cands) do
    if tile_ok(c, cand.p, fires, hits, enemies, origin, why) then return cand.p end
  end
  return nil, no_tile_text(why)
end

-- Where a fire's centre is, or nil when it can't be read.
local function fire_pos(f)
  local ok, p = pcall(function() return f.position end)
  if ok and type(p) == "table" then return p end
  return nil
end

-- Is p closer than the character now to a point that reaches it (`reach`
-- tiles)? Right around the character (within ROUTE_SAMPLE) WAYPOINT_SLACK
-- is allowed: the pathfinder's first waypoint sits a fraction of a tile off
-- where it was asked for.
local function closer_to(here, p, centre, reach)
  local d_p = math.sqrt(dist_sq(p, centre))
  if d_p > reach then return false end
  local slack = dist_sq(p, here) <= ROUTE_SAMPLE * ROUTE_SAMPLE and WAYPOINT_SLACK or 1e-6
  return d_p < math.sqrt(dist_sq(here, centre)) - slack
end

-- The way from the character to `goal`, sampled every ROUTE_SAMPLE tiles.
-- Returns true, false (bad: the reason in s.route_bad), or false and why
-- when fire couldn't be read. No sample may come into an enemy's reach (see
-- into_range) or among more enemies, nor closer than the character is now
-- to a fire or a recorded hit within CLEAR_RADIUS (also the fire it started
-- in: a path back to where it was asked for leads into the puddle). A
-- `straight` way (no path behind it) must also fit a character all along
-- (no water, nothing solid), past the character's own body.
local function route_ok(c, s, goal, enemies, straight)
  local here = c.position
  local foe = nearest(enemies, s.origin)
  if foe and math.sqrt(dist_sq(goal, foe)) < math.sqrt(dist_sq(s.origin, foe)) - WAYPOINT_SLACK
    and math.sqrt(dist_sq(goal, foe)) < math.sqrt(dist_sq(here, foe)) - WAYPOINT_SLACK then
    s.route_bad = "toward the enemy"
    return false
  end
  local len = math.sqrt(dist_sq(here, goal))
  local mid = { x = (here.x + goal.x) / 2, y = (here.y + goal.y) / 2 }
  local fires, fwhy = hazards.fires(c, mid, len / 2 + hazards.CLEAR_RADIUS + 2)
  if not fires then return false, fwhy end
  local hits = hazards.recent_hits(c)
  local n = math.max(1, math.ceil(len / ROUTE_SAMPLE))
  for i = 1, n do
    local t = i / n
    local p = { x = here.x + (goal.x - here.x) * t, y = here.y + (goal.y - here.y) * t }
    if into_range(enemies, s.origin, here, p, WAYPOINT_SLACK) then s.route_bad = "into an enemy's range" return false end
    if more_crowded(enemies, s.origin, here, p) then s.route_bad = "among more enemies" return false end
    if straight and not on_tile(c, p) and not standable(c, p) then s.route_bad = "blocked" return false end
    for _, f in ipairs(fires) do
      if hazards.covers(f, p, CLEAR_MARGIN) then
        local fp = fire_pos(f)
        -- closer to that fire than the character is now (or no telling): bad
        if not fp or closer_to(here, p, fp, math.huge) then
          s.route_bad = "past more fire"
          return false
        end
      end
    end
    for _, h in ipairs(hits) do
      if closer_to(here, p, h, hazards.CLEAR_RADIUS) then
        s.route_bad = "where fire hit me"
        return false
      end
    end
  end
  return true
end

-- The point the walker moves the body toward right now, or nil while it
-- doesn't move it (waiting for a path).
local function heading(s)
  local w = s.walk
  if w.phase == "following" and type(w.path) == "table" and w.path[w.waypoint] then return w.path[w.waypoint] end
  if w.phase == "escape" then return w.escape and w.escape.spot or nil end
  if w.phase == "following" or w.phase == "straight" then return s.spot end
  return nil
end

-- The chosen tile and the way the walker takes are still good right now
-- (re-checked every tick of the step), against the enemies as they stand
-- now. Returns ok, or false and why when fire or enemies couldn't be read;
-- a bad way out is marked in s.route_bad. `goal` overrides the point the
-- way is checked to: the tile itself for a straight walk, then also checked
-- to fit a character all along.
local function still_ok(c, s, goal)
  local fires, fwhy = hazards.fires(c, s.spot, hazards.CLEAR_RADIUS + 2)
  if not fires then return false, fwhy end
  local enemies, ewhy = visible_enemies(c, c.position)
  if not enemies then return false, ewhy end
  if not tile_ok(c, s.spot, fires, hazards.recent_hits(c), enemies, s.origin, counters(), true) then return false end
  local wp = goal or heading(s)
  if not wp then return true end -- still waiting for a path: the body doesn't move
  -- every straight line (ours, the walker's last stretch, its escape) must fit a character
  local ph = s.walk.phase
  return route_ok(c, s, wp, enemies, goal ~= nil or ph == "straight" or ph == "escape")
end

-- How the character goes this tick, against the tile and its way right now:
-- "walker" (the walker's own way is fine), "straight" (straight at the tile:
-- while the path is pending, or when the walker's escape from a building
-- leads somewhere unsafe, measured live: refusing that escape alone dropped
-- one tile a tick until none was left), "wait" (the path is pending and the
-- straight line isn't clear: stand), or nil (stand; the tile is dropped when
-- s.route_bad is set), plus why on a read failure.
local function way(c, s)
  local ok, uwhy = still_ok(c, s)
  if uwhy then return nil, uwhy end
  local ph = s.walk.phase
  if ok and not PENDING[ph] then return "walker" end
  if not ok and not (ph == "escape" and s.route_bad) then return nil end
  local bad = s.route_bad
  s.route_bad = nil
  local ok2, uwhy2 = still_ok(c, s, s.spot)
  if uwhy2 then return nil, uwhy2 end
  if ok2 then return "straight" end
  if PENDING[ph] then
    s.route_bad = nil -- the pathfinder may still find a good way there
    return "wait"
  end
  s.route_bad = bad or s.route_bad
  return nil
end

-- a tile whose way out leads toward the enemy or past more fire is not
-- taken again in this step
local function drop_route(s)
  if s.route_bad then s.excluded[tile_key(s.spot)] = true end
end

-- The step is over: drop its pending path request and its state.
local function end_step(task, s)
  forget(s)
  task._hazard = nil
end

-- Choose a tile and start walking. `prev` is the step so far (its origin,
-- deadline and dropped tiles carry over). Returns nil, or a
-- failure ({status, detail, unread = why} when it was a read failure).
local function plan(task, c, label, prev)
  local origin = prev and prev.origin or { x = c.position.x, y = c.position.y }
  local excluded = prev and prev.excluded or {}
  local spot, why, unread = M.safe_spot(task, c, origin, excluded)
  if not spot then
    local f = failed(string.format("standing in %s at (%.1f, %.1f); %s", label, c.position.x, c.position.y, why))
    if unread then f.unread = why end
    return f
  end
  local old = task._hazard
  if old and not old.route_bad and old.spot.x == spot.x and old.spot.y == spot.y then
    -- the same tile again: keep walking there (a restart would ask for a new path every tick)
    old.label = label
    return nil
  end
  forget(old)
  local s = { label = label, spot = spot, walk = {}, deadline = prev and prev.deadline or game.tick + M.STEP_TICKS,
    body = body_id(c), origin = origin, excluded = excluded, started = prev and prev.started or game.tick }
  task._hazard = s
  walk.begin(s.walk, c, spot, ARRIVE_WITHIN)
  return nil
end

-- Read failures hold the step (the character stands), then fail the job
-- with the reason (A.2, A.3). Two counters: the character and the ground
-- under it, and the way out (fire and enemies around).
local function hold_unread(task, c, counter, text)
  task[counter] = (task[counter] or 0) + 1
  if task[counter] >= MAX_UNREAD_TICKS then
    task[counter] = nil
    end_step(task, task._hazard)
    return failed(text)
  end
  if c then pcall(function() c.walking_state = { walking = false } end) end
  return "hold"
end

local function unread_route(task, c, why)
  return hold_unread(task, c, "_hazard_unread_route", "couldn't check the way out of the fire: " .. why)
end

local function unread_scan(task, c, text)
  return hold_unread(task, c, "_hazard_unread_scan", text)
end

local function done(task, c, s)
  end_step(task, s)
  task._hazard_unread_route = nil
  c.walking_state = { walking = false }
  pcall(events.push, "stepped_out", string.format("%s moved out of %s to (%.1f, %.1f); job #%s (%s) goes on",
    companion.context(), s.label, c.position.x, c.position.y, tostring(task.id), tostring(task.type)),
    { companion = companion.context(), job_id = task.id, ticks = game.tick - (s.started or game.tick) })
  return nil
end

-- Pick a new tile. Returns false when the step walks on (task._hazard is
-- the new step); else true and what the guard returns: a read-failure hold
-- or failure, the job's failure, or (when the character is already `out` of
-- the fire) the end of the step, with the job going on.
local function replan(task, c, label, prev, out)
  local f = plan(task, c, label, prev)
  if not f then return false end
  if f.unread then return true, unread_route(task, c, f.unread) end
  end_step(task, prev)
  if out and prev then return true, done(task, c, prev) end
  return true, f
end

-- A tile or way that failed its check: stop (the engine hasn't moved the
-- body yet this tick), hold on a read failure, or drop that tile; the next
-- tick picks another (bounded by the deadline).
local function refuse(task, c, s, uwhy)
  c.walking_state = { walking = false }
  if uwhy then return unread_route(task, c, uwhy) end
  drop_route(s)
  return "hold"
end

-- What the walker heads for, as a comparable key: a change inside walk.step
-- (a path arrived, a new waypoint, an escape started or its spot picked)
-- means the movement it set must be checked before the engine applies it.
local function movement_key(s)
  local w = s.walk
  local e = w.escape and w.escape.spot
  return table.concat({ tostring(w.phase), tostring(w.waypoint), e and (e.x .. "," .. e.y) or "-" }, "|")
end

-- After a straight hop (while the path was pending) the path still starts
-- where it was asked for: waypoints the character has already left behind
-- (closer to where the step began than it is now) are skipped, and the
-- walker is turned to the next one (it would walk back into the puddle).
local function skip_behind(c, s)
  local w = s.walk
  if w.phase ~= "following" or type(w.path) ~= "table" then return end
  local here = c.position
  local d_here = dist_sq(here, s.origin)
  local skipped = false
  while w.path[w.waypoint + 1] and dist_sq(w.path[w.waypoint], s.origin) < d_here do
    w.waypoint = w.waypoint + 1
    skipped = true
  end
  if skipped then
    c.walking_state = { walking = true, direction = walk.direction_toward(here, w.path[w.waypoint]) }
  end
end

-- One tick of a step under way. `fire` is what the character stands in now
-- (nil when out).
local function step(task, c, s, fire)
  if game.tick > s.deadline then
    if not fire then return done(task, c, s) end
    end_step(task, s)
    return failed(string.format("standing in %s at (%.1f, %.1f); couldn't walk out to (%.1f, %.1f) within %d s",
      s.label, c.position.x, c.position.y, s.spot.x, s.spot.y, M.STEP_TICKS / 60))
  end

  -- the tile may have caught acid, or an enemy moved: pick again from here
  -- (same bound). Also when the character is already out of the fire: where
  -- it stands now may be a belt it crossed (measured live: one declared out
  -- on a belt rode it back toward the spitter)
  local go, uwhy = way(c, s)
  if uwhy then return unread_route(task, c, uwhy) end
  if not go then
    drop_route(s)
    local stop, value = replan(task, c, s.label, s, not fire)
    if stop then return value end
    s = task._hazard
    -- the new tile and its way are checked before the first step too
    local uwhy2
    go, uwhy2 = way(c, s)
    if not go then return refuse(task, c, s, uwhy2) end
  end
  task._hazard_unread_route = nil

  local before = movement_key(s)
  local r = walk.step(s.walk, c, task.id)
  if r == nil and s.hopped then skip_behind(c, s) end
  if r == nil and movement_key(s) ~= before then
    -- a path arrived, the walker moved on to a new waypoint or started an
    -- escape, inside this step, and it has already set the movement: check
    -- that before the engine moves the body (walking_state applies after the
    -- script's tick, so stopping it here means no step at all)
    local uwhy3
    go, uwhy3 = way(c, s)
    if not go then return refuse(task, c, s, uwhy3) end
  end
  if r == nil and go == "straight" then
    s.hopped = true
    if dist_sq(c.position, s.spot) <= ARRIVE_WITHIN * ARRIVE_WITHIN then
      r = "arrived" -- there (the walker itself may still be busy with its escape)
    else
      -- at most SEARCH_RADIUS away; the line passed the same checks
      c.walking_state = { walking = true, direction = walk.direction_toward(c.position, s.spot) }
    end
  elseif r == nil and go == "wait" then
    c.walking_state = { walking = false }
  end
  if r == "arrived" then
    c.walking_state = { walking = false }
    local again, awhy = hazards.standing_in(c)
    if awhy then return "hold" end -- unknown: the next tick's check counts it (bounded)
    if not again then return done(task, c, s) end
    local stop, value = replan(task, c, hazards.label(again.name), s, false)
    if stop then return value end
    return "hold"
  elseif type(r) == "table" then
    if not fire then return done(task, c, s) end
    end_step(task, s)
    return failed(string.format("standing in %s at (%.1f, %.1f); couldn't walk out: %s", s.label,
      c.position.x, c.position.y, tostring(r.failed)))
  end
  return "hold"
end

-- fight below its flee_below health retreats by itself: that walk away
-- wins over stepping out (an unreadable health doesn't count as low)
local function fight_retreating(task, c)
  if task.type ~= "fight" or type(task.flee_below) ~= "number" then return false end
  local ok, low = pcall(function() return (c.health or 0) / math.max(c.max_health or 250, 1) < task.flee_below end)
  return ok and low == true
end

-- The job ended (done, failed, cancelled, also from outside the guard):
-- drop the step's pending path request and its state.
function M.stop(task)
  end_step(task, task._hazard)
  task._hazard_unread_scan, task._hazard_unread_route = nil, nil
end

-- Returns nil (run the job's tick), "hold" (the character is stepping out;
-- skip the runner this tick) or {status = "failed", detail = ...}.
function M.guard(task, c)
  if M.EXEMPT[task.type] then return nil end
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
    end_step(task, task._hazard)
    task._hazard_unread_scan, task._hazard_unread_route = nil, nil
    return nil
  end
  local s = task._hazard
  -- a new body (death and respawn) starts over
  if s and s.body ~= body_id(c) then
    end_step(task, s)
    s = nil
  end

  local fire, why = hazards.standing_in(c)
  if why then return unread_scan(task, c, "couldn't check the ground under me for acid or fire: " .. why) end
  task._hazard_unread_scan = nil

  if not s then
    if not fire then return nil end
    local stop, value = replan(task, c, hazards.label(fire.name), nil, false)
    if stop then return value end
    s = task._hazard
  end
  return step(task, c, s, fire)
end

return M
