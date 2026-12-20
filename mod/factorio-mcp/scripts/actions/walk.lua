-- walk_to + reusable pathfinder walker. Other actions embed the walker via
-- M.begin/M.step (plain-data state, storage-safe). Pathfinder results arrive
-- through on_script_path_request_finished → M.on_path_finished (wired in
-- control.lua); storage.path_requests maps request id → task id.
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local free_spot = require("scripts.free_spot")

local M = {}

local WAYPOINT_RADIUS_SQ = 0.25 -- advance to the next waypoint within 0.5 tiles
local STUCK_CHECK_TICKS = 60
local STUCK_EPSILON_SQ = 0.01 -- moved less than 0.1 tiles in a check window = stuck
-- The engine answers every request_path exactly once (a path, no path, or
-- "try again later") via on_script_path_request_finished, however long it
-- takes under load — so the walker waits for that answer instead of timing
-- out, standing still while it waits. Answers can only be lost if our own
-- bookkeeping is (it survives mod updates, see state.lua); the watchdog below
-- is a safety net for that, not a timeout for slow answers.
local WATCHDOG_TICKS = 120 * 60   -- no answer after 2 min: something lost it → ask again
local MAX_REQUESTS = 2            -- …then fail (or walk straight if the goal is close)
local RETRY_DELAY_TICKS = 60      -- pathfinder busy ("try again later") → ask again after 1 s
local MAX_RETRIES = 10
local STRAIGHT_MAX_DIST = 16      -- only a short hop may be walked without a path
-- Progress: sliding along a shore or wall keeps the character moving, so
-- "not moving" alone never fires. Fail (after one re-path) when the walker
-- gets no closer to its current goal for this long, and always by a deadline.
local NO_PROGRESS_TICKS = 6 * 60
local PROGRESS_MIN = 0.5          -- tiles closer than the best so far
local OFF_COURSE_TILES = 3        -- this much farther than the best so far: sliding away (a path leg never recedes)
local SPEED_TILES_PER_TICK = 0.15 -- character running speed
local DEADLINE_FACTOR, DEADLINE_SLACK_TICKS = 4, 30 * 60
local RESULT_TTL_TICKS = 10 * 60 * 60

-- tan(22.5 deg): boundary between cardinal and diagonal octants
local OCTANT_RATIO = 0.41421356

-- Map coordinates: +x east, +y south.
local function direction_toward(from, to)
  local dx, dy = to.x - from.x, to.y - from.y
  local adx, ady = math.abs(dx), math.abs(dy)
  if adx < OCTANT_RATIO * ady then
    return dy >= 0 and defines.direction.south or defines.direction.north
  end
  if ady < OCTANT_RATIO * adx then
    return dx >= 0 and defines.direction.east or defines.direction.west
  end
  if dx >= 0 then
    return dy >= 0 and defines.direction.southeast or defines.direction.northeast
  end
  return dy >= 0 and defines.direction.southwest or defines.direction.northwest
end
M.direction_toward = direction_toward

