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
_G.defines = { shooting = { not_shooting = 0 }, direction = { north = 0, northeast = 2, east = 4, southeast = 6,
  south = 8, southwest = 10, west = 12, northwest = 14 } }
_G.storage = {}
-- what a character collides with (walk.lua's collision test reads this)
_G.prototypes = { entity = { character = { collision_mask = { layers = { player = true, object = true } } } } }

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

-- Like the game, every find hands out a fresh wrapper of each entity: equal
-- (==) to another wrapper of it, but never the same table key.
local wrapped = setmetatable({}, { __mode = "k" })
local function unwrap(x) return wrapped[x] or x end
local wrap_meta = {
  __index = function(w, k) return wrapped[w][k] end,
  __newindex = function(w, k, v) wrapped[w][k] = v end,
  __eq = function(a, b) return unwrap(a) == unwrap(b) end,
}
local function wrap(e)
  local w = setmetatable({}, wrap_meta)
  wrapped[w] = e
  return w
end

local surface = { index = 1, name = "nauvis" }
surface.find_entities_filtered = function(f)
  if scan_breaks then error("scan broke") end
  if rail_scan_breaks and type(f.type) == "table" then
    for _, t in ipairs(f.type) do if t == "straight-rail" then error("rail scan broke") end end
  end
  if enemy_scan_breaks and (f.force == "enemy" or f.force == ef) then error("enemy scan broke") end
  local out = {}
  for _, e in ipairs(world) do
    local ok = e.valid
    if ok and f.position and not f.radius then
      local bb = box_of(e)
      ok = f.position.x >= bb.left_top.x and f.position.x <= bb.right_bottom.x
        and f.position.y >= bb.left_top.y and f.position.y <= bb.right_bottom.y
    elseif ok and f.position then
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
    if ok then out[#out + 1] = wrap(e) end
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
  -- belts don't collide with a character, like in the game
  if o.type == "transport-belt" and not o.prototype then
    o.prototype = { collision_mask = { layers = { transport_belt = true, item = true } } }
  end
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
-- every reset is a new character body (its own unit number), like a fresh
-- companion: nothing a body did in an earlier case carries over
local next_body = 10000
local function reset(x, y)
  world = {}
  fogged = function() return false end
  unknown = function() return false end
  water = function() return false end
  scan_breaks = false
  rail_scan_breaks = false
  enemy_scan_breaks = false
  perceive_breaks = false
  body_gone = false
  engine_blocked = false
  storage.events = { list = {}, next_id = 1 }
  storage.hazard_hits = nil
  c = { valid = true, name = "character", type = "character", force = pf, surface = surface,
    position = { x = x or 0.5, y = y or 0.5 }, reach_distance = 10, health = 200, max_health = 250,
    unit_number = next_body, char_name = "Tim", character_running_speed = 0.15 }
  next_body = next_body + 1
  world[#world + 1] = c
  return c
end
reset()

-- ---------------------------------------------------------------- module stubs
package.loaded["scripts.companion"] = {
  DEFAULT = "Tim",
  set_context = function() end,
  context = function() return "Tim" end,
  names = function() return { "Tim" } end,
  -- like the real lookup: an invalid body is no body
  get = function() if body_gone or not c.valid then return nil end return c end,
  require_companion = function()
    if not c.valid then error("your character 'Tim' has no body right now (died?) — call respawn") end
    return c
  end,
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
      -- like vision.filter_known, the position is read: an unreadable one
      -- breaks the whole filter
      if e.valid and not unknown(e.position) then
        local other = e.force ~= force and e.force.name ~= "neutral"
        if not other or not fogged(e.position) then out[#out + 1] = e end
      end
    end
    return out
  end,
}

-- The engine's part of a tick: a walking character moves at its running
-- speed in one of the 8 directions (walking_state.direction), never into
-- water or into a solid entity it doesn't already overlap (it can slide out
-- of one it overlaps); `engine_blocked` holds it in place. walking_state
-- lasts one tick, as in the game.
engine_blocked = false
local DIRV = {}
do
  local r = 1 / math.sqrt(2)
  local d = defines.direction
  DIRV[d.north], DIRV[d.northeast], DIRV[d.east], DIRV[d.southeast] = { 0, -1 }, { r, -r }, { 1, 0 }, { r, r }
  DIRV[d.south], DIRV[d.southwest], DIRV[d.west], DIRV[d.northwest] = { 0, 1 }, { -r, r }, { -1, 0 }, { -r, -r }
end
local function solids_at(p)
  local out = {}
  for _, e in ipairs(world) do
    if e.valid and e.solid then
      local bb = box_of(e)
      if p.x + 0.2 > bb.left_top.x and p.x - 0.2 < bb.right_bottom.x
        and p.y + 0.2 > bb.left_top.y and p.y - 0.2 < bb.right_bottom.y then out[e] = true end
    end
  end
  return out
end
local moves = {} -- every position the body took, for "never ..." checks
local bumps = 0  -- ticks the body was told to walk into water or a building
local function engine_tick()
  local ws = c.walking_state
  if ws and ws.walking and ws.direction ~= nil and not engine_blocked then
    local v = DIRV[ws.direction]
    local sp = c.character_running_speed
    local np = { x = c.position.x + v[1] * sp, y = c.position.y + v[2] * sp }
    local before = solids_at(c.position)
    local ok = not water(np)
    for e in pairs(solids_at(np)) do if not before[e] then ok = false end end
    if ok then
      c.position = np
      moves[#moves + 1] = np
    else
      bumps = bumps + 1
    end
  end
  c.walking_state = { walking = false }
end
-- every runner counts its ticks; the job is done after `need` ticks
local ticked = {}
local function runner_tick(t)
  ticked[t.id] = (ticked[t.id] or 0) + 1
  if ticked[t.id] >= (t.need or 1) then return { status = "done", detail = "did it" } end
  return nil
end
local runner = { start = function() end, tick = runner_tick }
runner.place, runner.rotate, runner.set_recipe, runner.set_splitter = runner, runner, runner, runner
runner.insert, runner.extract = runner, runner
runner.set_chest_limit, runner.set_logistic_request, runner.set_inserter_filter, runner.set_train_stop =
  runner, runner, runner, runner
package.loaded["scripts.actions.walk"] = runner -- the walk_to runner
package.loaded["scripts.belts"] = { measure = runner }
for _, m in ipairs({ "follow", "mine", "build", "craft", "transfer", "distribute", "refuel", "drive", "build_plan",
  "deconstruct", "fight", "configure", "defend", "build_blueprint", "wait_until", "say", "pickup", "repair",
  "vehicle_service" }) do
  package.loaded["scripts.actions." .. m] = runner
end

-- distribute reports what it already handed out (read-only)
package.loaded["scripts.actions.distribute"] = { start = function() end, tick = runner_tick,
  progress = function(t) return t.shared and string.format("inserted %d coal into boiler (2.5, 0.5)", t.shared) end }

local hazards = require("scripts.hazards")
local events = require("scripts.events")
storage.tasks = { next_id = 1, records = {}, by_companion = {}, failed_chains = {} }
local tasks = require("scripts.tasks")
local step_out = require("scripts.actions.step_out")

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
  for _, e in ipairs(events.all()) do if e.kind == kind then out[#out + 1] = e.text end end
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

do -- an earlier melee event doesn't swallow acid: each cause has its own 5 s throttle
  reset(0.5, 0.5)
  local biter = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 1.5, y = 0.5 } })
  damage("physical", { cause = biter })
  local puddle = acid(0.5, 0.5)
  game.tick = game.tick + 10
  damage("acid", { source = puddle, cause = nil })
  local t = event_texts("attacked")
  check(#t == 2 and has(t[1], "physical damage from small-biter") and not has(t[1], "acid")
    and has(t[2], "acid damage from the ground (spitter acid)") and not has(t[2], "small-biter"),
    "event: acid after melee within 5 s gets its own event (" .. #t .. ", '" .. tostring(t[2]) .. "')")
  damage("physical", { cause = biter })
  damage("acid", { source = puddle })
  check(#event_texts("attacked") == 2, "event: each cause again within 5 s adds nothing")
  game.tick = game.tick + 300
  damage("physical", { cause = biter })
  check(#event_texts("attacked") == 3, "event: a cause reports again 5 s after its own last event")
end

do -- a new cause after the melee event was read, in the same window: its own event at once
  reset(0.5, 0.5)
  local biter = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 1.5, y = 0.5 } })
  damage("physical", { cause = biter })
  storage.cursors = { Tim = { events = storage.events.next_id - 1 } } -- Tim has read it
  local puddle = acid(0.5, 0.5)
  game.tick = game.tick + 10
  damage("acid", { source = puddle })
  local t = event_texts("attacked")
  check(#t == 2 and has(t[2], "acid damage from the ground (spitter acid)"),
    "event: acid after a read melee event is reported at once ('" .. tostring(t[2]) .. "')")
  storage.cursors = nil
end

do -- fan-out bound: at most 4 attacker causes per character per 5 s; more new ones in it are dropped
  reset(0.5, 0.5)
  local first = ent({ name = "medium-spitter", type = "unit", force = ef, position = { x = 2.5, y = 1.5 } })
  damage("acid", { cause = first })
  for i, n in ipairs({ "small-biter", "medium-biter", "small-spitter", "big-biter" }) do
    local e = ent({ name = n, type = "unit", force = ef, position = { x = 2.5 + i, y = 0.5 } })
    game.tick = game.tick + 50
    damage(i % 2 == 0 and "acid" or "physical", { cause = e })
  end
  local t = event_texts("attacked")
  check(#t == 4 and not has(t[4], "big-biter"),
    "event: the fifth new cause within 5 s is dropped (" .. #t .. ")")
  game.tick = game.tick + 300
  local big = ent({ name = "big-biter", type = "unit", force = ef, position = { x = 4.5, y = 2.5 } })
  damage("physical", { cause = big })
  t = event_texts("attacked")
  check(#t == 5 and has(t[5], "big-biter"), "event: once older events leave the 5 s, a new cause is reported")
  local n = 0
  for _ in pairs(storage.events.attack_by_cause.Tim) do n = n + 1 end
  check(n <= 4, "event: entries older than 5 s are pruned (" .. n .. ")")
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

do -- source a fire, cause the spitter that made it: ground, and the hit is recorded
  reset(0.5, 0.5)
  local puddle = acid(3.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 10.5, y = 0.5 } })
  events.on_entity_damaged({ entity = c, damage_type = { name = "acid" }, source = puddle, cause = spitter })
  local t = event_texts("attacked")
  check(#t == 1 and has(t[1], "from the ground (spitter acid)"), "event: a fire source wins over its spitter cause")
  check(hazards.hit_at(c, c.position) ~= nil, "event: the fire hit is recorded")
end

do -- cause a fire, source a readable unit (odd, but possible): the hit is still recorded
  reset(0.5, 0.5)
  local puddle = acid(3.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 10.5, y = 0.5 } })
  events.on_entity_damaged({ entity = c, damage_type = { name = "acid" }, source = spitter, cause = puddle })
  check(hazards.hit_at(c, c.position) ~= nil, "event: a fire as the cause records the hit too")
  -- and a throttled repeat still records (recording is separate from the event)
  c.position = { x = 0.5, y = 2.5 }
  events.on_entity_damaged({ entity = c, damage_type = { name = "acid" }, source = spitter, cause = puddle })
  check(hazards.hit_at(c, c.position) ~= nil, "event: a throttled repeat still records the hit")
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

do -- a fire whose position can't be read: the visibility check can't place it, the scan is refused
  reset(0.5, 0.5)
  local f = { name = "fire-flame", type = "fire", force = pf, valid = true, unit_number = 999, surface = surface,
    bounding_box = { left_top = { x = 0.4, y = 0.4 }, right_bottom = { x = 0.6, y = 0.6 } } }
  setmetatable(f, { __index = function(_, k) if k == "position" then error("position unreadable") end end })
  world[#world + 1] = f
  acid(4.5, 0.5, { force = pf })
  local hz = hazards.scan(c)
  check(hz.unreadable ~= nil and hz.fires == nil, "unknown position: the scan says it can't be read ("
    .. tostring(hz.unreadable) .. ")")
  local fire, why = hazards.standing_in(c)
  check(fire == nil and why ~= nil, "unknown position: standing_in can't tell, and says why")
  f.valid = false
end

-- ================================================================ 3. stepping out
-- One straight walk in one of the 8 directions (step_out.lua header).
local function enqueue(task)
  return tasks.enqueue({ task = task }).task_id
end
local function active() return storage.tasks.by_companion.Tim.active end
-- the step-out under way in a job (the active one by default), or nil; the
-- only place here that knows where the guard keeps it
local function current_step(task)
  task = task or active()
  return task and task._step_out and task._step_out.step
end
local function run_until_done(id, max)
  for _ = 1, max or 400 do
    run(1)
    if status_of(id) ~= "pending" then break end
  end
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  return status_of(id)
end
-- the smallest distance the body came to p, since `from` moves
local function closest_to(p, from)
  local best = dist(c.position, p)
  for i = from or 1, #moves do best = math.min(best, dist(moves[i], p)) end
  return best
end
local function out_of_acid(pos)
  for _, e in ipairs(world) do
    if e.valid and e.type == "fire" and dist(e.position, pos) <= hazards.IN_RADIUS + 0.5 then return false end
  end
  return true
end
local SQ = 1 / math.sqrt(2)
local function on_8_rays(from, list)
  for _, p in ipairs(list) do
    local dx, dy = p.x - from.x, p.y - from.y
    local d = math.sqrt(dx * dx + dy * dy)
    if d > 1e-6 then
      local ok = false
      for _, v in ipairs({ { 0, -1 }, { SQ, -SQ }, { 1, 0 }, { SQ, SQ }, { 0, 1 }, { -SQ, SQ }, { -1, 0 }, { -SQ, -SQ } }) do
        if math.abs(dx / d - v[1]) < 1e-6 and math.abs(dy / d - v[2]) < 1e-6 then ok = true end
      end
      if not ok then return false end
    end
  end
  return true
end

do -- an insert job in acid steps out in a straight line, away from the visible spitter, then finishes
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 12.5, y = 0.5 },
    prototype = { attack_parameters = { range = 13 } } })
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 2.5, y = 3.5 }, need = 1 })
  local held = 0
  for _ = 1, 60 do
    run(1)
    if not ticked[id] then held = held + 1 end
    if status_of(id) ~= "pending" then break end
  end
  check(status_of(id) == "done", "step-out: the insert job finished after stepping out")
  check(held >= 2, "step-out: the runner didn't act while in the acid")
  check(out_of_acid(c.position), "step-out: the character stands clear of the acid")
  check(closest_to(spitter.position, m0) >= 12 - 0.25, "step-out: never closer to the nearest visible enemy")
  local path = {}
  for i = m0, #moves do path[#path + 1] = moves[i] end
  check(on_8_rays({ x = 0.5, y = 0.5 }, path), "step-out: one straight line in one of the 8 directions")
  local t = event_texts("stepped_out")
  check(#t == 1 and has(t[1], "moved out of spitter acid to"), "step-out: an event reports it")
  check(held <= 30, "step-out: out within half a second (" .. held .. " ticks)")
end

do -- felt fire (a fed puddle burns away from its centre): the step keeps 2 tiles from where it hit
  reset(0.5, 0.5)
  local puddle = acid(2.6, 0.5)
  ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 14.5, y = 0.5 },
    prototype = { attack_parameters = { range = 13 } } })
  damage("acid", { source = puddle })
  local id = enqueue({ type = "wait_until", need = 20 })
  for _ = 1, 90 do
    if dist(c.position, { x = 0.5, y = 0.5 }) < 1 then damage("acid", { source = puddle }) end
    run(1)
  end
  check(status_of(id) == "done", "felt: the job finished after the step")
  check(dist(c.position, { x = 0.5, y = 0.5 }) > 1.4 and dist(c.position, puddle.position) > 2,
    "felt: out of the puddle's reach and away from where it hit")
  check(c.position.x <= 0.5 + 1e-6, "felt: not toward the spitter")
