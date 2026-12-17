-- Offline tests for ground fire (#96): spitter acid and flames are prototype
-- type "fire". A character perceives them (scripts/hazards.lua, get_state),
-- the damage event names them as the cause (events.on_entity_damaged, one
-- throttle per cause), and a job steps out of them before its runner acts
-- (scripts/actions/step_out.lua, wired into tasks.lua).
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end
local function has(s, sub) return type(s) == "string" and string.find(s, sub, 1, true) ~= nil end

local pf, ef, nf = { name = "player" }, { name = "enemy" }, { name = "neutral" }
_G.game = { tick = 1000, forces = { player = pf, enemy = ef, neutral = nf } }
_G.defines = { shooting = { not_shooting = 0 }, direction = { north = 0, east = 4, south = 8, west = 12 } }
_G.storage = {}

-- ---------------------------------------------------------------- world
-- Entities with a position, force, type and (optionally) a bounding box.
-- Fog: positions for which `fogged(pos)` is true are not visible to the
-- force; `unknown(pos)` marks ground the force has never explored; `water`
-- marks tiles a character can't stand on.
local world = {}
local fogged = function() return false end
local unknown = function() return false end
local water = function() return false end
local scan_breaks = false
local enemy_scan_breaks = false
local perceive_breaks = false

local function in_types(t, want)
  if not want then return true end
  if type(want) == "table" then
    for _, w in ipairs(want) do if w == t then return true end end
    return false
  end
  return t == want
end

local function force_of(f)
  if type(f) == "string" then return game.forces[f] end
  return f
end

local function box_of(e)
  if e.bounding_box then return e.bounding_box end
  local h = e.half or 0
  return { left_top = { x = e.position.x - h, y = e.position.y - h },
    right_bottom = { x = e.position.x + h, y = e.position.y + h } }
end

local surface = { index = 1, name = "nauvis" }
surface.find_entities_filtered = function(f)
  if scan_breaks then error("scan broke") end
  if enemy_scan_breaks and (f.force == "enemy" or f.force == ef) then error("enemy scan broke") end
  local out = {}
  for _, e in ipairs(world) do
    local ok = e.valid
    if ok and f.position then
      local bb = box_of(e)
      -- the engine matches a radius search against the entity's box
      local nx = math.max(bb.left_top.x, math.min(f.position.x, bb.right_bottom.x))
      local ny = math.max(bb.left_top.y, math.min(f.position.y, bb.right_bottom.y))
      ok = (nx - f.position.x) ^ 2 + (ny - f.position.y) ^ 2 <= f.radius * f.radius
    end
    if ok and f.area then
      local bb = box_of(e)
      ok = bb.left_top.x <= f.area[2][1] and bb.right_bottom.x >= f.area[1][1]
        and bb.left_top.y <= f.area[2][2] and bb.right_bottom.y >= f.area[1][2]
    end
    if ok and f.force then ok = e.force == force_of(f.force) end
    if ok then ok = in_types(e.type, f.type) end
    if ok then out[#out + 1] = e end
  end
  return out
end
-- a character fits unless the tile is water or a solid entity covers it;
-- like the game, a character body (also the one asking) is in the way too
surface.can_place_entity = function(spec)
  local p = spec.position
  if water(p) then return false end
  for _, e in ipairs(world) do
    if e.valid and e.type == "character" and math.abs(e.position.x - p.x) < 0.4 and math.abs(e.position.y - p.y) < 0.4 then
      return false
    end
  end
  for _, e in ipairs(world) do
    if e.valid and e.solid then
      local bb = box_of(e)
      if p.x + 0.2 > bb.left_top.x and p.x - 0.2 < bb.right_bottom.x
        and p.y + 0.2 > bb.left_top.y and p.y - 0.2 < bb.right_bottom.y then return false end
    end
  end
  return true
end

local next_un = 100
local function ent(o)
  next_un = next_un + 1
  o.valid = true
  o.force = o.force or pf
  o.type = o.type or o.name
  o.unit_number = o.unit_number or next_un
  o.surface = surface
  world[#world + 1] = o
  return o
end

local function acid(x, y, o)
  o = o or {}
  return ent({ name = o.name or "acid-splash-fire-spitter-small", type = "fire", force = o.force or ef,
    position = { x = x, y = y }, half = 0.5 })
end

local c
local function reset(x, y)
  world = {}
  fogged = function() return false end
  unknown = function() return false end
  water = function() return false end
  scan_breaks = false
  enemy_scan_breaks = false
  perceive_breaks = false
  walk_via = nil
  walk_defer = false
  walk_delivered = nil
  storage.events = { list = {}, next_id = 1 }
  storage.hazard_hits = nil
  c = { valid = true, name = "character", type = "character", force = pf, surface = surface,
    position = { x = x or 0.5, y = y or 0.5 }, reach_distance = 10, health = 200, max_health = 250,
    unit_number = 1, char_name = "Tim" }
  world[#world + 1] = c
  return c
end
reset()

-- ---------------------------------------------------------------- module stubs
package.loaded["scripts.companion"] = {
  DEFAULT = "Tim",
  set_context = function() end,
  context = function() return "Tim" end,
  require_companion = function() return c end,
  get = function() return c end,
  name_of = function(e) return e.char_name end,
}
-- vision models the rules under test: other forces' entities need VISIBLE
-- (not fogged), ours and neutral need KNOWN (explored ground)
package.loaded["scripts.vision"] = {
  is_known = function(_, _, pos) return not unknown(pos) end,
  is_visible = function(_, _, pos) return not fogged(pos) end,
  filter_known = function(list)
    local out = {}
    for _, e in ipairs(list) do if e.valid and not unknown(e.position) then out[#out + 1] = e end end
    return out
  end,
  filter_visible = function(list)
    local out = {}
    for _, e in ipairs(list) do if e.valid and not fogged(e.position) then out[#out + 1] = e end end
    return out
  end,
  filter_perceivable = function(list, _, force)
    if perceive_breaks then error("perception broke") end
    local out = {}
    for _, e in ipairs(list) do
      if e.valid and not unknown(e.position) then
        local other = e.force ~= force and e.force.name ~= "neutral"
        if not other or not fogged(e.position) then out[#out + 1] = e end
      end
    end
    return out
  end,
}

-- The walker: walks straight at running speed (0.15 tiles a tick) unless
-- `walk_blocked`; also the walk_to runner.
local walk_blocked = false
walk_via = nil
local function dist2(a, b) return (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 end
local walk_targets = {}
-- Like the game: step() only sets walking_state; the engine moves the body
-- after the script's tick (see run), so a later walking_state = {walking =
-- false} in the same tick stops it. With `walk_defer`, the path of a
-- `walk_via` route arrives inside a later step() (waiting -> following), and
-- that same call already sets the movement, as walk.lua does.
walk_defer = false
walk_delivered = nil
local walk_stub = {
  begin = function(state, _, target, arrive)
    for k in pairs(state) do state[k] = nil end
    state.target = { x = target.x, y = target.y }
    state.arrive = arrive
    walk_targets[#walk_targets + 1] = state.target
    -- a route like the pathfinder's: `walk_via` waypoints (used once), then the target
    if walk_via then
      local path = {}
      for _, w in ipairs(walk_via) do path[#path + 1] = { x = w.x, y = w.y } end
      path[#path + 1] = { x = target.x, y = target.y }
      if walk_defer then
        state.pending, state.phase = path, "waiting"
      else
        state.path, state.waypoint, state.phase = path, 1, "following"
      end
      walk_via = nil
    else
      state.phase = "straight"
    end
  end,
  step = function(state, ch)
    if state.phase == "waiting" then
      -- the pathfinder's answer arrives now
      state.path, state.waypoint, state.phase, state.pending = state.pending, 1, "following", nil
      walk_delivered = { tick = game.tick, from = { x = ch.position.x, y = ch.position.y } }
    end
    local goal = state.target
    if state.phase == "following" then
      while state.path[state.waypoint] and dist2(ch.position, state.path[state.waypoint]) <= 0.04 do
        state.waypoint = state.waypoint + 1
      end
      if state.path[state.waypoint] then goal = state.path[state.waypoint] else state.phase = "straight" end
    end
    if dist2(ch.position, state.target) <= state.arrive * state.arrive then
      ch.walking_state = { walking = false }
      return "arrived"
    end
    if walk_blocked or dist2(ch.position, goal) == 0 then
      ch.walking_state = { walking = false }
      return nil
    end
    ch.walking_state = { walking = true, toward = { x = goal.x, y = goal.y } }
    return nil
  end,
}
-- the engine's part of a tick: a walking character moves 0.15 tiles
local function engine_tick()
  local ws = c.walking_state
  if ws and ws.walking and ws.toward then
    local dx, dy = ws.toward.x - c.position.x, ws.toward.y - c.position.y
    local d = math.sqrt(dx * dx + dy * dy)
    if d > 0 then
      local st = math.min(0.15, d)
      c.position = { x = c.position.x + dx / d * st, y = c.position.y + dy / d * st }
    end
  end
  c.walking_state = { walking = false } -- lasts one tick
end
-- every runner counts its ticks; the job is done after `need` ticks
local ticked = {}
local function runner_tick(t)
  ticked[t.id] = (ticked[t.id] or 0) + 1
  if ticked[t.id] >= (t.need or 1) then return { status = "done", detail = "did it" } end
  return nil
end
local runner = { start = function() end, tick = runner_tick }
walk_stub.start, walk_stub.tick = runner.start, runner.tick
runner.place, runner.rotate, runner.set_recipe, runner.set_splitter = runner, runner, runner, runner
runner.insert, runner.extract = runner, runner
runner.set_chest_limit, runner.set_logistic_request, runner.set_inserter_filter, runner.set_train_stop =
  runner, runner, runner, runner
package.loaded["scripts.actions.walk"] = walk_stub
package.loaded["scripts.belts"] = { measure = runner }
for _, m in ipairs({ "follow", "mine", "build", "craft", "transfer", "distribute", "refuel", "drive", "build_plan",
  "deconstruct", "fight", "configure", "defend", "build_blueprint", "wait_until", "say", "pickup", "repair",
  "vehicle_service" }) do
  package.loaded["scripts.actions." .. m] = runner
end

local hazards = require("scripts.hazards")
local events = require("scripts.events")
storage.tasks = { next_id = 1, records = {}, by_companion = {}, failed_chains = {} }
local tasks = require("scripts.tasks")

local function run(n)
  for _ = 1, n do
    game.tick = game.tick + 1
    tasks.on_tick()
    engine_tick()
  end
end
local function status_of(id)
  local rec = storage.tasks.records[id]
  return rec and rec.status or "pending", rec and rec.detail
end
local function event_texts(kind)
  local out = {}
  for _, e in ipairs(storage.events.list) do if e.kind == kind then out[#out + 1] = e.text end end
  return out
end
local function dist(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) end
local function in_any_fire(pos)
  for _, e in ipairs(world) do
    if e.valid and e.type == "fire" and dist(e.position, pos) <= 1.5 then return true end
  end
  return false
end

-- ================================================================ 1. perception
do
  reset(0.5, 0.5)
  acid(0.5, 0.5)                                   -- under the character, visible
  acid(3.5, 0.5, { name = "acid-splash-fire-worm-medium" })
  local hidden = acid(-4.5, 0.5)                   -- in fog
  ent({ name = "fire-flame", type = "fire", force = pf, position = { x = 0.5, y = 6.5 }, half = 0.5 })
  acid(0.5, 30.5)                                  -- out of the 8-tile scan
  fogged = function(p) return p.x == hidden.position.x and p.y == hidden.position.y end
  local hz = hazards.scan(c)
  check(hz.standing_in and hz.standing_in.label == "spitter acid", "scan: standing in spitter acid")
  check(hz.count == 3, "scan: three fires within 8 tiles (fogged puddle and far one left out), got " .. tostring(hz.count))
  local names = {}
  for _, f in ipairs(hz.fires) do names[f.name] = true end
  check(not names["acid-splash-fire-spitter-small"] or hz.fires[1].distance == 0,
    "scan: nearest first")
  check(names["fire-flame"], "scan: own-force flames are listed (always known)")
  check(names["acid-splash-fire-worm-medium"], "scan: worm acid is listed")
  local seen_hidden = false
  for _, f in ipairs(hz.fires) do if f.x == -4.5 then seen_hidden = true end end
  check(not seen_hidden, "scan: a puddle in fog is not shown")
  check(hz.radius == 8, "scan: radius 8 reported")
  check(hazards.label("acid-splash-fire-spitter-big") == "spitter acid" and hazards.label("fire-flame") == "fire"
    and hazards.label("acid-splash-fire-worm-small") == "worm acid", "label: spitter acid, worm acid, fire")
end

do
  reset(0.5, 0.5)
  acid(4.5, 0.5)
  local hz = hazards.scan(c)
  check(hz.standing_in == nil and hz.count == 1 and hz.nearest_distance == 4, "scan: nearby puddle, not standing in it")
  reset(0.5, 0.5)
  local hz2 = hazards.scan(c)
  check(hz2.count == 0 and hz2.standing_in == nil, "scan: nothing around")
  scan_breaks = true
  local hz3 = hazards.scan(c)
  check(hz3.unreadable ~= nil, "scan: an unreadable scan says so (not 'no fire')")
  scan_breaks = false
end

do -- a fogged puddle right under the character isn't perceived either (vision rule in every branch)
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  fogged = function() return true end
  local hz = hazards.scan(c)
  check(hz.standing_in == nil and hz.count == 0, "scan: fogged puddle under the character is not shown")
end

do -- get_state carries the hazards; a puddle is no enemy
  package.loaded["scripts.equipment"] = { summary = function() return nil end }
  package.loaded["scripts.items"] = { inventory_map = function() return {} end }
  package.loaded["scripts.power_watch"] = { active = function() return {} end }
  local v = package.loaded["scripts.vision"]
  v.explored_count = function() return 1 end
  package.loaded["scripts.companion"].names = function() return { "Tim" } end
  game.connected_players = {}
  defines.entity_status = {}
  pf.get_item_production_statistics = function() return { input_counts = {}, output_counts = {} } end
  local perceive = require("scripts.perceive")
  reset(0.5, 0.5)
  c.get_main_inventory = function() return {} end
  acid(0.5, 0.5)
  local hidden = acid(-3.5, 0.5)
  fogged = function(p) return p.x == hidden.position.x end
  local st = perceive.get_state({ radius = 40 })
  check(st.hazards and st.hazards.standing_in and st.hazards.standing_in.label == "spitter acid"
    and st.hazards.count == 1, "get_state: hazards with standing_in, fogged puddle left out")
  check(st.enemies.nearest_distance == nil, "get_state: a puddle doesn't count as an enemy")
  reset(0.5, 0.5)
  c.get_main_inventory = function() return {} end
  st = perceive.get_state({ radius = 40 })
  check(st.hazards == nil, "get_state: no hazards field without fire")
  -- felt, with no puddle in the scan at all: still reported
  hazards.record_hit(c, "acid-splash-fire-spitter-small")
  st = perceive.get_state({ radius = 40 })
  check(st.hazards and st.hazards.standing_in and st.hazards.standing_in.felt and st.hazards.count == 0,
    "get_state: a felt hit is reported even with no puddle in the scan")
end

-- ================================================================ 2. damage events
local function damage(kind, o)
  o = o or {}
  events.on_entity_damaged({ entity = c, damage_type = kind and { name = kind } or nil, cause = o.cause,
    source = o.source })
end

do
  reset(0.5, 0.5)
  local puddle = acid(0.5, 0.5)
  damage("acid", { source = puddle })
  local t = event_texts("attacked")
  check(#t == 1 and has(t[1], "Tim is taking acid damage from the ground (spitter acid)"),
    "event: acid from a puddle names the ground ('" .. tostring(t[1]) .. "')")
  check(has(t[1], "health 200/250"), "event: health still reported")
  damage("acid", { source = puddle })
  check(#event_texts("attacked") == 1, "event: two acid ticks within 5 s make one event")
  game.tick = game.tick + 301
  damage("acid", { source = puddle })
  check(#event_texts("attacked") == 2, "event: the next window reports again")
end

do -- an earlier melee event doesn't swallow acid
  reset(0.5, 0.5)
  local biter = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 1.5, y = 0.5 } })
  damage("physical", { cause = biter })
  local puddle = acid(0.5, 0.5)
  damage("acid", { source = puddle, cause = nil })
  local t = event_texts("attacked")
  check(#t == 2, "event: acid after melee within 5 s is still reported (per-cause throttle)")
  check(has(t[1], "Tim is being attacked") and has(t[1], "physical damage from small-biter"),
    "event: melee names the attacker ('" .. tostring(t[1]) .. "')")
  check(has(t[2], "acid damage from the ground"), "event: second event is the acid")
  damage("physical", { cause = biter })
  check(#event_texts("attacked") == 2, "event: melee again within 5 s stays throttled")
end

do -- acid without a readable source, while standing in a puddle: the ground
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  damage("acid")
  local t = event_texts("attacked")
  check(#t == 1 and has(t[1], "from the ground (spitter acid)"), "event: standing in acid explains acid damage")
end

do -- nothing readable: unknown cause, never 'no danger'
  reset(0.5, 0.5)
  events.on_entity_damaged({ entity = c })
  local t = event_texts("attacked")
  check(#t == 1 and has(t[1], "unknown cause") and has(t[1], "Tim is being attacked"),
    "event: unreadable cause says 'unknown cause' ('" .. tostring(t[1]) .. "')")
end

do -- an attacker in fog is not named
  reset(0.5, 0.5)
  local worm = ent({ name = "behemoth-worm-turret", type = "turret", force = ef, position = { x = 40.5, y = 0.5 } })
  fogged = function(p) return p.x > 30 end
  damage("acid", { cause = worm })
  local t = event_texts("attacked")
  check(#t == 1 and not has(t[1], "behemoth-worm") and has(t[1], "something out of sight"),
    "event: an attacker in fog is not named ('" .. tostring(t[1]) .. "')")
end

do -- the per-cause throttle lives under its own key: 0.4.x reads last_attack_tick_by as numbers
  reset(0.5, 0.5)
  storage.events.last_attack_tick_by = { Tim = game.tick - 1000 }
  damage("physical")
  check(#event_texts("attacked") == 1, "event: an old throttle entry doesn't break the handler")
  check(type(storage.events.last_attack_tick_by.Tim) == "number",
    "event: the old key keeps numbers (a downgrade to 0.4.x doesn't crash)")
  reset(0.5, 0.5)
  damage("physical")
  local old = storage.events.last_attack_tick_by
  local ok_old = old == nil
  if old then
    ok_old = true
    for _, v in pairs(old) do if type(v) ~= "number" then ok_old = false end end
  end
  check(ok_old, "event: no table is ever written under the old key")
end

do -- source nil, cause a fire: still the ground (ipairs stopped at the nil)
  reset(0.5, 0.5)
  local puddle = acid(3.5, 0.5)
  events.on_entity_damaged({ entity = c, damage_type = { name = "acid" }, source = nil, cause = puddle })
  local t = event_texts("attacked")
  check(#t == 1 and has(t[1], "from the ground (spitter acid)"), "event: cause = fire with no source is the ground ('"
    .. tostring(t[1]) .. "')")
end

do -- cause nil, source a readable unit: the unit is named
  reset(0.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 10.5, y = 0.5 } })
  events.on_entity_damaged({ entity = c, damage_type = { name = "acid" }, cause = nil, source = spitter })
  local t = event_texts("attacked")
  check(#t == 1 and has(t[1], "acid damage from small-spitter"), "event: source names the attacker when cause is nil ('"
    .. tostring(t[1]) .. "')")
end

do -- the visibility check itself fails: unknown cause, not "out of sight"
  reset(0.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 10.5, y = 0.5 } })
  perceive_breaks = true
  damage("acid", { cause = spitter })
  perceive_breaks = false
  local t = event_texts("attacked")
  check(#t == 1 and has(t[1], "an unknown cause") and not has(t[1], "out of sight"),
    "event: a failed visibility check reports an unknown cause ('" .. tostring(t[1]) .. "')")
end

-- ================================================================ 2b. felt fire
-- Measured live: spits that land near a puddle feed it, so one fire entity
-- burns 2+ tiles from its centre. A hit by a fire counts where it landed.
do
  reset(0.5, 0.5)
  storage.hazard_hits = nil
  local puddle = acid(2.6, 0.5) -- 2.1 tiles away: not "in" it by position
  check(hazards.standing_in(c) == nil, "felt: a puddle 2.1 tiles away alone doesn't count")
  damage("acid", { source = puddle })
  local f = hazards.standing_in(c)
  check(f and f.felt and hazards.label(f.name) == "spitter acid", "felt: a fire hit right here counts as standing in it")
  local hz = hazards.scan(c)
  check(hz.standing_in and hz.standing_in.felt and hz.standing_in.label == "spitter acid",
    "felt: get_state's standing_in says so")
  -- the hit is kept through the throttle: a second hit within 5 s still records
  c.position = { x = 0.5, y = 3.5 }
  damage("acid", { source = puddle })
  check(#event_texts("attacked") == 1 and hazards.hit_at(c, c.position) ~= nil,
    "felt: hits are recorded even while the event is throttled")
  game.tick = game.tick + hazards.HIT_TICKS + 1
  check(hazards.standing_in(c) == nil, "felt: an old hit no longer counts")
  c.position = { x = 5.5, y = 5.5 }
  game.tick = game.tick - hazards.HIT_TICKS - 1
  check(hazards.standing_in(c) == nil, "felt: a hit somewhere else doesn't count here")
end

do -- a visible attacker is named even while the character stands in acid
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 10.5, y = 0.5 } })
  damage("acid", { cause = spitter })
  local t = event_texts("attacked")
  check(#t == 1 and has(t[1], "acid damage from small-spitter"), "event: a spit is the spitter's, not the ground's ('"
    .. tostring(t[1]) .. "')")
end

do -- the guard steps out of felt fire, away from where it hit
  reset(0.5, 0.5)
  storage.hazard_hits = nil
  local puddle = acid(2.6, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 14.5, y = 0.5 } })
  local id
  damage("acid", { source = puddle })
  walk_targets = {}
  id = tasks.enqueue({ task = { type = "wait_until", need = 20 } }).task_id
  for _ = 1, 90 do
    -- the puddle keeps burning here while the character stays
    if dist(c.position, { x = 0.5, y = 0.5 }) < 1 then damage("acid", { source = puddle }) end
    run(1)
  end
  local spot = walk_targets[1]
  check(spot ~= nil, "felt: the guard stepped out of felt acid")
  check(spot and dist(spot, { x = 0.5, y = 0.5 }) > 2 and dist(spot, puddle.position) > 2,
    "felt: the tile is clear of the puddle and of where it hit")
  check(spot and dist(spot, spitter.position) >= dist({ x = 0.5, y = 0.5 }, spitter.position),
    "felt: not toward the spitter")
  check(status_of(id) == "done", "felt: the job finished after the step")
end

-- ================================================================ 3. stepping out
local function enqueue(task)
  return tasks.enqueue({ task = task }).task_id
end

do -- an insert job in acid steps out, away from the visible spitter, then finishes
  reset(0.5, 0.5)
  walk_blocked = false
  acid(0.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 12.5, y = 0.5 } })
  walk_targets = {}
  local id = enqueue({ type = "insert", target = { x = 2.5, y = 3.5 }, need = 1 })
  local held = 0
  for _ = 1, 60 do
    run(1)
    if not ticked[id] then held = held + 1 end
    if status_of(id) ~= "pending" then break end
  end
  check(status_of(id) == "done", "step-out: the insert job finished after stepping out")
  check(held >= 2, "step-out: the runner didn't act while in the acid")
  check(not in_any_fire(c.position), "step-out: the character stands clear of the acid")
  check(dist(c.position, spitter.position) >= dist({ x = 0.5, y = 0.5 }, spitter.position) - 0.01,
    "step-out: never closer to the nearest visible enemy")
  check(dist(c.position, { x = 2.5, y = 3.5 }) <= 10, "step-out: the job target stays in reach")
  local t = event_texts("stepped_out")
  check(#t == 1 and has(t[1], "moved out of spitter acid to"), "step-out: an event reports it")
  check(held <= 60, "step-out: done within one second (" .. held .. " ticks)")
  -- live: the re-check saw the character's own body on the tile as "blocked"
  -- and sent it on, tile after tile
  check(#walk_targets == 1, "step-out: one tile, no wandering on (" .. #walk_targets .. " tiles)")
end

do -- a place job and the defend service step out too; walk_to doesn't
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "place", position = { x = 0.5, y = 4.5 }, need = 1 })
  run(60)
  check(status_of(id) == "done" and not in_any_fire(c.position), "step-out: place job")
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  id = enqueue({ type = "defend_area", center = { x = 0.5, y = 0.5 }, need = 30 })
  run(90)
  check(status_of(id) == "done" and not in_any_fire(c.position), "step-out: defend_area service")
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  id = enqueue({ type = "walk_to", target = { x = 5, y = 5 }, need = 1 })
  run(1)
  check(status_of(id) == "done" and ticked[id] == 1, "step-out: a walk_to job is left to its own walking")
end

do -- unknown ground, own buildings and water are never targets
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  unknown = function(p) return p.x < 0 end          -- west is unexplored
  water = function(p) return p.y < 0 end            -- north is water
  -- our own chest right beside the puddle, south-east
  local chest = ent({ name = "steel-chest", type = "container", force = pf, position = { x = 2.5, y = 2.5 }, half = 0.5,
    solid = true })
  local belt = ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 0.5, y = 3.5 },
    half = 0.5 })
  walk_targets = {}
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(60)
  check(status_of(id) == "done", "step-out: found a tile with unknown, water and own buildings around")
  local spot = walk_targets[1]
  check(spot and spot.x >= 0 and spot.y >= 0, "step-out: the tile is known ground and not water")
  check(spot and not (math.abs(spot.x - chest.position.x) < 0.75 and math.abs(spot.y - chest.position.y) < 0.75),
    "step-out: not onto our chest")
  check(spot and not (math.abs(spot.x - belt.position.x) < 0.75 and math.abs(spot.y - belt.position.y) < 0.75),
    "step-out: not onto our belt (characters can stand on belts, but it's our footprint)")
