-- Step out of ground fire before a job acts (#96). A character placing
-- turrets, inserting ammo, waiting or on defend duty doesn't move by itself,
-- so it used to stand in spitter acid until it died. tasks.lua calls
-- M.guard right before every runner tick (rule A.1: checked at the moment of
-- action); movement jobs (walk_to, drive_to, follow_player) and drivers are
-- left alone. While the character stands in a fire (a fire reaching its
-- position, or a fire hit felt right there: hazards.standing_in), the runner
-- is held and the character walks (normal walking, no teleport) to the
-- nearest tile that
--   * has no fire, and no place where fire hit it lately, within
--     hazards.CLEAR_RADIUS,
--   * is known ground a character can stand on (no water, nothing solid),
--   * isn't covered by one of our own entities (belts and ghosts included),
--   * is no closer to the nearest visible enemy than where the step began,
--     and has no more visible enemies around it,
-- preferring tiles that keep the job's target within reach. The tile and the
-- waypoint the walker heads to are re-checked every tick against that same
-- point (a waypoint also must not run within CLEAR_RADIUS of any fire but
-- the ones the character started in); a tile or route that fails is dropped
-- and another tile chosen. A new path or waypoint the walker takes up inside
-- walk.step is checked right after it, before the engine moves the body. The
-- step is bounded (STEP_TICKS from the first
-- sight of the fire); without a tile, or when the step doesn't finish in
-- time, the job fails with the reason. Enemies or fire that can't be read
-- hold the step for MAX_UNREAD_TICKS, then the job fails with that reason.
-- The runner resumes where it left off once the character is out.
local hazards = require("scripts.hazards")
local walk = require("scripts.actions.walk")
local vision = require("scripts.vision")
local events = require("scripts.events")
local companion = require("scripts.companion")

local M = {}

M.SEARCH_RADIUS = 8
M.STEP_TICKS = 5 * 60
local ARRIVE_WITHIN = 0.3
-- a waypoint may lie this much closer to the enemy than where the step
-- began: the pathfinder's first waypoints sit around the start, off it by
-- a fraction of a tile
local WAYPOINT_SLACK = 0.25
local MAX_UNREAD_TICKS = 3      -- an unreadable ground check holds this often, then the job fails
local ENEMY_RADIUS = 40         -- the nearest visible enemy is looked for this far out
local CROWD_RADIUS = 12         -- "more enemies around": counted this far from a tile
local ENEMY_TYPES = { "unit", "unit-spawner", "turret", "spider-unit", "segmented-unit" }
-- jobs that move the character themselves
M.EXEMPT = { walk_to = true, drive_to = true, follow_player = true }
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

-- The job's map target, if it has one ({x, y} in position, target or center).
local function job_target(task)
  for _, k in ipairs({ "position", "target", "center" }) do
    local t = task[k]
    if type(t) == "table" and type(t.x) == "number" and type(t.y) == "number" then return t end
  end
  return nil
end

-- Visible enemies around pos, or nil and why they couldn't be read.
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
    out[#out + 1] = { x = p.x, y = p.y }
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

-- a fire within CLEAR_RADIUS of a tile reaches it (fire_at adds the margin
-- to IN_RADIUS, the radius that counts as standing in a fire)
local CLEAR_MARGIN = hazards.CLEAR_RADIUS - hazards.IN_RADIUS

-- Every check a tile must pass, against the situation right now. `from` is
-- where the character stood in the fire, `enemies` the visible enemies, so
-- the direction and crowd rules compare with that.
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

local function tile_ok(c, pos, fires, hits, enemies, from, why, walking_to)
  if hazards.fire_at(fires, pos, CLEAR_MARGIN) or near_hit(hits, pos) then
    why.fire = why.fire + 1
    return false
  end
  local foe = nearest(enemies, from)
  if foe and dist_sq(pos, foe) < dist_sq(from, foe) then why.enemy = why.enemy + 1 return false end
  if crowd(enemies, pos) > crowd(enemies, from) then why.enemy = why.enemy + 1 return false end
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
  for _, k in ipairs({ "fire", "enemy", "unknown", "blocked", "ours" }) do
    if why[k] > 0 then
      parts[#parts + 1] = why[k] .. " " .. ({ fire = "near fire", enemy = "toward or among enemies",
        unknown = "unexplored", blocked = "water or blocked", ours = "our buildings" })[k]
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
  for dx = -r, r do
    for dy = -r, r do
      local p = { x = cx + dx, y = cy + dy }
      local d2 = dist_sq(p, pos)
      if d2 <= r * r and dist_sq(p, origin) <= r * r and not (excluded and excluded[p.x .. "," .. p.y]) then
        local in_reach = target and type(reach) == "number" and dist_sq(p, target) <= (reach - 0.5) ^ 2 or false
        cands[#cands + 1] = { p = p, d2 = d2, reach = in_reach }
      end
    end
  end
  table.sort(cands, function(a, b)
    if a.reach ~= b.reach then return a.reach end
    return a.d2 < b.d2
  end)
  local why = { fire = 0, enemy = 0, unknown = 0, blocked = 0, ours = 0 }
  local hits = hazards.recent_hits(c)
  for _, cand in ipairs(cands) do
    if tile_ok(c, cand.p, fires, hits, enemies, origin, why) then return cand.p end
  end
  return nil, no_tile_text(why)
end

-- The chosen tile is still good right now (re-checked every tick of the
-- step), against the enemies as they stand now: still no closer to the
-- nearest of them than where the step began, and no more of them around.
-- Returns ok, or false and why when fire or enemies couldn't be read.
local function still_ok(c, s)
  local fires, fwhy = hazards.fires(c, s.spot, hazards.CLEAR_RADIUS + 2)
  if not fires then return false, fwhy end
  local enemies, ewhy = visible_enemies(c, c.position)
  if not enemies then return false, ewhy end
  local why = { fire = 0, enemy = 0, unknown = 0, blocked = 0, ours = 0 }
  if not tile_ok(c, s.spot, fires, hazards.recent_hits(c), enemies, s.origin, why, true) then return false end
  -- the way there: the waypoint the walker heads to now
  local w = s.walk
  local wp
  if w.phase == "following" and type(w.path) == "table" then wp = w.path[w.waypoint] end
  if not wp and (w.phase == "following" or w.phase == "straight") then wp = s.spot end
  if not wp then return true end -- still waiting for a path: nothing walked yet
  local foe = nearest(enemies, s.origin)
  if foe and math.sqrt(dist_sq(wp, foe)) < math.sqrt(dist_sq(s.origin, foe)) - WAYPOINT_SLACK then
    s.route_bad = "toward the enemy"
    return false
  end
  local wfires, wwhy = hazards.fires(c, wp, hazards.CLEAR_RADIUS + 2)
  if not wfires then return false, wwhy end
  for _, f in ipairs(wfires) do
    local start = false
    for _, sf in ipairs(s.start_fires or {}) do
      if sf == f then start = true break end
    end
    if not start and hazards.covers(f, wp, CLEAR_MARGIN) then
      s.route_bad = "past more fire"
      return false
    end
  end
  return true
end

-- The fires the character starts in: its way out may lead through them.
local function start_fires(c, origin)
  local list = hazards.fires(c, origin, hazards.CLEAR_RADIUS + 2) or {}
  local out = {}
  for _, f in ipairs(list) do
    if hazards.covers(f, origin, CLEAR_MARGIN) then out[#out + 1] = f end
  end
  return out
end

-- Choose a tile and start walking. `prev` is the step so far (its origin,
-- deadline, starting fires and dropped tiles carry over). Returns nil, or a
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
    body = body_id(c), origin = origin, excluded = excluded,
    start_fires = prev and prev.start_fires or start_fires(c, origin) }
  task._hazard = s
  walk.begin(s.walk, c, spot, ARRIVE_WITHIN)
  return nil
end

-- A read failure while stepping: hold, then fail with the reason (A.2).
local function unread(task, c, why)
  task._hazard_unread_way = (task._hazard_unread_way or 0) + 1
  if task._hazard_unread_way >= MAX_UNREAD_TICKS then
    task._hazard_unread_way = nil
    forget(task._hazard)
    task._hazard = nil
    return failed("couldn't check the way out of the fire: " .. why)
  end
  c.walking_state = { walking = false }
  return "hold"
end

local function done(task, c, s)
  forget(s)
  task._hazard = nil
  task._hazard_unread_way = nil
  c.walking_state = { walking = false }
  pcall(events.push, "stepped_out", string.format("%s moved out of %s to (%.1f, %.1f); job #%s (%s) goes on",
    companion.context(), s.label, c.position.x, c.position.y, tostring(task.id), tostring(task.type)),
    { companion = companion.context(), job_id = task.id })
  return nil
end

-- Returns nil (run the job's tick), "hold" (the character is stepping out;
-- skip the runner this tick) or {status = "failed", detail = ...}.
function M.guard(task, c)
  if M.EXEMPT[task.type] then return nil end
  if not (c and c.valid) then return nil end
  local driving = false
  pcall(function() driving = c.vehicle ~= nil end)
  if driving then
    task._hazard = nil
    return nil
  end
  local s = task._hazard
  -- a new body (death and respawn) starts over
  if s and s.body ~= body_id(c) then
    task._hazard, s = nil, nil
  end

  local fire, why = hazards.standing_in(c)
  if why then
    task._hazard_unread = (task._hazard_unread or 0) + 1
    if task._hazard_unread >= MAX_UNREAD_TICKS then
      return failed("couldn't check the ground under me for acid or fire: " .. why)
    end
    c.walking_state = { walking = false }
    return "hold"
  end
  task._hazard_unread = nil

  if not s then
    if not fire then return nil end
    local f = plan(task, c, hazards.label(fire.name))
    if f and f.unread then return unread(task, c, f.unread) end
    if f then return f end
    s = task._hazard
  end

  if game.tick > s.deadline then
    if not fire then return done(task, c, s) end
    forget(s)
    task._hazard = nil
    return failed(string.format("standing in %s at (%.1f, %.1f); couldn't walk out to (%.1f, %.1f) within %d s",
      s.label, c.position.x, c.position.y, s.spot.x, s.spot.y, M.STEP_TICKS / 60))
  end

  -- the tile may have caught acid, or an enemy moved: pick again from here
  -- (same bound). Also when the character is already out of the fire: where
  -- it stands now may be a belt it crossed (measured live: one declared out
  -- on a belt rode it back toward the spitter)
  local ok, uwhy = still_ok(c, s)
  if uwhy then return unread(task, c, uwhy) end
  if not ok then
    -- a way out that leads toward the enemy or past more fire: not that tile again
    if s.route_bad then s.excluded[s.spot.x .. "," .. s.spot.y] = true end
    local f = plan(task, c, s.label, s)
    if f and f.unread then return unread(task, c, f.unread) end
    if f then
      forget(s)
      task._hazard = nil
      if not fire then return done(task, c, s) end -- out, and no better tile: the job goes on
      return f
    end
    s = task._hazard
    -- the new tile and its way are checked before the first step too
    local ok2, uwhy2 = still_ok(c, s)
    if uwhy2 then return unread(task, c, uwhy2) end
    if not ok2 then
      if s.route_bad then s.excluded[s.spot.x .. "," .. s.spot.y] = true end
      c.walking_state = { walking = false }
      return "hold" -- next tick picks again (bounded by the deadline)
    end
  end
  task._hazard_unread_way = nil

  local before_phase, before_wp = s.walk.phase, s.walk.waypoint
  local r = walk.step(s.walk, c, task.id)
  if r == nil and (s.walk.phase ~= before_phase or s.walk.waypoint ~= before_wp) then
    -- a path arrived, or the walker moved on to a new waypoint, inside this
    -- step, and it has already set the movement toward it: check that
    -- waypoint before the engine moves the body (walking_state applies
    -- after the script's tick, so stopping it here means no step at all)
    local ok3, uwhy3 = still_ok(c, s)
    if uwhy3 then
      c.walking_state = { walking = false }
      return unread(task, c, uwhy3)
    end
    if not ok3 then
      c.walking_state = { walking = false }
      if s.route_bad then s.excluded[s.spot.x .. "," .. s.spot.y] = true end
      return "hold" -- the next tick picks another tile (bounded by the deadline)
    end
  end
  if r == "arrived" then
    local again, awhy = hazards.standing_in(c)
    if awhy then return "hold" end -- unknown: the next tick's check counts it (bounded)
    if not again then return done(task, c, s) end
    local f = plan(task, c, hazards.label(again.name), s)
    if f and f.unread then return unread(task, c, f.unread) end
    if f then
      forget(s)
      task._hazard = nil
      return f
    end
    return "hold"
  elseif type(r) == "table" then
    if not fire then return done(task, c, s) end
    task._hazard = nil
    return failed(string.format("standing in %s at (%.1f, %.1f); couldn't walk out: %s", s.label,
      c.position.x, c.position.y, tostring(r.failed)))
  end
  return "hold"
end

return M