end

do -- a place job and the defend service step out too; walk_to doesn't
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "place", position = { x = 0.5, y = 4.5 }, need = 1 })
  run(60)
  check(status_of(id) == "done" and out_of_acid(c.position), "step-out: place job")
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  id = enqueue({ type = "defend_area", center = { x = 0.5, y = 0.5 }, need = 30 })
  run(90)
  check(status_of(id) == "done" and out_of_acid(c.position), "step-out: defend_area service")
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  id = enqueue({ type = "walk_to", target = { x = 5, y = 5 }, need = 1 })
  run(1)
  check(status_of(id) == "done" and ticked[id] == 1, "step-out: a walk_to job is left to its own walking")
end

do -- unknown ground, water and our own buildings are never crossed nor targets
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  unknown = function(p) return p.x < 0 end          -- west is unexplored
  water = function(p) return p.y < 0 end            -- north is water
  local chest = ent({ name = "steel-chest", type = "container", force = pf, position = { x = 2.5, y = 2.5 }, half = 0.5,
    solid = true })
  local belt = ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 0.5, y = 3 },
    half = 0.4 })
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  check(run_until_done(id) == "done", "step-out: a way out with unknown, water and own buildings around")
  local bad = false
  for i = m0, #moves do
    local p = moves[i]
    if p.x < -0.2 or p.y < -0.2 then bad = true end
    for _, e in ipairs({ chest, belt }) do
      if math.abs(p.x - e.position.x) < 0.7 and math.abs(p.y - e.position.y) < 0.7 then bad = true end
    end
  end
  check(not bad, "step-out: never onto unknown ground, water, our chest or our belt (belts carry a character)")
end

do -- the puddle's centre lies beyond the character: not across it; another way
  reset(0.5, 0.5)
  local puddle = acid(1.3, 0.5) -- in it, the centre 0.8 east
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  check(run_until_done(id) == "done", "own puddle: out another way")
  local d0, worst = dist({ x = 0.5, y = 0.5 }, puddle.position), 0
  for i = m0, #moves do worst = math.max(worst, d0 - dist(moves[i], puddle.position)) end
  check(worst <= 0.25 + 1e-6, "own puddle: never closer to its centre (" .. worst .. ")")
  -- the only open way runs across the centre: refused, a bounded failure
  reset(0.5, 0.5)
  puddle = acid(1.3, 0.5)
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end
  m0 = #moves + 1
  id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local st, detail = run_until_done(id)
  check(st == "failed" and has(detail, "no safe straight way out"), "own puddle: not across its centre ("
    .. tostring(detail) .. ")")
  check(closest_to(puddle.position, m0) >= 0.8 - 0.25 - 1e-6, "own puddle: never closer to the centre")
  -- the only clear way crosses the puddle, away from its centre: taken
  reset(0.5, 0.5)
  acid(-0.3, 0.5)
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end
  id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  check(run_until_done(id) == "done" and c.position.x > 1.5 and out_of_acid(c.position),
    "own puddle: across it, away from its centre ("
    .. tostring(select(2, status_of(id))) .. ")")
end

do -- flush against a building, the enemy on the open side: out sideways, never into it or toward the enemy
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local turret = ent({ name = "gun-turret", type = "ammo-turret", force = pf, position = { x = 0.5, y = -0.75 },
    half = 1, solid = true }) -- box bottom at 0.25, the character's top at 0.3: flush
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 0.5, y = 12 },
    prototype = { attack_parameters = { range = 13 } } })
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  check(run_until_done(id) == "done", "flush: out of the acid (" .. tostring(select(2, status_of(id))) .. ")")
  check(closest_to(spitter.position, m0) >= 11.5 - 0.25 - 1e-6, "flush: never toward the enemy")
  check(next(solids_at(c.position)) == nil and turret.valid, "flush: not inside the building")
end

do -- inside a building at the start: samples in its box are exempt, the way leaves it
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  ent({ name = "stone-furnace", type = "furnace", force = pf, position = { x = 0.5, y = 0.5 },
    bounding_box = { left_top = { x = -0.3, y = -0.3 }, right_bottom = { x = 1.3, y = 1.3 } }, solid = true })
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  check(run_until_done(id) == "done", "inside: walked out of the building and the acid ("
    .. tostring(select(2, status_of(id))) .. ")")
  check(next(solids_at(c.position)) == nil, "inside: stands clear of the building")
end

do -- a second puddle on the only line: not crossed; bounded failure with the counts
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local other = acid(3.5, 0.5)
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local st, detail = run_until_done(id)
  check(closest_to(other.position, m0) >= 3 - 1e-6, "second puddle: never walked toward it")
  check(st == "failed" and has(detail, "no safe straight way out") and has(detail, "fire ")
    and has(detail, "blocked "), "second puddle: fails with the counts (" .. tostring(detail) .. ")")
end

do -- a worm whose range covers the origin, and the way closing again and again: no creep toward it
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  -- almost due north, a little east: each step east loses ~0.2 tiles to it,
  -- so anchoring to "here" instead of the origin would creep up on it
  local worm = ent({ name = "big-worm-turret", type = "turret", force = ef, position = { x = 5.5, y = -39.5 },
    prototype = { attack_parameters = { range = 48 } } })
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end -- only east
  local d0 = dist({ x = 0.5, y = 0.5 }, worm.position)
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local spoiled = {}
  for _ = 1, 400 do
    run(1)
    local s = current_step()
    -- acid lands on the target each time a new one is picked (up to 6 times): zig-zag
    if s and s.target and #spoiled < 6 then
      local k = s.target.x .. "," .. s.target.y
      if not spoiled[k] and dist(c.position, s.target) < 1 then
        spoiled[k] = true
        spoiled[#spoiled + 1] = k
        acid(c.position.x - 0.3, c.position.y) -- right behind it: the target is spoiled, on east stays open
      end
    end
    if status_of(id) ~= "pending" then break end
  end
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  check(#spoiled >= 1, "zig-zag: the way closed again (" .. #spoiled .. ")")
  check(closest_to(worm.position, m0) >= d0 - 0.25 - 0.01, "zig-zag: never more than 0.25 closer to the worm ("
    .. (d0 - closest_to(worm.position, m0)) .. ")")
end

do -- the second enemy: away from spitter A must not lead into worm B's range
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 0.5, y = -12.5 },
    prototype = { attack_parameters = { range = 13 } } })
  local worm = ent({ name = "medium-worm-turret", type = "turret", force = ef, position = { x = 0.5, y = 26.5 },
    prototype = { attack_parameters = { range = 24 } } })
  water = function(p) return math.abs(p.x - 0.5) > 1e-6 end
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local st, detail = run_until_done(id)
  check(closest_to(worm.position, m0) > 25, "range: never into the worm's range")
  check(st == "failed" and has(detail, "enemy "), "range: no way out of every range: fails (" .. tostring(detail) .. ")")
end

do -- a spitter closes in during the step: the walk goes on, away from it
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = -19.5, y = 0.5 },
    prototype = { attack_parameters = { range = 13 } } })
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(3)
  spitter.position = { x = c.position.x - 13, y = c.position.y }
  local d_then = dist(c.position, spitter.position)
  local m0 = #moves + 1
  check(run_until_done(id) == "done", "closing enemy: out of the fire, the job finished ("
    .. tostring(select(2, status_of(id))) .. ")")
  check(closest_to(spitter.position, m0) >= d_then - 0.25, "closing enemy: never closer to it")
end

do -- the target catches acid on the way: a new direction within the same bound
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(2)
  local s = current_step()
  local first = s and s.target
  if first then acid(first.x, first.y) end
  check(run_until_done(id) == "done", "new acid: the job finished after a new pick")
  check(first and dist(c.position, first) > 2, "new acid: not at the spoiled target")
end

do -- acid everywhere: the job fails with the acid reason and counts, the queue behind it is cancelled
  reset(0.5, 0.5)
  for x = -10, 10, 2 do
    for y = -10, 10, 2 do acid(x + 0.5, y + 0.5) end
  end
  local id = tasks.enqueue({ task = { type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 }, chain = "p" }).task_id
  local id2 = tasks.enqueue({ task = { type = "insert", target = { x = 0.5, y = 0.5 } }, chain = "p" }).task_id
  run(2)
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "standing in spitter acid") and has(detail, "no safe straight way out")
    and has(detail, "fire 8"), "everywhere: fails with the acid reason and counts ('" .. tostring(detail) .. "')")
  check(ticked[id] == nil, "everywhere: the runner never acted in the acid")
  check(status_of(id2) == "cancelled", "everywhere: the rest of the plan is cancelled as usual")
end

do -- the body doesn't move: new picks, then a bounded failure
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  engine_blocked = true
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local n = 0
  while status_of(id) == "pending" and n < 1000 do run(1) n = n + 1 end
  engine_blocked = false
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "standing in spitter acid"), "stuck: fails with the acid reason ('"
    .. tostring(detail) .. "')")
  check(n <= 5 * 60 + 5, "stuck: bounded by 5 s (" .. n .. " ticks)")
end

do -- leaving the fire with the enemy scan unreadable: hold, then fail with the reason
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(2)
  enemy_scan_breaks = true
  local p0 = { x = c.position.x, y = c.position.y }
  run(5)
  enemy_scan_breaks = false
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "couldn't check the way out of the fire"), "unreadable enemies: fails ('"
    .. tostring(detail) .. "')")
  check(dist(c.position, p0) < 0.2, "unreadable enemies: stood while it couldn't check")
  check(ticked[id] == nil, "unreadable enemies: the runner never acted")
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

do -- a fight at low health retreats on its own; at full health it steps out like any job
  reset(0.5, 0.5)
  for x = -9.5, 9.5 do for y = -9.5, 9.5, 3 do acid(x, y) end end
  c.health = 50 -- 20 %
  local id = enqueue({ type = "fight", target = { x = 0.5, y = 0.5 }, need = 3, flee_below = 0.3 })
  run(5)
  check(status_of(id) == "done" and (ticked[id] or 0) >= 3, "fight: low health runs fight's own retreat ("
    .. tostring(status_of(id)) .. ")")
  reset(0.5, 0.5)
  for x = -9.5, 9.5 do for y = -9.5, 9.5, 3 do acid(x, y) end end
  local id2 = enqueue({ type = "fight", target = { x = 0.5, y = 0.5 }, need = 3, flee_below = 0.3 })
  run(5)
  check(status_of(id2) == "failed", "fight: at full health the guard applies (acid everywhere: fails)")
end

do -- a job cancelled mid-step: the character stops, the step is dropped
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(2)
  local task = active()
  check(task and current_step(task) ~= nil, "cancel: a step is under way")
  tasks.on_tick() -- the guard sets walking for this tick ...
  game.tick = game.tick + 1
  tasks.cancel({ task_id = id }) -- ... and the cancel comes in the same tick
  check(current_step(task) == nil and not (c.walking_state and c.walking_state.walking),
    "cancel: stopped and dropped")
end