end

do -- acid everywhere: the job fails with the acid reason, the queue behind it is cancelled
  reset(0.5, 0.5)
  for x = -10, 10, 2 do
    for y = -10, 10, 2 do acid(x + 0.5, y + 0.5) end
  end
  local id = tasks.enqueue({ task = { type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 }, chain = "p" }).task_id
  local id2 = tasks.enqueue({ task = { type = "insert", target = { x = 0.5, y = 0.5 } }, chain = "p" }).task_id
  run(2)
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "standing in spitter acid") and has(detail, "no safe tile within 8 tiles"),
    "step-out: no safe tile fails with the acid reason ('" .. tostring(detail) .. "')")
  check(ticked[id] == nil, "step-out: the runner never acted in the acid")
  check(status_of(id2) == "cancelled", "step-out: the rest of the plan is cancelled as usual")
end

do -- the step doesn't finish in time: the job fails within the bound
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  walk_blocked = true
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local n = 0
  while status_of(id) == "pending" and n < 1000 do run(1) n = n + 1 end
  walk_blocked = false
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "standing in spitter acid") and has(detail, "5 s"),
    "step-out: a stuck step fails with the acid reason ('" .. tostring(detail) .. "')")
  check(n <= 5 * 60 + 5, "step-out: bounded by 5 s (" .. n .. " ticks)")