local function dist_sq(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return dx * dx + dy * dy
end

local function results()
  storage.path_results = storage.path_results or {}
  return storage.path_results
end

-- set below: does the character stand in or against something it must step
-- clear of before a path request can succeed? (#82)
local escape_needed

local function request_path(state, c, task_id)
  -- Every request, also a re-path after getting stuck mid-walk: a start
  -- flush against a building gets "no path", so step clear first.
  if escape_needed and escape_needed(state, c) then
    if state.request_id then storage.path_requests[state.request_id] = nil end
    state.request_id = nil
    state.phase = "escape"
    return
  end
  -- a newer request replaces this walker's pending one: nobody wants that answer
  if state.request_id then storage.path_requests[state.request_id] = nil end
  local id = c.surface.request_path({
    bounding_box = { { -0.2, -0.2 }, { 0.2, 0.2 } },
    collision_mask = prototypes.entity["character"].collision_mask,
    start = c.position,
    goal = state.target,
    force = c.force,
    radius = math.max(state.arrive_within, 0.5),
    can_open_gates = true,
    entity_to_ignore = c,
    path_resolution_modifier = state.learned.coarse and -2 or 0, -- coarse: faster over long distances
    -- the engine's path cache answers repeat trips fast; a re-path after
    -- getting stuck bypasses it to see new obstacles
    pathfind_flags = { cache = not state.no_cache, prefer_straight_paths = true },
  })
  storage.path_requests[id] = { name = companion.context(), task_id = task_id, tick = game.tick }
  state.request_id = id
  state.request_tick = game.tick
  state.requests = (state.requests or 0) + 1
  state.phase = "waiting"
end

-- A path request for something other than the walking character (drive_to
-- asks with the vehicle's size and collision mask). Same bookkeeping as the
-- walker's: the answer lands in path_results under the request id.
function M.request_custom(state, c, spec, task_id)
  if state.request_id then storage.path_requests[state.request_id] = nil end
  local id = c.surface.request_path(spec)
  storage.path_requests[id] = { name = companion.context(), task_id = task_id, tick = game.tick }
  state.request_id = id
  state.request_tick = game.tick
  return id
end

-- The answer to THIS walker's request, if it has arrived (results are kept by
-- request id, so walkers never take or overwrite each other's answers).
local function take_path_result(state)
  local r = results()[state.request_id]
  if r then results()[state.request_id] = nil end
  return r
end

M.take_path_result = take_path_result

-- Retire a custom request whose job ended: a late answer is then dropped
-- instead of being stored for nobody.
function M.forget(state)
  if not (state and state.request_id) then return end
  storage.path_requests[state.request_id] = nil
  results()[state.request_id] = nil
  state.request_id = nil
end

-- Forget answers nobody collected (their walker finished or was cancelled).
local function prune_results()
  local now = game.tick
  for id, r in pairs(results()) do
    if now - (r.tick or 0) > RESULT_TTL_TICKS then results()[id] = nil end
  end
  for id, e in pairs(storage.path_requests) do
    if now - (e.tick or 0) > RESULT_TTL_TICKS then storage.path_requests[id] = nil end
  end
end

-- What a walk learned (see reset). A walk begun before #108 kept these
-- fields on the state itself: they move into `learned` the first time it is
-- needed, before anything reads or resets them; its counts of new starts
-- begin fresh.
local LEGACY_LEARNED = { "coarse", "escapes", "escape_failed", "escaped", "unread", "unread_note" }
local function learned_of(state)
  local learned = state.learned
  if type(learned) ~= "table" then
    learned = {}
    for _, k in ipairs(LEGACY_LEARNED) do
      learned[k] = state[k]
      state[k] = nil
    end
    state.learned = learned
  end
  return learned
end

-- A fresh walk to target: no request, no path, no clocks. `learned` is what
-- the walk found out so far and keeps across a new start after a hold
-- (#108): whether it needs the coarse search, its escapes from buildings
-- (bounded per walk) and the notes about them, its unread checks, and its
-- new starts (closest_start, fruitless, waiting; see restart).
-- in_reach_within: the distance at which the runner itself counts the goal
-- as reached (approach: reach; fight and defend: range - 1), at least
-- arrive_within.
local function reset(state, target, arrive_within, in_reach_within, learned)
  for k in pairs(state) do
    state[k] = nil
  end
  state.learned = learned or {}
  state.target = { x = target.x, y = target.y }
  state.arrive_within = math.max(tonumber(arrive_within) or 1.0, 0.1)
  state.in_reach_within = math.max(tonumber(in_reach_within) or state.arrive_within, state.arrive_within)
  state.phase = "request"
  state.retries = 0
  state.requests = 0
  state.repathed = false
  state.deadline = nil -- set when the character starts moving (waiting for a path doesn't count)
end

-- (Re)initialize a walker. `state` must be a plain table stored on the task;
-- all fields are plain data. The first step() issues the pathfinder request.
-- A runner that keeps a walker in a new place in its task adds that place to
-- WALKER_PLACES below, or the walk won't start over after a hold.
function M.begin(state, c, target, arrive_within, in_reach_within)
  -- Walking tasks take over from driving: hop out first.
  pcall(function()
    if c.driving then c.driving = false end
  end)
  reset(state, target, arrive_within, in_reach_within)
  pcall(function() state.learned.closest_start = math.sqrt(dist_sq(c.position, state.target)) end)
end

-- After a hold in which the step-out guard walked the character out of fire
-- (#108), the walk starts over from where the character stands: a new path
-- request and new clocks (deadline, progress, off-course, stuck), as if it
-- began here; what it learned stays. The old request's answer, still on its
-- way or already in, is never followed: it was planned from somewhere else.
-- Bounded (A.3), per walk: a new start at least PROGRESS_MIN closer to the
-- goal than closest_start (the beginning or the last such start) is progress
-- and clears both counts (nothing else clears them); one within the
-- runner's reach counts nothing;
-- otherwise one after the walk had set off (followed a path or walked
-- straight) since its last start is fruitless, one before that is waiting.
-- One more than MAX_RESTARTS of either fails the walk at its next step.
-- A walk not stepped since its last start (kept aside) counts nothing.
M.MAX_RESTARTS = 8
local function restart(state, c)
  M.forget(state)
  local learned = learned_of(state)
  local stepped, set_off = state.stepped_since_start, state.set_off_since_start
  reset(state, state.target, state.arrive_within, state.in_reach_within, learned)
  if not (stepped and c) then return end
  local d = math.sqrt(dist_sq(c.position, state.target))
  if d <= state.in_reach_within then return end
  if not learned.closest_start or d <= learned.closest_start - PROGRESS_MIN then
    learned.closest_start, learned.fruitless, learned.waiting = d, 0, 0
  elseif set_off then
    learned.fruitless = (learned.fruitless or 0) + 1
  else
    learned.waiting = (learned.waiting or 0) + 1
  end
end

-- Where runners keep their walkers in a task: walk_to (exempt from the
-- step-out guard, listed for the status line), approach.ensure and
-- step_aside, fight (its walk and its retreat), defend_area, follow_player.
-- Only these places are searched, so no client parameter is taken for a
-- walker.
-- `status`: the places the status line looks at for "waiting for a path";
-- fight and defend keep their pursuit walk while they shoot, so theirs would
-- claim a wait that isn't there.
local WALKER_PLACES = { { "_walk", status = true }, { "_approach", "walk", status = true },
  { "_aside", "walk", status = true }, { "_fight", "walk" }, { "_fight", "retreat" }, { "_def", "walk" },
  { "_follow", "walk" } }
local function is_walker(t)
  return type(t) == "table" and type(t.phase) == "string"
end

-- The walkers inside a task, each once, in WALKER_PLACES order; with
-- for_status only those at the status line's places.
function M.each_walker(task, for_status)
  local out, seen = {}, {}
  for _, place in ipairs(WALKER_PLACES) do
    local t = (place.status or not for_status) and task or nil
    for _, key in ipairs(place) do t = type(t) == "table" and t[key] or nil end
    if is_walker(t) and not seen[t] then
      seen[t] = true
      out[#out + 1] = t
    end
  end
  return out
end

-- The step-out guard handed `task` back after walking the character out of
-- fire: every walker in it starts over (restart above). c: the character,
-- or nil without a body (nothing is counted then).
function M.restart_all(task, c)
  for _, w in ipairs(M.each_walker(task)) do
    if type(w.target) == "table" then restart(w, c) end
  end
end

local FRUITLESS_TEXT = "kept stepping out of fire or acid: the walk started over %d times after it had set off, "
  .. "and none of these starts was at least %.1f tiles closer to its goal than its closest earlier start"
local WAITING_TEXT = "kept stepping out of fire or acid: the walk started over %d times, each time before it had set "
  .. "off toward its goal"

-- Advance the walker one tick. Returns nil while moving, "arrived" once within
-- arrive_within of the target, or {failed = "reason"} when it gives up.
local function fail(state, c, reason)
  if state.request_id then storage.path_requests[state.request_id] = nil end
  c.walking_state = { walking = false }
  local learned = state.learned
  if learned.escape_failed then reason = reason .. " (before that: " .. learned.escape_failed .. ")" end
  if learned.unread_note then reason = reason .. " (" .. learned.unread_note .. ")" end
  return { failed = reason }
end

local function near_blocked_goal(state, c, remaining)
  if remaining > 3 then return false end
  local blocked = false
  pcall(function() blocked = not c.surface.can_place_entity({ name = "character", position = state.target }) end)
  return blocked
end

-- No usable path: a short hop may still be walked straight (the goal itself
-- may be blocked, e.g. a rock); a long one first gets a second search at a
-- coarser resolution (the engine gives up on long fine-grained searches),
-- then fails with the reason.
local COARSE_MIN_DIST = 40
local function no_path(state, c, why, task_id, try_coarse)
  local d = math.sqrt(dist_sq(c.position, state.target))
  if try_coarse and d > COARSE_MIN_DIST and not state.learned.coarse then
    state.learned.coarse = true
    state.requests = 0
    request_path(state, c, task_id)
    return nil
  end
  if d <= STRAIGHT_MAX_DIST then
    state.phase = "straight"
    return nil
  end
  return fail(state, c, string.format("%s — (%.1f, %.1f) is %.0f tiles away; water, cliffs or buildings may block "
    .. "every way (an island?). Try a goal on this side, or walk in shorter legs", why, state.target.x, state.target.y, d))
end

-- The solid, static entity a character at `pos` stands in or against, if any
-- (#82). The engine pathfinder finds no path at all from a start that
-- touches a collision box — even flush against a wall, as a straight walk
-- into an obstacle leaves a character (measured on 2.1: one 0.6 tiles from
-- the furnace's edge walked away fine, one flush against it got "no path" for
-- every goal). The same holds inside a box. Only entities whose collision
-- mask meets the character's count; an unreadable mask counts as solid (fail
-- safe: the walker then just steps away first). Things that move (units,
-- vehicles, trains, characters) never count: they walk off by themselves, and
-- a fight must not make the character step aside. nil when the check can't
-- run at all (the walk then goes on as before, with the pathfinder's answer).
local CHAR_HALF = 0.2 + 0.05 -- the character's box plus a margin: contact counts
-- things that move by themselves never count
local MOVES = { character = true, unit = true, ["spider-leg"] = true,
  ["combat-robot"] = true, ["construction-robot"] = true, ["logistic-robot"] = true }
-- vehicles and trains count while they stand (agents end up flush against
-- parked wagons at stations); an unreadable speed counts as standing
local VEHICLES = { car = true, ["spider-vehicle"] = true, locomotive = true, ["cargo-wagon"] = true,
  ["fluid-wagon"] = true, ["artillery-wagon"] = true }
local function moving(e)
  if not VEHICLES[e.type] then return false end
  local ok, v = pcall(function() return e.speed end)
  return ok and type(v) == "number" and v ~= 0
end

local function box_meets(bb, pos, half)
  return bb.left_top.x < pos.x + half and bb.right_bottom.x > pos.x - half
    and bb.left_top.y < pos.y + half and bb.right_bottom.y > pos.y - half
end

-- Returns the entity, nil when nothing is there, or UNKNOWN when the scan
-- itself can't run (then the spot is neither free nor known to be blocked).
local UNKNOWN = "unknown"
local function solid_at(c, pos, ignore, half)
  half = half or CHAR_HALF
  local found
  local ok = pcall(function()
    local mine = prototypes.entity["character"].collision_mask.layers
    local r = CHAR_HALF + 0.05
    local list = c.surface.find_entities_filtered({ area = { { pos.x - r, pos.y - r }, { pos.x + r, pos.y + r } } })
    for _, e in ipairs(list) do
      if e.valid and e ~= c and e ~= ignore and not MOVES[e.type] and not moving(e) then
        local layers, bb
        pcall(function() layers = e.prototype.collision_mask.layers end)
        pcall(function() bb = e.bounding_box end)
        local solid = type(layers) ~= "table"
        if not solid then
          for layer in pairs(layers) do
            if mine[layer] then solid = true break end
          end
        end
        if solid and (not bb or box_meets(bb, pos, half)) then found = e return end
      end
    end
  end)
  if not ok then return UNKNOWN end
  return found
end

-- the entity a character at pos stands in or against (nil when none or
-- unknown); entities are userdata in the game, so no type() test here
local function blocker_at(c, pos)
  local e = solid_at(c, pos)
  if e == nil or e == UNKNOWN then return nil end
  return e
end

local ESCAPE_SEARCH_TILES = 8

-- A spot to step to: free, and with a gap to every solid thing (the
-- character's own flush position "fits", but is no way out). Beside the
-- trapping entity's box first, else the nearest such spot around.
local function escape_spot(c, e)
  local function clear(p) return solid_at(c, p) == nil end -- UNKNOWN is not clear
  local spot
  pcall(function()
    local bb = e.bounding_box
    spot = free_spot.outside(c.surface, { { bb.left_top.x, bb.left_top.y }, { bb.right_bottom.x, bb.right_bottom.y } },
      c.position, clear)
  end)
  if not spot then
    -- farther out, ring by ring: the nearest free position is often the
    -- flush one itself, which clear() turns down (at most 8 x 12 probes)
    local p = c.position
    for r = 1, ESCAPE_SEARCH_TILES do
      for k = 0, 11 do
        local a = k * math.pi / 6
        local free
        pcall(function()
          free = c.surface.find_non_colliding_position("character",
            { x = p.x + r * math.cos(a), y = p.y + r * math.sin(a) }, 0.5, 0.25)
        end)
        if free and clear(free) then return free end
      end
    end
  end
  return spot
end

local ESCAPE_ARRIVE_SQ = 0.25 * 0.25
local give_up
local MAX_ESCAPES = 3 -- per walk; after that the pathfinder's answer stands

local MAX_UNREAD_TICKS = 3 -- an unreadable start check is tried this often, then the walk goes on
local UNREAD_NOTE = "the check whether I stood against something couldn't be read"
local OVERLAP_HALF = 0.2 - 0.01 -- really inside a box, not merely against it

escape_needed = function(state, c)
  if (state.learned.escapes or 0) >= MAX_ESCAPES then return false end
  local e = solid_at(c, c.position)
  if e == UNKNOWN then return (state.learned.unread or 0) < MAX_UNREAD_TICKS end
  return e ~= nil
end

-- What to call a blocker in a detail: by name and position only when the
-- force may perceive it (the same rule as every scan).
local function describe(c, e)
  local ok, list = pcall(vision.filter_perceivable, { e }, c.surface, c.force)
  if ok and type(list) == "table" and list[1] ~= nil then
    return string.format("the %s at (%.1f, %.1f)", tostring(e.name), e.position.x, e.position.y)
  end
  return "something solid"
end


-- An escape that didn't work: the request goes out from where the character
-- stands (as after MAX_ESCAPES), and the walk goes on with the usual no-path
-- handling (coarse search, short straight hop). It only fails where it
-- would have failed anyway; that failure then names the escape.
give_up = function(state, c, why)
  state.escape = nil
  state.learned.escapes = MAX_ESCAPES
  state.learned.escape_failed = why
  c.walking_state = { walking = false }
  state.phase = "request"
  return nil
end

local function body_id(c)
  local id
  pcall(function() id = c.unit_number end)
  return id
end

-- Before a path request: a character in or against a building walks
-- straight to the nearest spot beside it with a gap. Walking only: held
-- (the engine doesn't let a character walk out of an overlap) or without a
-- spot, it gives up the escape and the request goes out from where it
-- stands. Returns nil to go on with the path request, or "walking" while
-- stepping clear.
local function escape(state, c)
  -- a new body (death and respawn) never follows the old body's escape
  if state.escape and state.escape.body ~= body_id(c) then state.escape = nil end
  if not state.escape then
    local e = solid_at(c, c.position)
    if e == UNKNOWN then
      state.learned.unread = (state.learned.unread or 0) + 1
      if state.learned.unread < MAX_UNREAD_TICKS then
        c.walking_state = { walking = false }
        return "walking" -- stand and look again next tick
      end
      state.learned.unread_note = UNREAD_NOTE
      e = nil
    end
    if not e then
      state.phase = "request"
      return nil
    end
    state.learned.escapes = (state.learned.escapes or 0) + 1
    local what = describe(c, e)
    local spot = escape_spot(c, e)
    if not spot then
      return give_up(state, c, string.format("I was stuck against %s and found no free spot near it to step to", what))
    end
    local d = math.sqrt(dist_sq(c.position, spot))
    state.escape = { spot = { x = spot.x, y = spot.y }, what = what, blocker = e, body = body_id(c),
      until_tick = game.tick + math.ceil(2 * d / SPEED_TILES_PER_TICK) + 60 }
  end
  local s = state.escape
  local gone = not (s.blocker and s.blocker.valid) -- taken down meanwhile
  if gone and solid_at(c, c.position) == nil then
    state.learned.escaped = string.format("%s I was stuck against was taken down meanwhile", s.what)
  elseif dist_sq(c.position, s.spot) <= ESCAPE_ARRIVE_SQ then
    -- there, give or take the last step: anything still touching is for the
    -- next check before the request (bounded by MAX_ESCAPES)
    state.learned.escaped = string.format("first stepped away from %s I was stuck against", s.what)
  elseif game.tick < s.until_tick then
    c.walking_state = { walking = true, direction = direction_toward(c.position, s.spot) }
    return "walking"
  else
    return give_up(state, c, string.format("I was stuck against %s and couldn't walk clear of it to (%.1f, %.1f)",
      s.what, s.spot.x, s.spot.y))
  end
  state.escape = nil
  c.walking_state = { walking = false }
  state.phase = "request"
  return nil
end

function M.step(state, c, task_id)
  local pos = c.position
  learned_of(state)
  state.stepped_since_start = true
  if game.tick % 3600 == 0 then prune_results() end

  if dist_sq(pos, state.target) <= state.arrive_within * state.arrive_within then
    -- a start inside a building steps clear first, even with the goal this close
    if not state.inside_checked and state.phase ~= "escape" then
      -- every non-moving solid entity is checked for a real overlap (not
      -- just the first one touching), whatever order the scan returns
      local e = solid_at(c, pos, nil, OVERLAP_HALF)
      if e == UNKNOWN and (state.learned.unread or 0) + 1 < MAX_UNREAD_TICKS then
        state.learned.unread = (state.learned.unread or 0) + 1
        c.walking_state = { walking = false }
        return nil -- look again next tick
      end
      state.inside_checked = true
      if e == UNKNOWN then
        state.learned.unread = (state.learned.unread or 0) + 1
        state.learned.unread_note = UNREAD_NOTE
      elseif e and (state.learned.escapes or 0) < MAX_ESCAPES then
        state.phase = "escape"
      end
    end
    if state.phase ~= "escape" then
      c.walking_state = { walking = false }
      return "arrived"
    end
  end
  local learned = state.learned
  if (learned.fruitless or 0) > M.MAX_RESTARTS then
    return fail(state, c, string.format(FRUITLESS_TEXT, learned.fruitless, PROGRESS_MIN))
  elseif (learned.waiting or 0) > M.MAX_RESTARTS then
    return fail(state, c, string.format(WAITING_TEXT, learned.waiting))
  end
  if state.deadline and game.tick > state.deadline then
    local remaining = math.sqrt(dist_sq(pos, state.target))
    state.deadline = nil
    if near_blocked_goal(state, c, remaining) then
      state.blocked_goal = true
      c.walking_state = { walking = false }
      return "arrived"
    end
    return fail(state, c, string.format("gave up after walking %.0f s, at (%.1f, %.1f), still %.1f tiles from the "
      .. "target — the way there is blocked or much longer than expected",
      (game.tick - (state.moving_since or game.tick)) / 60, pos.x, pos.y, remaining))
  end

  if state.phase == "request" then
    request_path(state, c, task_id) -- or turns to "escape" first
  end
  if state.phase == "escape" then
    local r = escape(state, c)
    if r == "walking" then return nil end
    if r then return r end
    if dist_sq(c.position, state.target) <= state.arrive_within * state.arrive_within then
      c.walking_state = { walking = false }
      return "arrived"
    end
    request_path(state, c, task_id)
    if state.phase == "escape" then -- still against something: next tick
      c.walking_state = { walking = false }
      return nil
    end
  end

  if state.phase == "waiting" then
    local result = take_path_result(state)
    if result then
      if result.try_again_later then
        state.retries = state.retries + 1
        if state.retries > MAX_RETRIES then
          local r = no_path(state, c, "the pathfinder stayed busy", task_id)
          if r then return r end
        else
          state.phase = "retry_wait"
          state.retry_at = game.tick + RETRY_DELAY_TICKS
        end
      elseif not result.path or #result.path == 0 then
        local r = no_path(state, c, "the pathfinder found no path", task_id, true)
        if r then return r end
      else
        -- Sanity check before following it: a path must start where we are
        -- and end at the goal (a wrong answer once walked a character to a
        -- far corner of the map).
        local path = result.path
        local first, last = path[1], path[#path]
        local ok_start = dist_sq(first, c.position) <= 4 * 4
        local ok_end = dist_sq(last, state.target) <= (state.arrive_within + 3) ^ 2
        if not (ok_start and ok_end) then
          log(string.format("[factorio-mcp] path %s rejected: starts %.1f tiles from the character, ends %.1f from the goal",
            tostring(state.request_id), math.sqrt(dist_sq(first, c.position)), math.sqrt(dist_sq(last, state.target))))
          if state.requests < MAX_REQUESTS then
            request_path(state, c, task_id)
          else
            local r = no_path(state, c, "the pathfinder's path didn't lead to the goal", task_id)
            if r then return r end
          end
        else
          state.path = path
          state.waypoint = 1
          state.phase = "following"
          state.best, state.best_tick = nil, nil
        end
      end
    elseif game.tick - state.request_tick > WATCHDOG_TICKS then
      if state.requests < MAX_REQUESTS then
        log(string.format("[factorio-mcp] path request %s got no answer in %d s; asking again",
          tostring(state.request_id), WATCHDOG_TICKS / 60))
        request_path(state, c, task_id)
      else
        local r = no_path(state, c, "the pathfinder didn't answer", task_id)
        if r then return r end
      end
    end
    if state.phase == "waiting" then
      c.walking_state = { walking = false }
      return nil
    end
  end

  -- a re-request (bad path, coarse retry) that turned into an escape first
  if state.phase == "escape" then
    c.walking_state = { walking = false }
    return nil
  end

  if state.phase == "retry_wait" then
    if game.tick >= state.retry_at then
      request_path(state, c, task_id)
    end
    c.walking_state = { walking = false }
    return nil
  end

  -- following/straight: the walk has set off (for counting new starts)
  state.set_off_since_start = true
  -- following/straight: a deadline for the walk, from the distance left
  if not state.deadline then
    local d0 = math.sqrt(dist_sq(pos, state.target))
    state.moving_since = game.tick
    state.deadline = game.tick + math.floor(DEADLINE_FACTOR * d0 / SPEED_TILES_PER_TICK) + DEADLINE_SLACK_TICKS
  end

  -- following/straight: pick this tick's goal
  local goal
  if state.phase == "following" then
    local path = state.path
    while state.waypoint <= #path and dist_sq(pos, path[state.waypoint]) <= WAYPOINT_RADIUS_SQ do
      state.waypoint = state.waypoint + 1
      state.best, state.best_tick = nil, nil -- a new waypoint: progress starts over
    end
    if state.waypoint > #path then
      state.phase = "straight" -- path spent; close the last stretch directly
      goal = state.target
      state.best, state.best_tick = nil, nil
    else
      goal = path[state.waypoint]
    end
  else
    goal = state.target
  end

  -- Progress towards the current goal (waypoint or target). Sliding along an
  -- obstacle keeps moving but gets no closer; standing still is caught sooner.
  local d = math.sqrt(dist_sq(pos, goal))
  if not state.best or d < state.best - PROGRESS_MIN then
    state.best, state.best_tick = d, game.tick
  end
  local stuck_still = false
  if not state.last_check_tick then
    state.last_check_tick = game.tick
    state.last_pos = { x = pos.x, y = pos.y }
  elseif game.tick - state.last_check_tick >= STUCK_CHECK_TICKS then
    stuck_still = dist_sq(pos, state.last_pos) < STUCK_EPSILON_SQ
    state.last_check_tick = game.tick
    state.last_pos = { x = pos.x, y = pos.y }
  end
  local off_course = d > state.best + OFF_COURSE_TILES
  local no_progress = off_course or game.tick - state.best_tick >= NO_PROGRESS_TICKS
  if stuck_still or no_progress then
    local remaining = math.sqrt(dist_sq(pos, state.target))
    -- The goal itself may be an obstacle (a rock, a building): standing
    -- right next to it is as close as anyone can get.
    if near_blocked_goal(state, c, remaining) then
      state.blocked_goal = true
      c.walking_state = { walking = false }
      return "arrived"
    end
    if not state.repathed then
      state.repathed = true
      state.no_cache = true
      state.path = nil
      state.deadline = nil
      state.best, state.best_tick = nil, nil
      state.last_check_tick, state.last_pos = nil, nil
      state.requests = 0
      request_path(state, c, task_id)
      c.walking_state = { walking = false }
      return nil
    end
    return fail(state, c, string.format(
      "got stuck at (%.1f, %.1f), still %.1f tiles from the target (%s) — water, cliffs or buildings may be in the way",
      pos.x, pos.y, remaining, stuck_still and "not moving" or "moving but getting no closer"))
  end

  -- walking_state only lasts one tick, so it must be re-set every tick
  c.walking_state = { walking = true, direction = direction_toward(pos, goal) }
  return nil
end

-- Raise the engine pathfinder's per-tick budget (mod setting, 1 = vanilla):
-- by default it expands 1000 nodes per tick for everyone together, so several
-- agents asking for long paths at once queue for seconds. Called on init,
-- configuration changes and when the setting changes.
function M.apply_pathfinder_budget()
  local m = 4
  pcall(function() m = settings.global["factorio-mcp-pathfinder-budget"].value end)
  pcall(function()
    local pf = game.map_settings.path_finder
    pf.max_steps_worked_per_tick = 1000 * m
    pf.max_work_done_per_tick = 8000 * m
  end)
end

-- Wired in control.lua to defines.events.on_script_path_request_finished.
function M.on_path_finished(event)
  local entry = storage.path_requests[event.id]
  if not entry then return end -- not ours, or the walker moved on
  storage.path_requests[event.id] = nil
  local waypoints
  if event.path then
    waypoints = {}
    for i, wp in ipairs(event.path) do
      waypoints[i] = { x = wp.position.x, y = wp.position.y }
    end
  end
  results()[event.id] = { path = waypoints, try_again_later = event.try_again_later or false, tick = game.tick }
end

-- walk_to task runner
function M.start(task)
  local c = companion.require_companion()
  local t = task.target
  if type(t) ~= "table" or type(t.x) ~= "number" or type(t.y) ~= "number" then
    error("walk_to requires target = {x, y}")
  end
  vision.check_walk_goal(c, t)
  task.arrive_within = tonumber(task.arrive_within) or 1.0
  task._walk = {}
  M.begin(task._walk, c, t, task.arrive_within)
end

function M.tick(task)
  local c = companion.get()
  if not c then
    return { status = "failed", detail = "the companion character is gone" }
  end
  local r = M.step(task._walk, c, task.id)
  if r == "arrived" then
    local w = learned_of(task._walk)
    local note = (w.escaped and (" — " .. w.escaped) or "") .. (w.unread_note and (" — note: " .. w.unread_note) or "")
    if task._walk.blocked_goal then
      return { status = "done", detail = string.format(
        "arrived at (%.1f, %.1f), next to the goal — (%.1f, %.1f) itself is blocked (a rock, building or water)%s",
        c.position.x, c.position.y, task.target.x, task.target.y, note) }
    end
    return { status = "done", detail = string.format("arrived at (%.1f, %.1f)%s", c.position.x, c.position.y, note) }
  elseif type(r) == "table" then
    return { status = "failed", detail = r.failed }
  end
  return nil
end

return M