do -- (1) every enemy whose range covers the origin: never closer to it, not only to the nearest
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  ent({ name = "small-biter", type = "unit", force = ef, position = { x = 0.5, y = -4.5 },
    prototype = { attack_parameters = { range = 1 } } })                      -- the nearest
  local worm = ent({ name = "medium-worm-turret", type = "turret", force = ef, position = { x = 20.5, y = 0.5 },
    prototype = { attack_parameters = { range = 25 } } })                     -- in range at the origin
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end -- only toward the worm
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local st, detail = run_until_done(id)
  check(closest_to(worm.position, m0) >= 20 - 0.25 - 1e-6, "every enemy: not toward the worm in range ("
    .. (20 - closest_to(worm.position, m0)) .. " closer)")
  check(st == "failed" and has(detail, "enemy "), "every enemy: no other way: fails (" .. tostring(detail) .. ")")
end

do -- (4) a worm in fog on charted ground still counts
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local worm = ent({ name = "medium-worm-turret", type = "turret", force = ef, position = { x = 20.5, y = 0.5 },
    prototype = { attack_parameters = { range = 18 } } })
  fogged = function(p) return p.x > 10 end -- charted, not in view
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run_until_done(id)
  check(closest_to(worm.position, m0) > 19, "fogged worm: never into its range (" .. closest_to(worm.position, m0)
    .. ")")
end

do -- (2) follow_player standing by the player is guarded; the follow goes on after the step
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "follow_player", need = 40 })
  run(30)
  check(#event_texts("stepped_out") == 1, "follow: an agent standing by the player steps out of acid")
  run(60)
  check(status_of(id) == "done" and (ticked[id] or 0) >= 40, "follow: the follow job goes on")
  -- while its own walk is under way, it is left alone
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  id = enqueue({ type = "follow_player", need = 3 })
  run(1)
  local t = active()
  if t then t._follow = { walk = {} } end
  run(3)
  check(#event_texts("stepped_out") == 0 and status_of(id) == "done", "follow: its own walk isn't interrupted")
end

do -- (3) a fresh puddle every 3 s for 60 s on a companion that stands still: its job finishes
  reset(0.5, 0.5)
  local id = enqueue({ type = "wait_until", need = 60 * 60 })
  local spat, next_spit = 0, game.tick + 1
  for _ = 1, 90 * 60 do
    if game.tick >= next_spit and spat < 20 then
      acid(c.position.x, c.position.y) -- the spitter's puddle lands right where it stands
      spat, next_spit = spat + 1, next_spit + 180
    end
    run(1)
    if status_of(id) ~= "pending" then break end
  end
  local st, detail = status_of(id)
  local seen = #event_texts("stepped_out")
  check(spat == 20 and seen == 20, "fresh puddles: 20 puddles in 60 s, 20 step-outs (" .. spat .. ", " .. seen .. ")")
  check(st == "done", "fresh puddles: the job finishes, no cap (" .. tostring(detail) .. ")")
end

-- a runner that puts the character back into the same puddle after every
-- step-out, `n` times at most; runs until the n + 1 step-outs are done (or
-- the job ends) and returns how many step-outs there are in all
local function walk_back(id, n, max_ticks)
  local seen, back = #event_texts("stepped_out"), 0
  local want = seen + n + 1
  for _ = 1, max_ticks or 6000 do
    run(1)
    local k = #event_texts("stepped_out")
    if k > seen then
      seen = k
      if status_of(id) == "pending" and back < n then
        back = back + 1
        c.position = { x = 0.5, y = 0.5 } -- back into the same puddle
      end
    end
    if status_of(id) ~= "pending" or seen >= want then break end
  end
  return seen
end

do -- (3) a runner that keeps walking back into the same puddle: fails at the 41st detection, outside the fire
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "wait_until", need = 100000 })
  local seen = walk_back(id, 100, 20000)
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "standing in spitter acid again and again: stepped out 40 times in")
    and has(detail, "; stopped (out at"), "again and again: fails after 40 step-outs (" .. tostring(detail) .. ")")
  check(seen == 41, "again and again: the 41st step-out still happens (" .. seen .. ")")
  check(out_of_acid(c.position) and hazards.standing_in(c) == nil, "again and again: outside the fire when it fails")
  local last = event_texts("stepped_out")[seen]
  check(has(last, "stops: it stood in fire too often") and not has(last, "walking"),
    "again and again: the last stepped_out event says the job stops, without blaming the job's moves")
end

do -- (3) the window slides: 40 step-outs, a pause of 61 s, then more: no failure
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "wait_until", need = 100000 })
  local seen = walk_back(id, 39, 20000) -- the first step plus 39 walk-backs: 40
  check(seen == 40 and status_of(id) == "pending", "window: 40 step-outs, the job goes on (" .. seen .. ")")
  run(61 * 60)
  c.position = { x = 0.5, y = 0.5 }
  seen = walk_back(id, 5)
  check(seen == 46 and status_of(id) == "pending", "window: 6 more after the pause, still no failure ("
    .. seen .. ", " .. tostring(select(2, status_of(id))) .. ")")
  tasks.cancel({ task_id = id })
  run(2)
end

do -- (3) cancel or respawn during the window: no crash, the count goes with the job
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "wait_until", need = 100000 })
  walk_back(id, 5)
  c.position = { x = 0.5, y = 0.5 }
  run(3) -- a step under way
  local ok = pcall(tasks.cancel, { task_id = id })
  run(5)
  check(ok and status_of(id) == "cancelled", "cancel mid-window: cancelled (" .. tostring(status_of(id)) .. ")")
  check(c.walking_state == nil or not c.walking_state.walking, "cancel mid-window: the character stands")

  reset(0.5, 0.5)
  acid(0.5, 0.5)
  id = enqueue({ type = "wait_until", need = 100000 })
  walk_back(id, 5)
  c.position = { x = 0.5, y = 0.5 }
  run(3)
  c.unit_number = 2 -- a new body, mid-step
  local ok2 = pcall(run, 60)
  check(ok2 and status_of(id) == "pending" and out_of_acid(c.position),
    "respawn mid-window: the new body steps out, the job goes on (" .. tostring(select(2, status_of(id))) .. ")")
  tasks.cancel({ task_id = id })
  run(2)
end

do -- (5) standing on a rail (no collision with a character): a belt inside its box is not crossed
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  ent({ name = "curved-rail-a", type = "curved-rail-a", force = pf, position = { x = 1.5, y = 0.5 },
    bounding_box = { left_top = { x = -1.5, y = -1.5 }, right_bottom = { x = 4.5, y = 2.5 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  local belt = ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 2.5, y = 0.5 },
    half = 0.4 })
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end
  local m0, b0 = #moves + 1, bumps
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run_until_done(id)
  check(bumps == b0, "rail: the fit check isn't skipped on a rail (no walk into water: " .. (bumps - b0) .. ")")
  local crossed = false
  for i = m0, #moves do
    if math.abs(moves[i].x - belt.position.x) < 0.7 then crossed = true end
  end
  check(not crossed, "rail: the belt inside the rail's box is not crossed")
end

do -- (2) on a straight rail (rails never block, they don't carry): it steps out; a belt along the line still blocks
  local function on_rail(with_belt)
    reset(0.5, 0.5)
    acid(0.5, 0.5)
    ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 0.5, y = 0.5 },
      bounding_box = { left_top = { x = -0.5, y = -0.5 }, right_bottom = { x = 1.5, y = 1.5 } },
      prototype = { collision_mask = { layers = { rail = true } } } })
    local belt = with_belt and ent({ name = "transport-belt", type = "transport-belt", force = pf,
      position = { x = 2.5, y = 0.5 }, half = 0.4 })
    water = function(p) return math.abs(p.y - 0.5) > 1e-6 end -- only along the line
    local m0 = #moves + 1
    local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
    run_until_done(id)
    local east, west, crossed = false, false, false
    for i = m0, #moves do
      if moves[i].x > 0.6 then east = true end
      if moves[i].x < 0.4 then west = true end
      if belt and math.abs(moves[i].x - belt.position.x) < 0.7 then crossed = true end
    end
    return status_of(id), east, west, crossed
  end
  local st, east, west = on_rail(false)
  check(st == "done" and out_of_acid(c.position) and east and not west,
    "rail: it steps out along its rail (east first) (" .. tostring(st) .. ")")
  local st2, east2, west2, crossed2 = on_rail(true)
  check(st2 == "done" and out_of_acid(c.position) and west2 and not east2 and not crossed2,
    "rail: a belt along the line still blocks that way, it goes the other (" .. tostring(st2) .. ")")
end

do -- (3) a fresh puddle first seen mid-step keeps its distance at first sight, not the origin's
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local O = { x = 0.5, y = 0.5 }
  local foot, fresh
  water = function(p)
    if not foot then return not (math.abs(p.x - 0.5) < 1e-6 and p.y <= 0.5 + 1e-6) end
    -- then only south-east from where it stood
    return not (math.abs((p.x - foot.x) - (p.y - foot.y)) < 1e-6 and p.x >= foot.x - 1e-6)
  end
  local m0
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  for _ = 1, 400 do
    run(1)
    if not foot and c.position.y <= -0.5 then
      foot = { x = c.position.x, y = c.position.y }
      -- 0.9 from the origin, 1.8 from here, on the far side of the origin
      local d = O.y - foot.y
      local b = (1.8 ^ 2 - 0.9 ^ 2 - d * d) / (2 * d)
      local a = math.sqrt(0.9 ^ 2 - b * b)
      fresh = acid(O.x + a, O.y + b)
      m0 = #moves + 1
    end
    if status_of(id) ~= "pending" then break end
  end
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  check(fresh ~= nil, "fresh puddle: it landed mid-step")
  check(math.abs(dist(foot, fresh.position) - 1.8) < 1e-6 and math.abs(dist(O, fresh.position) - 0.9) < 1e-6,
    "fresh puddle: 1.8 from here, 0.9 from the origin")
  check(closest_to(fresh.position, m0) >= 1.8 - 0.25 - 0.01, "fresh puddle: never more than 0.25 closer than at "
    .. "first sight (" .. string.format("%.2f", closest_to(fresh.position, m0)) .. ")")
end

do -- (CR) the way between samples keeps out of an enemy's range too
  reset(0, 0)
  acid(0, 0)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 0.15625, y = 1.99609375 },
    prototype = { attack_parameters = { range = 1 } } })
  water = function(p) return math.abs(p.y) > 1e-6 or p.x < -1e-6 end -- only east
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  check(dist({ x = 0, y = 0 }, spitter.position) > 2, "range gap: the origin is outside the padded range")
  check(closest_to(spitter.position, m0) > 2, "range gap: the body never enters the padded range ("
    .. string.format("%.4f", closest_to(spitter.position, m0)) .. ")")
end

do -- (CR) a belt right next to the body on a diagonal is a footprint too
  reset(-0.25, -0.35)
  acid(-0.25, -0.35)
  local belt = ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 0.5, y = -0.5 },
    half = 0.4 })
  local o = { x = -0.25, y = -0.35 }
  water = function(p) -- only south-east
    return not (math.abs((p.x - o.x) - (p.y - o.y)) < 1e-6 and p.x >= o.x - 1e-6)
  end
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local on_belt = false
  for i = m0, #moves do
    local p = moves[i]
    if p.x + 0.15 > 0 and p.x - 0.15 < 1 and p.y + 0.15 > -1 and p.y - 0.15 < 0 then on_belt = true end
  end
  check(not on_belt, "diagonal belt: never stepped onto it")
  check(belt.valid, "diagonal belt: still there")
end

do -- (CR) a guard failure keeps the runner's progress in the detail
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  water = function(p) return dist(p, { x = 0.5, y = 0.5 }) > 0.3 end -- nowhere to go
  local id = enqueue({ type = "distribute", need = 100000, shared = 4 })
  run_until_done(id)
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "no safe straight way out")
    and has(detail, "; before that: inserted 4 coal into boiler (2.5, 0.5)"),
    "progress: the failure names the share already inserted (" .. tostring(detail) .. ")")
  local id2 = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 100000 })
  run_until_done(id2)
  local _, d2 = status_of(id2)
  check(not has(d2, "before that"), "progress: a runner without a report adds nothing (" .. tostring(d2) .. ")")
end