end

do -- never toward the nearest visible enemy, never into more enemies
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 0.5, y = 9.5 } })
  -- a pack west, a lone spitter south: east is the only side with no more enemies than here
  for i = 1, 4 do ent({ name = "small-biter", type = "unit", force = ef, position = { x = -12.5, y = -2.5 + i } }) end
  walk_targets = {}
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(60)
  local spot = walk_targets[1]
  check(status_of(id) == "done" and spot ~= nil, "step-out: found a tile with enemies around")
  check(spot and dist(spot, spitter.position) >= dist({ x = 0.5, y = 0.5 }, spitter.position),
    "step-out: the tile is not closer to the nearest enemy")
  local function crowd(p)
    local n = 0
    for _, e in ipairs(world) do
      if e.valid and e.type == "unit" and dist(e.position, p) <= 12 then n = n + 1 end
    end
    return n
  end
  check(spot and crowd(spot) <= crowd({ x = 0.5, y = 0.5 }), "step-out: not into an area with more enemies")
end

do -- the target tile gets acid while walking: a new tile within the same bound
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  walk_targets = {}
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(1)
  local first = walk_targets[1]
  check(first ~= nil, "re-check: a first tile was chosen")
  if first then acid(first.x, first.y) end
  run(90)
  check(#walk_targets >= 2 and status_of(id) == "done" and not in_any_fire(c.position),
    "re-check: acid on the chosen tile picks another one")