do -- (CR16) the cause cap never hides ground acid; dropped attackers are counted on the next event
  reset(0.5, 0.5)
  for i, n in ipairs({ "small-biter", "medium-biter", "small-spitter", "medium-spitter" }) do
    local e = ent({ name = n, type = "unit", force = ef, position = { x = 2.5 + i, y = 0.5 } })
    game.tick = game.tick + 10
    damage("physical", { cause = e })
  end
  local puddle = acid(0.5, 0.5)
  game.tick = game.tick + 10
  damage("acid", { source = puddle })
  local t = event_texts("attacked")
  check(#t == 5 and has(t[5], "acid damage from the ground"), "cap: ground acid after 4 attackers is reported ("
    .. #t .. ")")
  local big = ent({ name = "big-biter", type = "unit", force = ef, position = { x = 8.5, y = 0.5 } })
  game.tick = game.tick + 10
  damage("physical", { cause = big })
  check(#event_texts("attacked") == 5, "cap: a fifth attacker within 5 s is dropped")
  game.tick = game.tick + 300
  local sb = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 3.5, y = 0.5 } })
  damage("physical", { cause = sb })
  t = event_texts("attacked")
  check(#t == 6 and has(t[6], "+1 more cause not reported"), "cap: the next event names the dropped one ('"
    .. tostring(t[6]) .. "')")
  game.tick = game.tick + 300
  damage("physical", { cause = sb })
  t = event_texts("attacked")
  check(#t == 7 and not has(t[7], "more cause"), "cap: the count is reset after it was reported")
end

do -- (CR17) the dropped-cause note counts distinct causes, not hits; ground events say so
  reset(0.5, 0.5)
  for i, n in ipairs({ "small-biter", "medium-biter", "small-spitter", "medium-spitter" }) do
    local e = ent({ name = n, type = "unit", force = ef, position = { x = 2.5 + i, y = 0.5 } })
    game.tick = game.tick + 1
    damage("physical", { cause = e })
  end
  local big = ent({ name = "big-biter", type = "unit", force = ef, position = { x = 8.5, y = 0.5 } })
  for _ = 1, 10 do
    game.tick = game.tick + 1
    damage("physical", { cause = big })
  end
  game.tick = game.tick + 300
  local sb = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 3.5, y = 0.5 } })
  damage("physical", { cause = sb })
  local t = event_texts("attacked")
  check(has(t[#t], "+1 more cause not reported"), "dropped: one attacker hitting 10 times is +1 ('" .. tostring(t[#t]) .. "')")
  local puddle = acid(0.5, 0.5)
  damage("acid", { source = puddle })
  local all = events.all()
  local last = all[#all]
  check(last.kind == "attacked" and last.ground == true, "ground: the event carries ground = true")
end

do -- (CR20) the dropped cause reported itself later is not counted in its own "+N more"
  reset(0.5, 0.5)
  for i, n in ipairs({ "small-biter", "medium-biter", "small-spitter", "medium-spitter" }) do
    local e = ent({ name = n, type = "unit", force = ef, position = { x = 2.5 + i, y = 0.5 } })
    game.tick = game.tick + 1
    damage("physical", { cause = e })
  end
  local big = ent({ name = "big-biter", type = "unit", force = ef, position = { x = 8.5, y = 0.5 } })
  game.tick = game.tick + 1
  damage("physical", { cause = big })
  game.tick = game.tick + 300
  damage("physical", { cause = big })
  local t = event_texts("attacked")
  check(has(t[#t], "big-biter") and not has(t[#t], "more cause"),
    "dropped: the dropped cause, reported later, is not counted as +1 itself ('" .. tostring(t[#t]) .. "')")
end

local function flood(n)
  local biter = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 1.5, y = 0.5 } })
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 2.5, y = 0.5 } })
  for _ = 1, n do
    game.tick = game.tick + 300
    damage("physical", { cause = biter })
    damage("acid", { cause = spitter })
  end
end

do -- (CR19) 150 job results never block acid: attacked events have their own ring
  reset(0.5, 0.5)
  for i = 1, 150 do events.push("job_done", "job #" .. i .. " done", { companion = "Tim" }) end
  local puddle = acid(0.5, 0.5)
  damage("acid", { source = puddle })
  local t = event_texts("attacked")
  check(#t == 1 and has(t[1], "acid damage from the ground"), "rings: acid reported after 150 job results")
  check(#storage.events.list == 100, "rings: the main ring is plain FIFO at 100 (" .. #storage.events.list .. ")")
end

do -- (CR19) Tim's flood never evicts Anna's attacked events nor any main-ring event
  reset(0.5, 0.5)
  events.push("attacked", "Anna ground", { companion = "Anna", ground = true })
  events.push("attacked", "Anna biter", { companion = "Anna" })
  events.push("job_failed", "Anna's job #7 failed", { companion = "Anna" })
  events.push("optional_job_failed", "Tim's optional job #8 failed", { companion = "Tim" })
  for i = 1, 5 do events.push("destroyed", "destroyed " .. i) end
  flood(80)
  local seen, tim = {}, 0
  for _, e in ipairs(events.all()) do
    seen[e.text] = true
    if e.kind == "attacked" and e.companion == "Tim" then tim = tim + 1 end
  end
  check(seen["Anna ground"] and seen["Anna biter"], "rings: Anna's attacked events survive Tim's flood")
  check(seen["Anna's job #7 failed"] and seen["Tim's optional job #8 failed"] and seen["destroyed 5"],
    "rings: job results, optional_job_failed and other events survive the flood")
  check(tim == 30, "rings: Tim's ring holds 30 (" .. tim .. ")")
end

do -- (CR19) a full ring evicts its own oldest attacker event before a ground one
  reset(0.5, 0.5)
  local puddle = acid(0.5, 0.5)
  damage("acid", { source = puddle })
  for _, ent_ in ipairs(world) do if ent_.type == "fire" then ent_.valid = false end end
  flood(40)
  local ground = false
  for _, e in ipairs(events.all()) do if e.kind == "attacked" and e.ground then ground = true end end
  check(ground, "rings: the ground event outlives 80 newer attacker events")
end

do -- (CR19) get_events since_id: both stores, in id order
  reset(0.5, 0.5)
  events.push("job_done", "a", { companion = "Tim" })
  events.push("attacked", "b", { companion = "Tim" })
  events.push("destroyed", "c")
  events.push("attacked", "d", { companion = "Anna" })
  events.push("job_done", "e", { companion = "Tim" })
  local r = events.get({ since_id = 1 })
  local texts = {}
  for _, e in ipairs(r.events) do texts[#texts + 1] = e.text end
  check(table.concat(texts, ",") == "b,c,e" and r.last_id == 5, "get: both stores, in id order, only mine ("
    .. table.concat(texts, ",") .. ")")
  storage.cursors = nil
end

do -- (CR) retiring a companion drops its throttle table: a new body of that name is reported at once
  reset(0.5, 0.5)
  local stub = package.loaded["scripts.companion"]
  package.loaded["scripts.companion"] = nil
  local real = require("scripts.companion")
  package.loaded["scripts.companion"] = stub
  local biter = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 1.5, y = 0.5 } })
  damage("physical", { cause = biter })
  real.set_context("Tim")
  real.retire()
  real.set_context(nil)
  check(storage.events.attack_by_cause and storage.events.attack_by_cause.Tim == nil, "retire: the throttle table is gone")
  check(storage.events.attacked_by == nil or storage.events.attacked_by.Tim == nil, "retire: the attacked ring is gone")
  game.tick = game.tick + 10
  damage("physical", { cause = biter })
  check(#event_texts("attacked") == 1, "retire: the new body's first hit is reported (the old ring is gone)")
end

do -- (CR2) a biter runs up mid-step: the character can still walk away from it
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local biter = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 8.5, y = 0.5 },
    prototype = { attack_parameters = { range = 1 } } })
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local ran, d_run, m0 = false, nil, nil
  for _ = 1, 400 do
    run(1)
    if not ran and #moves > 0 and dist(c.position, { x = 0.5, y = 0.5 }) >= 0.3 then
      -- right in front of it now, 1 tile ahead on its way: closer than the origin allows
      local o = { x = 0.5, y = 0.5 }
      local dd = dist(c.position, o)
      biter.position = { x = c.position.x + (c.position.x - o.x) / dd, y = c.position.y + (c.position.y - o.y) / dd }
      ran, d_run, m0 = true, 1.0, #moves + 1
    end
    if status_of(id) ~= "pending" then break end
  end
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  local st, detail = status_of(id)
  check(ran, "biter runs up: it came mid-step")
  check(dist({ x = 0.5, y = 0.5 }, biter.position) - d_run > 0.25, "biter runs up: closer than the origin allows")
  check(st == "done" and out_of_acid(c.position), "biter runs up: it still walks out (" .. tostring(detail) .. ")")
  check(closest_to(biter.position, m0) >= d_run - 1e-6, "biter runs up: it only moves away from it ("
    .. string.format("%.3f", closest_to(biter.position, m0)) .. ")")
end

do -- (CR3) carried toward a biter that stands still: from there it only moves away, never closer
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local biter = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 0.5, y = -4.5 },
    prototype = { attack_parameters = { range = 1 } } })
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local carried, d_c, m0 = false, nil, nil
  for _ = 1, 400 do
    run(1)
    if not carried and #moves > 0 then
      c.position = { x = 0.5, y = 0.2 } -- carried toward the biter: 0.3 closer than the origin
      carried, d_c, m0 = true, dist({ x = 0.5, y = 0.2 }, biter.position), #moves + 1
    end
    if status_of(id) ~= "pending" then break end
  end
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  local st, detail = status_of(id)
  check(carried and dist({ x = 0.5, y = 0.5 }, biter.position) - d_c > 0.25, "drift: carried closer than allowed")
  check(st == "done" and out_of_acid(c.position), "drift: it still walks out, away (" .. tostring(detail) .. ")")
  local closer = false
  local last_d = d_c
  for i = m0, #moves do
    local d = dist(moves[i], biter.position)
    if d < last_d - 1e-6 then closer = true end
    last_d = d
  end
  check(not closer, "drift: the distance to the biter never drops after the drift")
end

do -- (CR4) after a drift, a way that dips even a little toward the enemy is refused
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local biter = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 1.0, y = -4.5 },
    prototype = { attack_parameters = { range = 1 } } })
  local drifted = false
  water = function(p)
    if not drifted then return not (math.abs(p.x - 0.5) < 1e-6 and p.y >= 0.5 - 1e-6) end -- south first
    return not (math.abs(p.y - 0.2) < 1e-6 and p.x >= 0.5 - 1e-6) -- then only east, which dips 0.03 toward it
  end
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local d_c, m0
  for _ = 1, 400 do
    run(1)
    if not drifted and #moves > 0 then
      c.position = { x = 0.5, y = 0.2 }
      drifted, d_c, m0 = true, dist({ x = 0.5, y = 0.2 }, biter.position), #moves + 1
    end
    if status_of(id) ~= "pending" then break end
  end
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  local st, detail = status_of(id)
  check(dist({ x = 0.5, y = 0.5 }, biter.position) - d_c > 0.25, "dip: drifted below the floor")
  check(st == "failed" and has(detail, "no safe straight way out"), "dip: no way only away: fails ("
    .. tostring(detail) .. ")")
  check(closest_to(biter.position, m0) >= d_c - 1e-6, "dip: never closer after the drift")
end

do -- (CR5) carried into the gap between two belts (real belt boxes are +-0.4): it still steps out
  reset(2.0, 0.5)
  acid(2.0, 0.5)
  local b1 = ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 1.5, y = 0.5 }, half = 0.4 })
  ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 2.5, y = 0.5 }, half = 0.4 })
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local st, detail = status_of(id)
  check(st == "done" and out_of_acid(c.position), "belt gap: it steps out (" .. tostring(detail) .. ")")
  local on_b1 = false
  for i = m0, #moves do
    local p = moves[i]
    if p.x + 0.15 > 1.1 and p.x - 0.15 < 1.9 and p.y + 0.15 > 0.1 and p.y - 0.15 < 0.9 then on_b1 = true end
  end
  check(not on_b1, "belt gap: never onto the belt of the other tile")
end

do -- (CR6) an inserter on the character's tile collides: never exempt, never crossed
  reset(0.05, 0.05)
  acid(0.05, 0.05)
  local ins = ent({ name = "inserter", type = "inserter", force = pf, position = { x = 0.425, y = 0.425 }, half = 0.125,
    solid = true, prototype = { collision_mask = { layers = { object = true } } } })
  local o = { x = 0.05, y = 0.05 }
  water = function(p) -- only south-east, past the inserter's corner
    return not (math.abs((p.x - o.x) - (p.y - o.y)) < 1e-6 and p.x >= o.x - 1e-6)
  end
  local m0, b0 = #moves + 1, bumps
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local on = false
  for i = m0, #moves do
    local p = moves[i]
    if p.x + 0.2 > 0.3 and p.x - 0.2 < 0.55 and p.y + 0.2 > 0.3 and p.y - 0.2 < 0.55 then on = true end
  end
  check(not on and bumps == b0, "inserter on the tile: never walked into (bumps " .. (bumps - b0) .. ")")
  check(ins.valid, "inserter on the tile: still there")
end

do -- (CR7) standing on a curved rail (its box doesn't hold the tile's centre): it can leave it
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local rail = ent({ name = "curved-rail-b", type = "curved-rail-b", force = pf, position = { x = 2.5, y = 0.5 },
    bounding_box = { left_top = { x = 0.55, y = -1.5 }, right_bottom = { x = 4.5, y = 2.5 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local st, detail = status_of(id)
  check(st == "done" and out_of_acid(c.position), "curved rail: it leaves it (" .. tostring(detail) .. ")")
  local closer = false
  local last = dist({ x = 0.5, y = 0.5 }, rail.position)
  for k = m0, #moves do
    local p = moves[k]
    if p.x + 0.15 > 0.55 and p.y + 0.15 > -1.5 and p.y - 0.15 < 2.5 then
      if dist(p, rail.position) < last - 1e-9 then closer = true end
      last = dist(p, rail.position)
    end
  end
  check(not closer, "curved rail: only away from it while on it")
end

do -- (CR8) a lane splitter blocks like any belt
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  ent({ name = "lane-splitter", type = "lane-splitter", force = pf, position = { x = 1.5, y = 0.5 }, half = 0.4,
    prototype = { collision_mask = { layers = { transport_belt = true, item = true } } } })
  water = function(p) return math.abs(p.y - 0.5) > 1e-6 or p.x < 0.5 - 1e-6 end -- only east
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local on = false
  for i = m0, #moves do if moves[i].x + 0.15 > 1.1 then on = true end end
  check(not on, "lane splitter: never crossed")
end

-- a straight rail (a real 2x2 box) across the only free way (east)
local function rail_crossing(x0)
  x0 = x0 or 0.5
  reset(x0, 0.5)
  acid(x0, 0.5)
  ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 2.5, y = 1.0 },
    bounding_box = { left_top = { x = 1.5, y = 0.0 }, right_bottom = { x = 3.5, y = 2.0 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  water = function(p) return math.abs(p.y - 0.5) > 1e-6 or p.x < x0 - 1e-6 end
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local on = false
  for k = m0, #moves do if moves[k].x + 0.15 > 1.5 then on = true end end
  return status_of(id), select(2, status_of(id)), on
end

do -- (CR10) a rail on the only free line: never crossed, whatever trains do
  local st, detail, on = rail_crossing()
  check(st == "failed" and has(detail, "no safe straight way out") and not on, "rail on the line: refused ("
    .. tostring(detail) .. ")")
end

do -- (CR10) a diagonal step past a rail's corner: refused
  reset(0.75, 0.75)
  acid(0.75, 0.75)
  ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 2.0, y = 2.0 },
    bounding_box = { left_top = { x = 1.0, y = 1.0 }, right_bottom = { x = 3.0, y = 3.0 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  local o = { x = 0.75, y = 0.75 }
  water = function(p) return not (math.abs((p.x - o.x) - (p.y - o.y)) < 1e-6 and p.x >= o.x - 1e-6) end
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local st, detail = status_of(id)
  local on = false
  for k = m0, #moves do
    local p = moves[k]
    if p.x + 0.15 > 1.0 and p.y + 0.15 > 1.0 then on = true end
  end
  check(st == "failed" and not on, "rail corner: the diagonal past it is refused (" .. tostring(detail) .. ")")
end

do -- (CR10) in the middle of a 2x2 straight rail of a track: it steps off sideways, never along the track
  reset(1.0, 1.0)
  acid(1.0, 1.0)
  for _, x in ipairs({ -1.0, 1.0, 3.0 }) do
    ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = x, y = 1.0 },
      bounding_box = { left_top = { x = x - 1, y = 0.0 }, right_bottom = { x = x + 1, y = 2.0 } },
      prototype = { collision_mask = { layers = { rail = true } } } })
  end
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local st, detail = status_of(id)
  check(st == "done" and out_of_acid(c.position) and (c.position.y < 0 or c.position.y > 2),
    "2x2 rail: it steps off sideways (" .. tostring(detail) .. ")")
  local along = false
  for k = m0, #moves do
    local p = moves[k]
    if p.y + 0.15 > 0 and p.y - 0.15 < 2 and (p.x + 0.15 > 2 or p.x - 0.15 < 0) then along = true end
  end
  check(not along, "2x2 rail: never onto the next rail of the track")
end

do -- (CR11) near the centre of a long curved rail, the first fire-free point along the track: never ends on a rail
  reset(1.0, 0.5)
  acid(1.0, 0.5)
  ent({ name = "curved-rail-a", type = "curved-rail-a", force = pf, position = { x = 0.5, y = 0.5 },
    bounding_box = { left_top = { x = -1.0, y = 0.0 }, right_bottom = { x = 8.0, y = 1.0 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  water = function(p) return math.abs(p.y - 0.5) > 1e-6 or p.x < 1.0 - 1e-6 end -- only east, along it
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local st, detail = status_of(id)
  local on_rail = c.position.x + 0.15 > -1.0 and c.position.x - 0.15 < 8.0 and c.position.y + 0.15 > 0.0
    and c.position.y - 0.15 < 1.0
  check((st == "done" and not on_rail) or (st == "failed" and has(detail, "blocked") and c.position.x == 1.0),
    "long rail: off the rail at the end, or refused (" .. tostring(st) .. ", " .. tostring(detail) .. ", x "
    .. c.position.x .. ")")
end

do -- (CR12) on a 2x2 rail, only the diagonal free: the ray goes on past the point that still touches the rail
  reset(0.5, 0.5)
  acid(0.0, 1.0)
  ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 0.5, y = 0.5 },
    bounding_box = { left_top = { x = -0.5, y = -0.5 }, right_bottom = { x = 1.5, y = 1.5 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  local o = { x = 0.5, y = 0.5 }
  water = function(p) return not (math.abs((p.x - o.x) + (p.y - o.y)) < 1e-6 and p.x >= o.x - 1e-6) end -- only NE
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local st, detail = status_of(id)
  local D = 1 / math.sqrt(2)
  local p2 = { x = 0.5 + 2 * D, y = 0.5 - 2 * D }
  check(st == "done" and dist(c.position, p2) < 0.3, "2x2 rail diagonal: out to the 2.0 point (" .. tostring(detail)
    .. ", at " .. string.format("%.2f, %.2f", c.position.x, c.position.y) .. ")")
end

do -- (CR12) a target just past the rail's edge: the character never finishes on the rail
  reset(0.5, 0.5)
  acid(0.5, 1.05)
  ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 0.5, y = 1.0 },
    bounding_box = { left_top = { x = -5.0, y = -0.84 }, right_bottom = { x = 5.0, y = 1.0 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  water = function(p) return not (math.abs(p.x - 0.5) < 1e-6 and p.y <= 0.5 + 1e-6) end -- only north
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local st, detail = status_of(id)
  check(st == "done" and c.position.y + 0.15 < -0.84, "rail edge: it finishes off the rail (" .. tostring(detail)
    .. ", y " .. string.format("%.2f", c.position.y) .. ")")
end

do -- (CR12) out of the fire but still on its rail when every way closes: not done, it fails saying so
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 0.5, y = 1.0 },
    bounding_box = { left_top = { x = -5.0, y = -4.0 }, right_bottom = { x = 5.0, y = 1.0 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  local closed = false
  water = function(p)
    if closed then return true end
    return not (math.abs(p.x - 0.5) < 1e-6 and p.y <= 0.5 + 1e-6) -- only north
  end
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  for _ = 1, 400 do
    run(1)
    if not closed and c.position.y <= -1.0 then closed = true end
    if status_of(id) ~= "pending" then break end
  end
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  local st, detail = status_of(id)
  check(closed and st == "failed" and has(detail, "stopped on a rail"), "on its rail, way closed: fails saying so ("
    .. tostring(st) .. ", " .. tostring(detail) .. ")")
end

do -- (CR13) the swept footprint between samples: a diagonal past a rail's corner is refused
  reset(0.22, 0.5)
  acid(0.22, 0.5)
  ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 2.0, y = 0.0 },
    bounding_box = { left_top = { x = 1.0, y = -1.0 }, right_bottom = { x = 3.0, y = 1.0 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  local o = { x = 0.22, y = 0.5 }
  water = function(p) return not (math.abs((p.x - o.x) - (p.y - o.y)) < 1e-6 and p.x >= o.x - 1e-6) end -- only SE
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local on = false
  for k = m0, #moves do
    local p = moves[k]
    if p.x + 0.15 > 1.0 and p.x - 0.15 < 3.0 and p.y + 0.15 > -1.0 and p.y - 0.15 < 1.0 then on = true end
  end
  check(not on, "swept rail corner: never touched")
end

do -- (CR13) out of the fire, the rail check at the end can't be read: says so, not "on a rail"
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  water = function(p) return not (math.abs(p.x - 0.5) < 1e-6 and p.y <= 0.5 + 1e-6) end -- only north
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  for _ = 1, 400 do
    run(1)
    if not rail_scan_breaks and c.position.y <= -1.0 then rail_scan_breaks = true end
    if status_of(id) ~= "pending" then break end
  end
  rail_scan_breaks = false
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "rails") and has(detail, "couldn't") and not has(detail, "stopped on a rail"),
    "rails unreadable at the end: the read error, not rail contact (" .. tostring(detail) .. ")")
end

do -- (CR6) a rail reaching in from the neighbour tile, across the only free way: refused
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 1.8, y = 0.5 },
    bounding_box = { left_top = { x = 0.8, y = -0.5 }, right_bottom = { x = 2.8, y = 1.5 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  water = function(p) return math.abs(p.y - 0.5) > 1e-6 or p.x < 0.5 - 1e-6 end -- only east
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local st, detail = status_of(id)
  local on = false
  for k = m0, #moves do if moves[k].x + 0.15 > 0.8 then on = true end end
  check(st == "failed" and not on, "neighbour rail: not entered (" .. tostring(detail) .. ")")
end

do -- (CR3) standing at x=1.9 on belt B, belt C at x 2..3: C is never crossed
  reset(1.9, 0.5)
  acid(1.9, 0.5)
  ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 1.5, y = 0.5 }, half = 0.4 })
  ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 2.5, y = 0.5 }, half = 0.4 })
  water = function(p) return math.abs(p.y - 0.5) > 1e-6 end -- only along the line
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  run_until_done(id)
  local on_c = false
  for i = m0, #moves do
    if moves[i].x + 0.15 > 2 and moves[i].x - 0.15 < 3 then on_c = true end
  end
  check(not on_c, "belt C beside: never crossed")
end

do -- (CR3) a belt the character left is not walked onto again
  reset(0.5, 0.5)
  acid(-0.5, 0.5) -- 1 tile west: in it
  ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 0.5, y = 0.5 }, half = 0.4 })
  local foot
  water = function(p)
    if not foot then return not (math.abs(p.x - 0.5) < 1e-6 and p.y <= 0.5 + 1e-6) end -- north first
    return not (math.abs((p.x - foot.x) - (p.y - foot.y)) < 1e-6 and p.x >= foot.x - 1e-6) -- then only south-east
  end
  local id = enqueue({ type = "insert", target = { x = 0, y = 0 }, need = 1 })
  local m0
  for _ = 1, 400 do
    run(1)
    if not foot and c.position.y < -0.05 then foot = { x = c.position.x, y = c.position.y }; m0 = #moves + 1 end
    if status_of(id) ~= "pending" then break end
  end
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  check(foot ~= nil, "left belt: it got off it")
  local back = false
  for i = m0 or (#moves + 1), #moves do
    local p = moves[i]
    if p.x + 0.15 > 0 and p.x - 0.15 < 1 and p.y + 0.15 > 0 and p.y - 0.15 < 1 then back = true end
  end
  check(not back, "left belt: never walked onto it again")
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "blocked"), "left belt: off its tile it blocks like any other ("
    .. tostring(detail) .. ")")
end

do -- (CR2) carried onto the next belt tile mid-step: it still steps out; a belt farther on still blocks
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  for _, x in ipairs({ 0.5, 1.5, 2.5 }) do
    ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = x, y = 0.5 }, half = 0.4 })
  end
  local far = ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 0.5, y = -1.5 },
    half = 0.4 })
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local carried, m0 = false, nil
  for _ = 1, 400 do
    run(1)
    if not carried and current_step() and current_step().dir then
      c.position = { x = 1.5, y = 0.5 } -- the belt carried it one tile on
      carried, m0 = true, #moves + 1
    end
    if status_of(id) ~= "pending" then break end
  end
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  local st, detail = status_of(id)
  check(carried, "carried: it was carried mid-step")
  check(st == "done" and out_of_acid(c.position), "carried: it still steps out (" .. tostring(detail) .. ")")
  local on_far = false
  for i = m0 or 1, #moves do
    local p = moves[i]
    if math.abs(p.x - far.position.x) < 0.65 and math.abs(p.y - far.position.y) < 0.65 then on_far = true end
    if math.abs(p.x - 2.5) < 0.65 and math.abs(p.y - 0.5) < 0.65 then on_far = true end
  end
  check(not on_far, "carried: belts it doesn't stand on still block")
end

do -- (6) new picks don't add up the tolerance toward the fire the character started in
  -- east dips 0.24 toward the centre, then (east closed) only south-west is
  -- open, dipping another 0.19 from there: 0.43 from the origin in all
  reset(0.5, 0.5)
  local puddle = acid(1.165, 1.3) -- 1.04 from the character: in it
  local foot
  water = function(p)
    if not foot then return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end
    return not (math.abs((p.x - foot.x) + (p.y - foot.y)) < 1e-6 and p.y >= foot.y - 1e-6)
  end
  local d0 = dist({ x = 0.5, y = 0.5 }, puddle.position)
  local m0 = #moves + 1
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  for _ = 1, 400 do
    run(1)
    if not foot and c.position.x >= 1.09 then foot = { x = c.position.x, y = c.position.y } end
    if status_of(id) ~= "pending" then break end
  end
  if status_of(id) == "pending" then tasks.cancel({ task_id = id }) end
  check(foot ~= nil, "own fire: the first way was cut off on the way")
  check(closest_to(puddle.position, m0) >= d0 - 0.25 - 0.01, "own fire: never more than 0.25 closer to its centre ("
    .. (d0 - closest_to(puddle.position, m0)) .. ")")
end

do -- no body at all (dead): no guard; a job that needs none (say) still runs
  reset(0.5, 0.5)
  body_gone = true
  local id = enqueue({ type = "say", need = 1 })
  run(3)
  body_gone = false
  check(status_of(id) == "done", "no body: a queued say still speaks (" .. tostring(status_of(id)) .. ")")
end

do -- (CR13) an invalid body through the real lookup: no body, so no guard; the job's own body check decides
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  c.valid = false -- the body goes invalid while the job is queued
  run(5)
  c.valid = true
  local st, detail = status_of(id)
  check(st == "done" and not has(detail, "couldn't read my character"),
    "invalid body via lookup: the no-body branch, the guard stays out (" .. tostring(st) .. ", " .. tostring(detail) .. ")")
end

do -- the guard itself, handed an invalid object (defensive branch): hold, then fail with the reason
  reset(0.5, 0.5)
  c.valid = false
  local task = { id = 9001, type = "insert" }
  local r1, r2, r3 = step_out.guard(task, c), step_out.guard(task, c), step_out.guard(task, c)
  c.valid = true
  check(r1 == "hold" and r2 == "hold" and type(r3) == "table" and r3.status == "failed"
    and has(r3.detail, "couldn't read my character"), "invalid object at the guard: held, then failed with the reason")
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