end

do -- out of the fire but the tile went bad on the way: a new tile, not "done" wherever it stands
  -- (live: a character declared out mid-walk stood on a belt that carried it off)
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  walk_targets = {}
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local n = 0
  repeat run(1) n = n + 1 until dist(c.position, { x = 0.5, y = 0.5 }) > 1.3 or n > 60
  local first = walk_targets[1]
  check(first and dist(c.position, first) > 0.3, "re-plan: out of the fire, still walking to the tile")
  if first then
    -- acid just beyond the tile (within its 2-tile margin, out of the character's reach)
    local dx, dy = first.x - c.position.x, first.y - c.position.y
    local d = math.sqrt(dx * dx + dy * dy)
    acid(first.x + dx / d * 1.8, first.y + dy / d * 1.8)
    check(hazards.standing_in(c) == nil, "re-plan: the character itself is out of the fire")
  end
  run(120)
  local last = walk_targets[#walk_targets]
  check(#walk_targets >= 2 and status_of(id) == "done", "re-plan: a new tile once the old one caught acid")
  check(last and dist(c.position, last) <= 0.3, "re-plan: the step ends on the new tile, not mid-way")
  check(dist(c.position, { x = 0.5, y = 0.5 }) <= 8, "re-plan: stays within 8 tiles of where the step began")
end

do -- the enemy moves: the tile is re-chosen against the same reference (where the step began)
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 12.5, y = 0.5 } })
  walk_targets = {}
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(1)
  local first = walk_targets[1]
  check(first ~= nil, "moving enemy: a first tile")
  -- the spitter circles round to just beyond that tile
  if first then
    local dx, dy = first.x - 0.5, first.y - 0.5
    local d = math.sqrt(dx * dx + dy * dy)
    spitter.position = { x = first.x + dx / d * 6, y = first.y + dy / d * 6 }
  end
  run(120)
  local origin = { x = 0.5, y = 0.5 }
  check(#walk_targets >= 2, "moving enemy: a new tile once the old one lies toward it")
  check(status_of(id) == "done" and dist(c.position, spitter.position) >= dist(origin, spitter.position) - 0.31,
    "moving enemy: the character ends no closer to the enemy than where it began")
end

do -- leaving the fire with the enemy scan unreadable: hold, then fail with the reason
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local n = 0
  repeat run(1) n = n + 1 until dist(c.position, { x = 0.5, y = 0.5 }) > 1.3 or n > 60
  enemy_scan_breaks = true
  run(6)
  enemy_scan_breaks = false
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "enemies around couldn't be read"),
    "unreadable enemies: the job fails with the reason ('" .. tostring(detail) .. "')")
  check(ticked[id] == nil, "unreadable enemies: the job never resumed on unknown data")