-- ================================================================ 4. the engine on its own
-- The step-out engine works on a state its owner hands in (no job): it
-- reports what happened, the owner decides what that means (#105).
local function drive_engine(st, max)
  local holds, r = 0, nil
  for _ = 1, max or 400 do
    game.tick = game.tick + 1
    r = step_out.tick(st, c)
    engine_tick()
    if r ~= "hold" then break end
    holds = holds + 1
  end
  return r, holds
end

do -- a plain state, no job: the step-out runs and ends with a reported outcome
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local m0 = #moves + 1
  local st = step_out.new_state()
  local r, holds = drive_engine(st)
  check(holds >= 2 and type(r) == "table" and r.outcome == "out",
    "engine: a plain state steps out and reports it (" .. tostring(type(r) == "table" and r.outcome or r) .. ")")
  check(type(r) == "table" and r.label == "spitter acid" and math.abs(r.x - c.position.x) < 1e-9
    and math.abs(r.y - c.position.y) < 1e-9 and r.ticks == holds and r.cap == nil,
    "engine: the outcome names the fire, where it stands now and how long it took (" .. tostring(type(r) == "table" and r.ticks) .. " vs " .. holds .. ")")
  check(out_of_acid(c.position), "engine: the character stands clear of the acid")
  local path = {}
  for i = m0, #moves do path[#path + 1] = moves[i] end
  check(on_8_rays({ x = 0.5, y = 0.5 }, path), "engine: one straight line, as in a job")
  check(#event_texts("stepped_out") == 0, "engine: pushes no event itself (the owner words it)")
  game.tick = game.tick + 1
  check(step_out.tick(st, c) == nil, "engine: out of the fire, nothing to do")
end

do -- no way out: the engine reports the failure; the owner decides
  reset(0.5, 0.5)
  for x = -10, 10, 2 do
    for y = -10, 10, 2 do acid(x + 0.5, y + 0.5) end
  end
  local r = drive_engine(step_out.new_state())
  check(type(r) == "table" and r.outcome == "failed" and has(r.detail, "no safe straight way out")
    and has(r.detail, "fire 8"), "engine: no way out is reported (" .. tostring(type(r) == "table" and r.detail) .. ")")
  check(type(r) == "table" and r.cause == "step" and r.kind == "no_way" and type(r.why) == "table"
    and r.why.fire == 8 and r.why.enemy == 0 and r.why.blocked == 0 and r.why.unknown == 0,
    "engine: no way out is kind no_way with the refusals per kind (" .. tostring(type(r) == "table" and r.kind) .. ")")
  check(#event_texts("stepped_out") == 0, "engine: no stepped_out event on a failure")
end

do -- the body doesn't move: the way keeps closing, kind picks
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  engine_blocked = true
  local r = drive_engine(step_out.new_state(), 1000)
  engine_blocked = false
  check(type(r) == "table" and r.outcome == "failed" and r.cause == "step" and r.kind == "picks"
    and has(r.detail, "the way kept closing"), "engine: stuck is kind picks (" .. tostring(type(r) == "table" and r.kind) .. ")")
end

-- what couldn't be read is named: body and vehicle apart from ground, route and rail
local function unread_kind(st, n)
  local r
  for _ = 1, n or 5 do
    game.tick = game.tick + 1
    r = step_out.tick(st, c)
    engine_tick()
    if r ~= "hold" then break end
  end
  return type(r) == "table" and r.outcome == "failed" and r.cause == "unread" and r.kind, r
end

do -- an invalid body: held, then kind body
  reset(0.5, 0.5)
  c.valid = false
  local kind = unread_kind(step_out.new_state())
  c.valid = true
  check(kind == "body", "engine: an unreadable body is kind body (" .. tostring(kind) .. ")")
end

do -- whether it drives can't be read: kind vehicle
  reset(0.5, 0.5)
  setmetatable(c, { __index = function(_, k) if k == "vehicle" then error("vehicle unreadable") end end })
  local kind = unread_kind(step_out.new_state())
  setmetatable(c, nil)
  check(kind == "vehicle", "engine: an unreadable vehicle is kind vehicle (" .. tostring(kind) .. ")")
end

do -- the ground under it can't be read: kind scan
  reset(0.5, 0.5)
  scan_breaks = true
  local kind = unread_kind(step_out.new_state())
  scan_breaks = false
  check(kind == "scan", "engine: an unreadable ground scan is kind scan (" .. tostring(kind) .. ")")
end

do -- the enemies around can't be read mid-step: kind route
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local st = step_out.new_state()
  game.tick = game.tick + 1
  step_out.tick(st, c)
  engine_tick()
  enemy_scan_breaks = true
  local kind = unread_kind(st)
  enemy_scan_breaks = false
  check(kind == "route", "engine: an unreadable way out is kind route (" .. tostring(kind) .. ")")
end

do -- the step count in the window lives in the state: the 41st step-out reports the cap
  reset(0.5, 0.5)
  local st = step_out.new_state()
  local last
  for _ = 1, step_out.MAX_STEPS + 1 do
    c.position = { x = 0.5, y = 0.5 }
    local puddle = acid(0.5, 0.5)
    last = drive_engine(st)
    puddle.valid = false
  end
  check(type(last) == "table" and last.outcome == "out" and type(last.cap) == "table"
    and last.cap.count == step_out.MAX_STEPS, "engine: the 41st step-out still happens and reports the cap")
end

-- ================================================================ 5. idle companions (#106)
-- A companion with no active job and an empty queue (or no lane at all) is
-- checked every tick of the task loop too, and steps out under the same rules.
-- Seen from outside only: where the body goes, the events, the job results.
local function idle_lane() storage.tasks.by_companion.Tim = { queue = {}, active = nil } end
local function no_lane() storage.tasks.by_companion.Tim = nil end
local function events_of(kind)
  local out = {}
  for _, e in ipairs(events.all()) do if e.kind == kind then out[#out + 1] = e end end
  return out
end
local function nothing_in_job_status()
  local l = tasks.list({})
  return l.active == nil and #l.queued == 0
end
local function moved_since(m0) return #moves >= m0 end
local function path_from(m0)
  local p = {}
  for i = m0, #moves do p[#p + 1] = moves[i] end
  return p
end

do -- (1) an idle companion with an empty lane steps out
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local spitter = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 12.5, y = 0.5 },
    prototype = { attack_parameters = { range = 13 } } })
  idle_lane()
  local m0 = #moves + 1
  local in_status = true
  for _ = 1, 60 do
    run(1)
    if not nothing_in_job_status() then in_status = false end
  end
  check(out_of_acid(c.position) and moved_since(m0), "idle: an idle companion with an empty lane steps out")
  check(on_8_rays({ x = 0.5, y = 0.5 }, path_from(m0)), "idle: one straight line, as in a job")
  check(closest_to(spitter.position, m0) >= 12 - 0.25, "idle: never closer to the visible enemy")
  local ev = events_of("stepped_out")
  check(#ev == 1 and has(ev[1].text, "Tim moved out of spitter acid to (") and has(ev[1].text, "while idle")
    and not has(ev[1].text, "job #") and ev[1].job_id == nil and ev[1].companion == "Tim",
    "idle: stepped_out without a job id says 'while idle' (" .. tostring(ev[1] and ev[1].text) .. ")")
  check(ev[1] and has(ev[1].text, string.format("(%.1f, %.1f)", c.position.x, c.position.y)),
    "idle: the event gives the new position")
  check(in_status, "idle: the step-out never shows in job_status")
end

do -- (2) an idle companion with no lane entry at all steps out
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  no_lane()
  local m0 = #moves + 1
  run(60)
  check(out_of_acid(c.position) and moved_since(m0), "idle: a companion with no lane entry steps out")
  check(#events_of("stepped_out") == 1, "idle (no lane): one stepped_out event")
end

do -- (3) after its last job finished, the companion steps out of acid that lands then
  reset(0.5, 0.5)
  idle_lane()
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 3 })
  run_until_done(id)
  check(status_of(id) == "done", "after the last job: the job finished")
  acid(0.5, 0.5)
  local m0 = #moves + 1
  run(60)
  check(out_of_acid(c.position) and moved_since(m0), "after the last job: it steps out of fresh acid")
  local ev = events_of("stepped_out")
  check(#ev == 1 and has(ev[1].text, "while idle"), "after the last job: the event says 'while idle'")
end

-- no way out: water everywhere but the spot it stands on
local function boxed_in()
  reset(0.5, 0.5)
  local puddle = acid(0.5, 0.5)
  local open = false
  water = function(p) return not open and dist(p, { x = 0.5, y = 0.5 }) > 0.3 end
  idle_lane()
  return puddle, function() open = true end
end
local function first_refusal(max)
  for _ = 1, max or 10 do
    run(1)
    if #events_of("step_out_refused") > 0 then return events_of("step_out_refused")[1] end
  end
end

do -- (4) no way out: step_out_refused with a reason, reported once while the reason stays
  boxed_in()
  local r = first_refusal()
  check(r ~= nil and r.companion == "Tim" and r.reason == "no_way" and has(r.text, "Tim")
    and has(r.text, "while idle") and has(r.text, "no safe straight way out"),
    "refused: the event names the companion and the reason (" .. tostring(r and r.text) .. ")")
  check(r and type(r.refusals) == "table" and r.refusals.blocked == 8, "refused: the refusals per kind come along")
  check(r and has(r.text, "it keeps trying every second and reports again only if the reason changes, after it got out, or after 10 s clear of fire")
    and not has(r.text, "tries again in"), "refused: the text says it keeps trying and when it reports again")
  run(600)
  check(#events_of("step_out_refused") == 1, "refused: the same reason is reported once (" .. #events_of("step_out_refused")
    .. " in 10 s)")
end

do -- (4) the retries go on silently at the 60-tick pace: a way that opens is taken at t + 60
  local _, open = boxed_in()
  local r = first_refusal()
  local t1 = r and r.tick or game.tick
  run(130) -- two silent retries, at t + 60 and t + 120
  local t2 = t1 + 180
  open()
  local m0 = #moves + 1
  while game.tick < t2 - 1 do run(1) end
  check(not moved_since(m0), "refused: no try between the 60-tick retries")
  run(2)
  check(moved_since(m0), "refused: the silent retry at t + 180 takes the open way")
end

do -- (4) the counts flip while the kind stays (puddles and biters come and go): one report
  boxed_in()
  first_refusal()
  for i = 1, 6 do
    unknown = (i % 2 == 1) and function(p) return p.x > 0.7 end or function() return false end
    run(61)
  end
  unknown = function() return false end
  local all = events_of("step_out_refused")
  check(#all == 1, "refused: other counts of the same kind are no new reason (" .. #all .. ")")
end

do -- (4) another kind is a new reason: reported again
  boxed_in()
  first_refusal()
  enemy_scan_breaks = true -- the way out can't be checked: kind route
  run(70)
  enemy_scan_breaks = false
  local all = events_of("step_out_refused")
  check(#all == 2 and all[2].reason == "route" and has(all[2].text, "couldn't check the way out of the fire"),
    "refused: a new kind is reported again (" .. tostring(all[2] and all[2].text) .. ")")
end

do -- (4) out, and boxed in again right away for the same reason: reported again
  local puddle, open = boxed_in()
  first_refusal()
  open()
  for _ = 1, 120 do
    run(1)
    if #events_of("stepped_out") > 0 then break end
  end
  check(#events_of("stepped_out") == 1, "refused: then it gets out")
  -- boxed in again where it stands now, on the very next tick, same reason as the first time
  local here = { x = c.position.x, y = c.position.y }
  puddle.valid = false -- the old puddle is gone: the same reason as the first time (blocked 8)
  acid(here.x, here.y)
  water = function(p) return dist(p, here) > 0.3 end
  run(1)
  local all = events_of("step_out_refused")
  check(all[2] and has(all[2].text, "blocked 8") and has(all[1].text, "blocked 8"), "refused: the same reason both times")
  check(#events_of("step_out_refused") == 2, "refused: boxed in again after getting out is reported again ("
    .. #events_of("step_out_refused") .. ")")
end

do -- (4) the acid goes away by itself after a refusal, 10 s clear of fire, boxed in again: reported again
  local puddle = boxed_in()
  first_refusal()
  puddle.valid = false
  run(61 + 600) -- the retry finds no fire, and none for 600 ticks after it
  acid(0.5, 0.5)
  run(61)
  check(#events_of("step_out_refused") == 2, "refused: boxed in again after the acid left is reported again ("
    .. #events_of("step_out_refused") .. ")")
end

do -- (1 of the review) refused retries are no step-outs: they don't count toward the cap
  local _, open = boxed_in()
  first_refusal()
  run(45 * 60) -- 45 silent retries within the 60 s window
  open()
  run(120)
  local ev = events_of("stepped_out")
  check(#ev == 1 and has(ev[1].text, "moved out of spitter acid") and has(ev[1].text, "while idle") and not ev[1].capped,
    "cap: refusals don't count, the step-out after them is a plain one (" .. tostring(ev[1] and ev[1].text) .. ")")
end

do -- (4) a way that opens is taken at the next try, not before (the fire stayed the same)
  local _, open = boxed_in()
  local r = first_refusal()
  local t1 = r and r.tick or game.tick
  open()
  local p0, m0 = { x = c.position.x, y = c.position.y }, #moves + 1
  while game.tick < t1 + 59 do
    -- the puddle keeps burning it right where it stands: no new spot, no change
    damage("acid", { source = nil })
    hazards.record_hit(c, "acid-splash-fire-spitter-small")
    run(1)
  end
  check(dist(c.position, p0) < 1e-9 and not moved_since(m0), "refused: hits on the same spot don't count as a change")
  run(30)
  check(out_of_acid(c.position) and #events_of("stepped_out") == 1, "refused: the try after 60 ticks steps out")
end

do -- (4) a different set of fires: tried again at once
  local _, open = boxed_in()
  local r = first_refusal()
  local t1 = r and r.tick or game.tick
  open()
  acid(0.8, 0.5) -- a new puddle reaching where it stands
  local m0 = #moves + 1
  run(2)
  check(moved_since(m0) and game.tick < t1 + 60, "refused: a new puddle under it is a change, it tries at once")
  run(40)
  check(out_of_acid(c.position), "refused: then it steps out")
end

do -- (4) a fire hit at a new spot: tried again at once (the body itself doesn't move)
  local _, open = boxed_in()
  local r = first_refusal()
  local t1 = r and r.tick or game.tick
  open()
  -- a hit recorded 1.5 tiles off (the body stands where it stood)
  local stood = c.position
  c.position = { x = 0.5, y = 2.0 }
  hazards.record_hit(c, "acid-splash-fire-spitter-small")
  c.position = stood
  local m0 = #moves + 1
  run(2)
  check(moved_since(m0) and game.tick < t1 + 60, "refused: a hit at a new spot is a change, it tries at once")
end

do -- (4) drifting (a belt) with no new hit and the same fires is no change
  local _, open = boxed_in()
  local r = first_refusal()
  local t1 = r and r.tick or game.tick
  open()
  c.position = { x = 1.6, y = 0.5 } -- carried 1.1 tiles: still in the same puddle, no hit
  local m0 = #moves + 1
  while game.tick < t1 + 59 do run(1) end
  check(not moved_since(m0), "refused: drift alone is no change (no early try)")
end

do -- (4) the fire around can't be read during the wait: no change, the wait runs out
  local _, open = boxed_in()
  local r = first_refusal()
  local t1 = r and r.tick or game.tick
  open()
  acid(0.8, 0.5) -- would be a change, but the scan can't see it
  perceive_breaks = true
  local m0 = #moves + 1
  while game.tick < t1 + 59 do run(1) end
  perceive_breaks = false
  check(not moved_since(m0) and #events_of("step_out_refused") == 1,
    "refused: an unreadable situation is no change (no early try)")
end

do -- (5) a companion in a vehicle does not step out while idle
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  c.vehicle = { name = "car" }
  idle_lane()
  local m0 = #moves + 1
  run(60)
  c.vehicle = nil
  check(not moved_since(m0) and #events_of("stepped_out") == 0 and #events_of("step_out_refused") == 0,
    "vehicle: an idle driver doesn't step out, no event")
end

do -- (5) whether it drives can't be read: it gives up quietly, no event
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  idle_lane()
  setmetatable(c, { __index = function(_, k) if k == "vehicle" then error("vehicle unreadable") end end })
  local m0 = #moves + 1
  run(20)
  setmetatable(c, nil)
  check(not moved_since(m0) and #events_of("step_out_refused") == 0 and #events_of("stepped_out") == 0,
    "vehicle unreadable: no move, no event")
end

do -- (6) the rate cap while idle: one summary event, and it keeps stepping out
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  idle_lane()
  -- read as the agent does, as they come (the companion's own ring keeps the newest 30)
  local arrived, last_id = {}, 0
  local function read_new()
    for _, e in ipairs(events.all()) do
      if e.id > last_id then
        last_id = e.id
        if e.kind == "stepped_out" then arrived[#arrived + 1] = e end
      end
    end
  end
  local done_steps, prev = 0, { x = c.position.x, y = c.position.y }
  for _ = 1, 3000 do
    run(1)
    read_new()
    local still = dist(prev, c.position) < 1e-9
    prev = { x = c.position.x, y = c.position.y }
    if still and out_of_acid(c.position) then
      done_steps = done_steps + 1
      if done_steps >= 46 then break end
      c.position = { x = 0.5, y = 0.5 } -- back into the same puddle
      prev = { x = 0.5, y = 0.5 }
    end
  end
  local single, summary = 0, {}
  for _, e in ipairs(arrived) do
    if e.capped then summary[#summary + 1] = e else single = single + 1 end
  end
  check(done_steps == 46, "cap: it keeps stepping out past 40 (" .. done_steps .. ")")
  check(single == 40 and #summary == 1, "cap: 40 single events and one summary (" .. single .. ", " .. #summary .. ")")
  check(summary[1] and has(summary[1].text, "while idle") and has(summary[1].text, "41 times")
    and has(summary[1].text, "keeps stepping out"), "cap: the summary says so (" .. tostring(summary[1]
    and summary[1].text) .. ")")
  check(#events_of("step_out_refused") == 0, "cap: no refusal")
end

do -- (7) respawn mid step-out: the new body starts fresh
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  idle_lane()
  run(3)
  c.unit_number = c.unit_number + 5000 -- a new body, mid-step
  c.position = { x = 0.5, y = 0.5 }
  run(60)
  check(out_of_acid(c.position) and #events_of("stepped_out") == 1, "respawn: the new body steps out")
  -- a refusal of the old body doesn't hold the new one back
  local _, open = boxed_in()
  local r = first_refusal()
  local t1 = r and r.tick or game.tick
  open()
  c.unit_number = c.unit_number + 5000
  local m0 = #moves + 1
  run(2)
  check(moved_since(m0) and game.tick < t1 + 60, "respawn: the old body's refusal doesn't hold the new one")
end

do -- (8) never toward an enemy whose range covers it: refused, not closer
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local worm = ent({ name = "medium-worm-turret", type = "turret", force = ef, position = { x = 20.5, y = 0.5 },
    prototype = { attack_parameters = { range = 25 } } })
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end -- only toward the worm
  idle_lane()
  local m0 = #moves + 1
  run(30)
  local r = events_of("step_out_refused")[1]
  check(closest_to(worm.position, m0) >= 20 - 0.25 - 1e-6, "idle enemy: never toward the worm")
  check(r and has(r.text, "enemy ") and not has(r.text, "enemy 0"), "idle enemy: refused with the enemy count (" .. tostring(r and r.text) .. ")")
end

do -- (8) never onto unknown ground, water or our own chest and belt
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  unknown = function(p) return p.x < 0 end
  water = function(p) return p.y < 0 end
  local chest = ent({ name = "steel-chest", type = "container", force = pf, position = { x = 2.5, y = 2.5 }, half = 0.5,
    solid = true })
  local belt = ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 0.5, y = 3 },
    half = 0.4 })
  idle_lane()
  local m0 = #moves + 1
  run(60)
  local bad = false
  for i = m0, #moves do
    local p = moves[i]
    if p.x < -0.2 or p.y < -0.2 then bad = true end
    for _, e in ipairs({ chest, belt }) do
      if math.abs(p.x - e.position.x) < 0.7 and math.abs(p.y - e.position.y) < 0.7 then bad = true end
    end
  end
  check(out_of_acid(c.position) and not bad, "idle own entities: out, never onto unknown, water, chest or belt")
end

do -- (8) a rail on the only free line: never crossed, refused
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 2.5, y = 1.0 },
    bounding_box = { left_top = { x = 1.5, y = 0.0 }, right_bottom = { x = 3.5, y = 2.0 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  water = function(p) return math.abs(p.y - 0.5) > 1e-6 or p.x < 0.5 - 1e-6 end
  idle_lane()
  local m0 = #moves + 1
  run(30)
  local on = false
  for k = m0, #moves do if moves[k].x + 0.15 > 1.5 then on = true end end
  local r = events_of("step_out_refused")[1]
  check(not on and r and has(r.text, "no safe straight way out"), "idle rail: never onto it, refused ("
    .. tostring(r and r.text) .. ")")
end

do -- (9) no walk back after the acid is gone
  reset(0.5, 0.5)
  local puddle = acid(0.5, 0.5)
  idle_lane()
  run(60)
  local p1 = { x = c.position.x, y = c.position.y }
  check(out_of_acid(p1), "no return: it stepped out")
  puddle.valid = false
  local m0 = #moves + 1
  run(300)
  check(not moved_since(m0) and dist(c.position, p1) < 1e-9, "no return: it stays where it stepped to")
end

do -- (10) a job queued mid step-out runs; its guard starts from scratch (interim rule until #107)
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  idle_lane()
  run(4)
  check(dist(c.position, { x = 0.5, y = 0.5 }) > 0.1, "takeover: an idle step-out is under way")
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  local t_q = game.tick
  check(run_until_done(id, 120) == "done", "takeover: the queued job runs and finishes ("
    .. tostring(select(2, status_of(id))) .. ")")
  check(out_of_acid(c.position), "takeover: it stands out of the acid")
  local ev = events_of("stepped_out")
  check(#ev == 1 and has(ev[1].text, "job #" .. id .. " (insert) goes on") and not has(ev[1].text, "while idle"),
    "takeover: the job's guard reports the step, no idle event (" .. tostring(ev[1] and ev[1].text) .. ")")
  check(ev[1] and ev[1].ticks <= ev[1].tick - t_q, "takeover: the guard counted from its own start ("
    .. tostring(ev[1] and ev[1].ticks) .. ")")
  -- the dropped idle step-out doesn't come back once the job is done
  local m0 = #moves + 1
  run(120)
  check(not moved_since(m0) and #events_of("stepped_out") == 1,
    "takeover: after the job, the old idle step-out doesn't resume")
end

do -- (5 of the review) a job drops the whole idle state: an old refusal wait doesn't delay the check after it
  local _, open = boxed_in()
  local r = first_refusal()
  local t1 = r and r.tick or game.tick
  open()
  local id = enqueue({ type = "walk_to", target = { x = 0.5, y = 0.5 }, need = 1 }) -- left alone by the guard
  local m0 = #moves + 1
  run(4)
  check(status_of(id) == "done", "job drops idle: the job ran")
  check(moved_since(m0) and game.tick < t1 + 60, "job drops idle: the old refusal wait is gone, it steps out at once")
end

do -- (7 of the review) stopped on a rail while idle: no retry promised, told to move it off, once
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 0.5, y = 1.0 },
    bounding_box = { left_top = { x = -5.0, y = -4.0 }, right_bottom = { x = 5.0, y = 1.0 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  local closed = false
  water = function(p)
    if closed then return true end
    return not (math.abs(p.x - 0.5) < 1e-6 and p.y <= 0.5 + 1e-6) -- only north
  end
  idle_lane()
  for _ = 1, 400 do
    run(1)
    if not closed and c.position.y <= -1.0 then closed = true end
    if #events_of("step_out_refused") > 0 then break end
  end
  run(300)
  local all = events_of("step_out_refused")
  check(#all == 1 and all[1].reason == "on_rail" and has(all[1].text, "stands on a rail")
    and has(all[1].text, "move it off") and not has(all[1].text, "keeps trying") and not has(all[1].text, "tries again"),
    "idle on a rail: says it stands on a rail and to move it off, once (" .. #all .. ", "
    .. tostring(all[1] and all[1].text) .. ")")
end

do -- (6 of the review) an error in the idle check is reported, once per reason
  reset(0.5, 0.5)
  idle_lane()
  local real = step_out.idle
  -- like in the game: the error carries the mod's script path and line
  step_out.idle = function() error("__factorio-mcp__/scripts/actions/step_out.lua:12: idle broke", 0) end
  run(200)
  step_out.idle = real
  local all = events_of("step_out_refused")
  check(#all == 1 and all[1].reason == "error" and has(all[1].text, "idle broke")
    and not has(all[1].text, "__factorio-mcp__") and not has(all[1].text, ".lua:"),
    "idle error: one step_out_refused with the cleaned error (" .. #all .. ", " .. tostring(all[1] and all[1].text) .. ")")
end

do -- (6 of the review) an error while a job drops the idle state: reported once, the step is released
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  idle_lane()
  run(4) -- an idle step under way
  local real = step_out.idle_drop
  step_out.idle_drop = function() error("drop broke") end
  local id = enqueue({ type = "wait_until", need = 100 })
  run(200)
  step_out.idle_drop = real
  local all = events_of("step_out_refused")
  check(#all == 1 and all[1].reason == "error" and has(all[1].text, "drop broke"),
    "drop error: reported once (" .. #all .. ")")
  run(5)
  check(status_of(id) == "done", "drop error: the job still ran")
  local m0 = #moves + 1
  run(120)
  check(not moved_since(m0) and #events_of("stepped_out") == 1, "drop error: the old idle step was released, no resume")
end

do -- (r2-1) repeated failed tries under an enemy never creep toward it: one anchor per fire episode
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local worm = ent({ name = "big-worm-turret", type = "turret", force = ef, position = { x = 5.5, y = -39.5 },
    prototype = { attack_parameters = { range = 48 } } })
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end -- only east
  idle_lane()
  local d0 = dist({ x = 0.5, y = 0.5 }, worm.position)
  local m0 = #moves + 1
  local last, spoils = { x = c.position.x, y = c.position.y }, 0
  for _ = 1, 6000 do
    run(1)
    -- acid keeps landing right behind it whenever it got clear: it never gets out for good
    if spoils < 80 and out_of_acid(c.position) and dist(c.position, last) > 0.5 then
      acid(c.position.x - 0.3, c.position.y)
      last, spoils = { x = c.position.x, y = c.position.y }, spoils + 1
    end
  end
  check(spoils >= 1, "anchor: acid landed again (" .. spoils .. ")")
  local r = events_of("step_out_refused")[1]
  check(r and has(r.text, "enemy "), "anchor: the way on toward the worm is refused (" .. tostring(r and r.text) .. ")")
  check(closest_to(worm.position, m0) >= d0 - 0.25 - 0.01, "anchor: never more than 0.25 closer to the worm than "
    .. "at the episode's first try (" .. string.format("%.2f", d0 - closest_to(worm.position, m0)) .. " closer)")
end

do -- (r2-1) a new episode (no fire found in between) anchors afresh where it starts
  reset(0.5, 0.5)
  local p1 = acid(0.5, 0.5)
  ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 20.5, y = -2 },
    prototype = { attack_parameters = { range = 1 } } })
  idle_lane()
  run(60)
  check(out_of_acid(c.position) and #events_of("stepped_out") == 1, "anchor: first episode out")
  p1.valid = false
  run(605) -- no fire found for 600 ticks in a row: the episode is over
  -- carried much closer to the spitter (a belt), then acid again; only north is open, which dips
  -- 0.2 toward the spitter: allowed against the new episode's start, not against the old one
  c.position = { x = 5.5, y = 0.5 }
  water = function(p) return not (math.abs(p.x - 5.5) < 1e-6 and p.y <= 0.5 + 1e-6) end
  acid(5.5, 0.5)
  run(60)
  check(#events_of("stepped_out") == 2 and out_of_acid(c.position) and c.position.y < 0,
    "anchor: the new episode is measured from where it began (" .. tostring((events_of("step_out_refused")[1] or {}).text)
    .. ")")
end

do -- (r2-2) idle events go to the companion's own ring: they never evict another companion's job result
  reset(0.5, 0.5)
  events.push("job_done", "Anna's job #5 done", { companion = "Anna", job_id = 5 })
  acid(0.5, 0.5)
  idle_lane()
  local seen, prev = 0, { x = c.position.x, y = c.position.y }
  local next_back
  for _ = 1, 20000 do
    run(1)
    local still = dist(prev, c.position) < 1e-9
    prev = { x = c.position.x, y = c.position.y }
    if still and out_of_acid(c.position) and not next_back then next_back = game.tick + 80 end
    if next_back and game.tick >= next_back then
      seen, next_back = seen + 1, nil
      if seen >= 105 then break end
      c.position = { x = 0.5, y = 0.5 } -- back into the puddle, about 40 a minute at most
      prev = { x = 0.5, y = 0.5 }
    end
  end
  local idle_n, anna = 0, false
  for _, e in ipairs(events.all()) do
    if e.kind == "stepped_out" then idle_n = idle_n + 1 end
    if e.text == "Anna's job #5 done" then anna = true end
  end
  check(seen >= 105, "rings: 105 idle step-outs (" .. seen .. ")")
  check(anna, "rings: Anna's job result survives Tim's idle step-outs")
  check(idle_n >= 1 and #storage.events.list < 100, "rings: Tim's idle events don't fill the main ring ("
    .. #storage.events.list .. ")")
  local r = events.get({ since_id = 0 })
  local got = 0
  for _, e in ipairs(r.events) do if e.kind == "stepped_out" then got = got + 1 end end
  check(got >= 1, "rings: get_events still hands Tim his idle step-outs (" .. got .. ")")
  storage.cursors = nil
end

do -- (r2-5, r2-7) an error inside the engine is an error, not unreadable ground; once, retried every 60 ticks
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  idle_lane()
  local real, calls = step_out.tick, 0
  step_out.tick = function()
    calls = calls + 1
    error("__factorio-mcp__/scripts/actions/step_out.lua:700: engine broke", 0)
  end
  run(200)
  step_out.tick = real
  local all = events_of("step_out_refused")
  check(#all == 1 and all[1].reason == "error" and has(all[1].text, "engine broke")
    and not has(all[1].text, "couldn't check the ground"), "engine error: reported as an error, once ("
    .. #all .. ", " .. tostring(all[1] and all[1].text) .. ")")
  check(calls >= 3 and calls <= 4, "engine error: tried again only every 60 ticks (" .. calls .. " tries in 200 ticks)")
end

do -- (r2-6) an error while a job drops the idle state says so, not "while idle"
  reset(0.5, 0.5)
  idle_lane()
  local real = step_out.idle_drop
  step_out.idle_drop = function() error("__factorio-mcp__/scripts/actions/step_out.lua:9: drop broke", 0) end
  local id = enqueue({ type = "wait_until", need = 5 })
  run(10)
  step_out.idle_drop = real
  local all = events_of("step_out_refused")
  check(#all == 1 and has(all[1].text, "a job took over") and not has(all[1].text, "while idle")
    and status_of(id) == "done", "drop error: the text fits a companion with a job (" .. tostring(all[1] and all[1].text)
    .. ")")
end

do -- (r3-1) spits after every successful step-out: the anchor holds, no creep toward the worm
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local worm = ent({ name = "big-worm-turret", type = "turret", force = ef, position = { x = 5.5, y = -39.5 },
    prototype = { attack_parameters = { range = 48 } } })
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x > 0.4) end -- only east
  idle_lane()
  local d0 = dist({ x = 0.5, y = 0.5 }, worm.position)
  local m0 = #moves + 1
  local spits, still, prev = 0, 0, { x = c.position.x, y = c.position.y }
  for _ = 1, 8000 do
    run(1)
    if dist(prev, c.position) < 1e-9 then still = still + 1 else still = 0 end
    prev = { x = c.position.x, y = c.position.y }
    -- out and standing for half a second: the spitter's next puddle lands right under it
    if still >= 30 and out_of_acid(c.position) and spits < 40 then
      acid(c.position.x, c.position.y)
      spits, still = spits + 1, 0
    end
  end
  check(spits >= 1 and #events_of("stepped_out") >= 1, "anchor across spits: it stepped out and was spat on again ("
    .. spits .. ")")
  local r = events_of("step_out_refused")[1]
  check(r and has(r.text, "enemy "), "anchor across spits: the next step on toward the worm is refused ("
    .. tostring(r and r.text) .. ")")
  check(closest_to(worm.position, m0) >= d0 - 0.25 - 0.01, "anchor across spits: never more than 0.25 closer than "
    .. "where the first spit hit it (" .. string.format("%.2f", d0 - closest_to(worm.position, m0)) .. " closer)")
end

do -- (r3-2) the anchor never loosens the step's own rule: an enemy near the current spot, far from the anchor
  local _, _ = boxed_in() -- the episode's anchor: (0.5, 0.5)
  ent({ name = "small-biter", type = "unit", force = ef, position = { x = 0.5, y = -5 },
    prototype = { attack_parameters = { range = 1 } } }) -- the nearest enemy seen from the anchor
  local e = ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 17.5, y = 0.5 },
    prototype = { attack_parameters = { range = 1 } } }) -- far from the anchor, out of its range there
  first_refusal()
  -- still in the same episode: carried onto another puddle, 7 tiles from the spitter, only east open
  c.position = { x = 10.5, y = 0.5 }
  acid(10.5, 0.5)
  water = function(p) return not (math.abs(p.y - 0.5) < 1e-6 and p.x >= 10.5 - 1e-6) end
  local m0 = #moves + 1
  run(60)
  check(closest_to(e.position, m0) >= 7 - 0.25 - 1e-6, "anchor and own origin: never more than 0.25 closer to the "
    .. "enemy nearest now (" .. string.format("%.2f", 7 - closest_to(e.position, m0)) .. " closer)")
end

do -- (r3-4) an error on the 2nd tick of every step is reported once
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  idle_lane()
  local real, n = step_out.tick, 0
  step_out.tick = function(st, body, sb)
    n = n + 1
    if n % 2 == 0 then error("__factorio-mcp__/scripts/actions/step_out.lua:700: second tick broke", 0) end
    return real(st, body, sb)
  end
  run(400)
  step_out.tick = real
  local all = events_of("step_out_refused")
  check(n >= 6 and #all == 1, "error mid-step: reported once (" .. #all .. " reports, " .. n .. " ticks tried)")
end

do -- (r3-5) non-routine events in the companion ring survive a flood of routine idle step-outs
  reset(0.5, 0.5)
  events.push_own("step_out_refused", "rail", { companion = "Tim", reason = "on_rail", cause = "step" })
  events.push_own("step_out_refused", "error", { companion = "Tim", reason = "error", cause = "error" })
  events.push_own("step_out_refused", "no way", { companion = "Tim", reason = "no_way", cause = "step" })
  events.push_own("stepped_out", "summary", { companion = "Tim", capped = { count = 41, seconds = 50 } })
  events.push("attacked", "ground", { companion = "Tim", ground = true })
  for i = 1, 60 do events.push_own("stepped_out", "routine " .. i, { companion = "Tim", routine = true }) end
  local seen = {}
  for _, e in ipairs(events.all()) do seen[e.text] = true end
  check(seen.rail and seen.error and seen["no way"] and seen.summary and seen.ground,
    "ring: refusals, the cap summary and a ground attack outlive 60 routine step-outs")
end

do -- (r3-3) the idle path marks only plain step-outs routine: refusals and the cap summary are not
  boxed_in()
  local r = first_refusal(80) -- past the wait an earlier case's internal error left for this name
  check(r and not r.routine, "routine: a refusal is not routine")
end

do -- (r4-1) spits 2.5 s apart (the fire flickers between them): the refusal is reported once
  reset(0.5, 0.5)
  water = function(p) return dist(p, { x = 0.5, y = 0.5 }) > 0.3 end -- boxed in
  idle_lane()
  for i = 1, 12 do
    hazards.record_hit(c, "acid-splash-fire-spitter-small") -- a spit lands on it, felt for 30 ticks
    run(150)
  end
  local all = events_of("step_out_refused")
  check(#all == 1, "flicker: one refusal across 12 spits 150 ticks apart (" .. #all .. ")")
end

do -- (r4-1) clear of fire for 10 s, then boxed in again: reported again
  reset(0.5, 0.5)
  water = function(p) return dist(p, { x = 0.5, y = 0.5 }) > 0.3 end
  idle_lane()
  hazards.record_hit(c, "acid-splash-fire-spitter-small")
  run(700)
  hazards.record_hit(c, "acid-splash-fire-spitter-small")
  run(5)
  check(#events_of("step_out_refused") == 2, "calm: after 10 s without fire the same refusal is news again ("
    .. #events_of("step_out_refused") .. ")")
end

do -- (r4-2) ground attacks never evict a refusal from the companion ring
  reset(0.5, 0.5)
  events.push_own("step_out_refused", "refused once", { companion = "Tim", reason = "no_way", cause = "step" })
  events.push_own("stepped_out", "summary once", { companion = "Tim", capped = { count = 41, seconds = 50 } })
  for i = 1, 45 do events.push("attacked", "ground " .. i, { companion = "Tim", ground = true }) end
  local seen = {}
  for _, e in ipairs(events.all()) do seen[e.text] = true end
  check(seen["refused once"] and seen["summary once"] and seen["ground 45"],
    "ring: a refusal and the cap summary outlive 45 ground attacks")
end

do -- (cr-1) in and out of a vehicle during the refusal wait: the episode is over, the same refusal is news again
  boxed_in()
  local r = first_refusal()
  local t1 = r and r.tick or game.tick
  c.vehicle = { name = "car" }
  run(3)
  c.vehicle = nil
  run(10)
  check(game.tick < t1 + 60 and #events_of("step_out_refused") == 2,
    "vehicle in the wait: the same refusal is reported again (" .. #events_of("step_out_refused") .. ")")
end

do -- (cr-1) in and out of a vehicle during the refusal wait: the old anchor is gone
  boxed_in() -- anchor (0.5, 0.5)
  ent({ name = "small-spitter", type = "unit", force = ef, position = { x = 20.5, y = -2 },
    prototype = { attack_parameters = { range = 1 } } })
  first_refusal()
  c.vehicle = { name = "car" }
  run(3)
  c.vehicle = nil
  -- carried closer to the spitter, acid again, only north open: 0.2 toward it from here
  c.position = { x = 5.5, y = 0.5 }
  water = function(p) return not (math.abs(p.x - 5.5) < 1e-6 and p.y <= 0.5 + 1e-6) end
  acid(5.5, 0.5)
  run(60)
  check(out_of_acid(c.position) and c.position.y < 0, "vehicle in the wait: measured from the new episode, not the "
    .. "old anchor (" .. tostring((events_of("step_out_refused")[2] or {}).text) .. ")")
end

-- an internal error on the next engine tick, then the engine as usual
local function one_engine_error()
  local real = step_out.tick
  step_out.tick = function()
    step_out.tick = real
    error("__factorio-mcp__/scripts/actions/step_out.lua:700: once", 0)
  end
end

do -- (cr-2) a new body within the error wait steps out at once
  reset(0.5, 0.5)
  idle_lane()
  run(70) -- past any earlier case's wait
  one_engine_error()
  run(1)
  local t_err = game.tick
  check(#events_of("step_out_refused") == 1, "error wait: the error was reported")
  c.unit_number = c.unit_number + 5000 -- respawned
  acid(0.5, 0.5)
  local m0 = #moves + 1
  run(5)
  check(moved_since(m0) and game.tick < t_err + 60, "error wait: the new body steps out at once")
end

do -- (cr-2) a job within the error wait: the idle check after it is not delayed
  reset(0.5, 0.5)
  idle_lane()
  run(70)
  one_engine_error()
  run(1)
  local t_err = game.tick
  local id = enqueue({ type = "walk_to", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(2)
  check(status_of(id) == "done", "error wait: the job ran")
  acid(0.5, 0.5)
  local m0 = #moves + 1
  run(5)
  check(moved_since(m0) and game.tick < t_err + 60, "error wait: after the job the idle check runs at once")
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