end

-- Both route tests run with the path at once and with the path arriving
-- inside walk.step (the walker then sets the movement in the same call):
-- the first waypoint must be checked on that very tick.
local function delivery_moved()
  if walk_delivered and walk_delivered.tick == game.tick then
    return dist(c.position, walk_delivered.from)
  end
  return nil
end

for _, defer in ipairs({ false, true }) do
  local how = defer and " (path arrives later)" or ""
  do -- the route's next waypoint runs past another puddle: rejected, another way out
    reset(0.5, 0.5)
    walk_defer = defer
    acid(0.5, 0.5)
    local other = acid(4.5, 4.5)
    walk_targets = {}
    walk_via = { { x = 4.5, y = 3.0 } } -- 1.5 tiles from the other puddle
    local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
    local closest, moved_on_delivery = math.huge, nil
    for _ = 1, 150 do
      run(1)
      moved_on_delivery = moved_on_delivery or delivery_moved()
      closest = math.min(closest, dist(c.position, other.position))
      if status_of(id) ~= "pending" then break end
    end
    check(#walk_targets >= 2, "route: a way past another puddle is dropped" .. how)
    check(closest > 2, "route: the character never came within 2 tiles of the other puddle (" .. closest .. ")" .. how)
    if defer then
      check(moved_on_delivery == 0, "route: no step on the tick the bad path arrives ("
        .. tostring(moved_on_delivery) .. ")")
    end
    check(status_of(id) == "done", "route: the job finished after stepping out another way" .. how)
  end

  do -- the route's next waypoint heads toward the enemy: rejected
    reset(0.5, 0.5)
    walk_defer = defer
    acid(0.5, 0.5)
    local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 12.5, y = 0.5 } })
    walk_targets = {}
    walk_via = { { x = 3.5, y = 0.5 } } -- 3 tiles toward the spitter
    local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
    local nearest_d, moved_on_delivery = math.huge, nil
    for _ = 1, 150 do
      run(1)
      moved_on_delivery = moved_on_delivery or delivery_moved()
      nearest_d = math.min(nearest_d, dist(c.position, spitter.position))
      if status_of(id) ~= "pending" then break end
    end
    check(#walk_targets >= 2, "route: a way toward the enemy is dropped" .. how)
    check(nearest_d >= 12 - 0.4, "route: the character never got notably closer to the enemy (" .. nearest_d .. ")"
      .. how)
    if defer then
      check(moved_on_delivery == 0, "route: no step toward the enemy on the tick the path arrives ("
        .. tostring(moved_on_delivery) .. ")")
      check(nearest_d >= 12, "route: not even a fraction closer to the enemy" .. how .. " (" .. nearest_d .. ")")
    end
    check(status_of(id) == "done", "route: the job finished after stepping out another way" .. how)
  end
end

do -- an unreadable ground scan holds the runner and then fails with the reason
  reset(0.5, 0.5)
  scan_breaks = true
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(5)
  scan_breaks = false
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "couldn't check the ground"), "unreadable: the job fails with the reason ('"
    .. tostring(detail) .. "')")
  check(ticked[id] == nil, "unreadable: the runner never acted on unknown ground")
end

do -- a driver is out of scope: the runner goes on
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  c.vehicle = { name = "car" }
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(1)
  check(status_of(id) == "done", "vehicle: a driver isn't stepped out")
  c.vehicle = nil
end

do -- no fire: the runner ticks right away
  reset(0.5, 0.5)
  acid(5.5, 0.5)
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(1)
  check(status_of(id) == "done", "no fire under the character: no delay")
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
