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
  body_gone = false
  engine_blocked = false
  storage.events = { list = {}, next_id = 1 }
  storage.hazard_hits = nil
  c = { valid = true, name = "character", type = "character", force = pf, surface = surface,
    position = { x = x or 0.5, y = y or 0.5 }, reach_distance = 10, health = 200, max_health = 250,
    unit_number = 1, char_name = "Tim", character_running_speed = 0.15 }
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
  get = function() if body_gone then return nil end return c end,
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
      local okp = pcall(function() return e.position end)
      if not okp then
        if e.valid and e.force == force then out[#out + 1] = e end
      elseif e.valid and not unknown(e.position) then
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

do -- an earlier melee event doesn't swallow acid: one event per 5 s, naming every cause
  reset(0.5, 0.5)
  local biter = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 1.5, y = 0.5 } })
  damage("physical", { cause = biter })
  local puddle = acid(0.5, 0.5)
  damage("acid", { source = puddle, cause = nil })
  local t = event_texts("attacked")
  check(#t == 1, "event: acid after melee within 5 s joins the same event (" .. #t .. ")")
  check(has(t[1], "Tim is being attacked") and has(t[1], "physical damage from small-biter")
    and has(t[1], "acid damage from the ground (spitter acid)"), "event: both causes named ('" .. tostring(t[1]) .. "')")
  damage("physical", { cause = biter })
  check(#event_texts("attacked") == 1, "event: melee again within 5 s adds nothing")
end

do -- five causes within 5 s: one event naming all five
  reset(0.5, 0.5)
  local puddle = acid(0.5, 0.5)
  damage("acid", { source = puddle })
  for i, n in ipairs({ "small-biter", "medium-biter", "small-spitter", "big-biter" }) do
    local e = ent({ name = n, type = "unit", force = ef, position = { x = 2.5 + i, y = 0.5 } })
    game.tick = game.tick + 50
    damage(i % 2 == 0 and "acid" or "physical", { cause = e })
  end
  local t = event_texts("attacked")
  check(#t == 1, "event: five causes in 5 s make one event (" .. #t .. ")")
  local all = #t == 1
  for _, n in ipairs({ "the ground (spitter acid)", "small-biter", "medium-biter", "small-spitter", "big-biter" }) do
    if not has(t[1], n) then all = false end
  end
  check(all, "event: it names all five ('" .. tostring(t[1]) .. "')")
end

do -- a cause after the event was read: in the next event, 5 s after the last (never lost, never more often)
  reset(0.5, 0.5)
  local biter = ent({ name = "small-biter", type = "unit", force = ef, position = { x = 1.5, y = 0.5 } })
  damage("physical", { cause = biter })
  storage.cursors = { Tim = { events = storage.events.next_id - 1 } } -- Tim has read it
  local puddle = acid(0.5, 0.5)
  game.tick = game.tick + 10
  damage("acid", { source = puddle })
  check(#event_texts("attacked") == 1, "event: no second event within the window")
  game.tick = game.tick + 200
  events.flush_combat()
  check(#event_texts("attacked") == 1, "event: still none before the window ends")
  game.tick = game.tick + 100
  events.flush_combat()
  local t = event_texts("attacked")
  check(#t == 2 and has(t[2], "acid damage from the ground") and not has(t[2], "small-biter"),
    "event: the new cause comes with the next window ('" .. tostring(t[2]) .. "')")
  storage.cursors = nil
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

do -- a fire whose position can't be read: counted, never placed at a made-up spot
  reset(0.5, 0.5)
  local f = { name = "fire-flame", type = "fire", force = pf, valid = true, unit_number = 999, surface = surface,
    bounding_box = { left_top = { x = 0.4, y = 0.4 }, right_bottom = { x = 0.6, y = 0.6 } } }
  setmetatable(f, { __index = function(_, k) if k == "position" then error("position unreadable") end end })
  world[#world + 1] = f
  acid(4.5, 0.5, { force = pf })
  local hz = hazards.scan(c)
  check(hz.count == 2 and hz.position_unknown == 1, "unknown position: counted and flagged")
  check(hz.nearest_distance == 4, "unknown position: the nearest distance is the nearest KNOWN one ("
    .. tostring(hz.nearest_distance) .. ")")
  local unk
  for _, e in ipairs(hz.fires) do if e.position_unknown then unk = e end end
  check(unk and unk.x == nil and unk.distance == nil, "unknown position: no coordinates, no distance")
  check(hz.standing_in and hz.standing_in.position_unknown and hz.standing_in.x == nil,
    "unknown position: standing in it says so, without coordinates")
end

-- ================================================================ 3. stepping out
-- One straight walk in one of the 8 directions (step_out.lua header).
local function enqueue(task)
  return tasks.enqueue({ task = task }).task_id
end
local function active() return storage.tasks.by_companion.Tim.active end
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
    half = 0.5 })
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
    local s = active() and active()._hazard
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
  local s = active()._hazard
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
  check(task and task._hazard ~= nil, "cancel: a step is under way")
  tasks.on_tick() -- the guard sets walking for this tick ...
  game.tick = game.tick + 1
  tasks.cancel({ task_id = id }) -- ... and the cancel comes in the same tick
  check(task._hazard == nil and not (c.walking_state and c.walking_state.walking),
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

do -- (3) fresh puddles landing on a companion that stands still never count: the wait job finishes
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "wait_until", need = 20 * 60 })
  local seen, spat, next_spit = 0, 1, nil
  for _ = 1, 20 * 60 + 200 do
    run(1)
    local n = #event_texts("stepped_out")
    if n > seen then
      seen = n
      next_spit = game.tick + 120 -- the spitter's next puddle lands right where it stands
    end
    if next_spit and game.tick >= next_spit and spat < 8 then
      acid(c.position.x, c.position.y)
      spat, next_spit = spat + 1, nil
    end
    if status_of(id) ~= "pending" then break end
  end
  local st, detail = status_of(id)
  check(spat == 8 and seen == 8, "fresh puddles: 8 puddles, 8 step-outs (" .. spat .. ", " .. seen .. ")")
  check(st == "done", "fresh puddles: the wait job finishes, no cap (" .. tostring(detail) .. ")")
end

do -- (3) the runner moved on, then a fresh puddle lands there: no re-entry either
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "wait_until", need = 20 * 60 })
  local seen, spat, next_spit = 0, 1, nil
  for _ = 1, 20 * 60 + 200 do
    run(1)
    local n = #event_texts("stepped_out")
    if n > seen then
      seen = n
      next_spit = game.tick + 120
    end
    if next_spit and game.tick >= next_spit and spat < 8 then
      c.position = { x = c.position.x + 1, y = c.position.y } -- moved a tile, onto clean ground
      acid(c.position.x, c.position.y)
      spat, next_spit = spat + 1, nil
    end
    if status_of(id) ~= "pending" then break end
  end
  local st, detail = status_of(id)
  check(spat == 8 and seen == 8, "moved, then fresh puddles: 8 step-outs (" .. spat .. ", " .. seen .. ")")
  check(st == "done", "moved, then fresh puddles: no cap (" .. tostring(detail) .. ")")
end

do -- (3) standing still while the same fire keeps reaching it, and a felt hit 2.01 tiles off it: never capped
  reset(0.5, 0.5)
  local puddle = acid(0.5, 0.5)
  local id = enqueue({ type = "defend_area", center = { x = 0.5, y = 0.5 }, need = 20 * 60 })
  local seen, cycles, next_at, phase = 0, 0, nil, nil
  for _ = 1, 40 * 60 do
    run(1)
    local n = #event_texts("stepped_out")
    if n > seen then
      seen = n
      next_at = game.tick + 60
    end
    if next_at and game.tick >= next_at then
      next_at = nil
      if phase == "hit" then
        -- a felt hit right where it stands, 2.01 tiles from the fire it just left
        local fp = puddle.position
        local dx, dy = c.position.x - fp.x, c.position.y - fp.y
        local d = math.sqrt(dx * dx + dy * dy)
        c.position = { x = fp.x + dx / d * 2.01, y = fp.y + dy / d * 2.01 }
        damage("acid", { source = puddle })
        phase = nil
      elseif cycles < 8 then
        -- the spitter feeds the same puddle until it reaches the character again
        puddle.position = { x = c.position.x, y = c.position.y }
        cycles, phase = cycles + 1, "hit"
      end
    end
    if status_of(id) ~= "pending" then break end
  end
  local st, detail = status_of(id)
  check(cycles == 8 and seen >= 15, "still, same fire: 8 rounds, a step-out for each fire and hit (" .. cycles .. ", "
    .. seen .. ")")
  check(st == "done", "still, same fire: never capped (" .. tostring(detail) .. ")")
end

do -- (3) a step that ended at the edge, then the runner walks 0.15 back into the same fire: counted
  reset(0.5, 0.4)
  local puddle = acid(0.5, 0.5)
  local id = enqueue({ type = "wait_until", need = 100000 })
  local seen, armed = 0, true
  for _ = 1, 6000 do
    run(1)
    if armed and dist(c.position, puddle.position) >= 1.25 then
      engine_blocked, armed = true, false -- the way closes right at the edge: the step ends there
    end
    local n = #event_texts("stepped_out")
    if n > seen then
      seen, engine_blocked = n, false
      if status_of(id) == "pending" then
        c.position = { x = c.position.x, y = c.position.y + 0.15 } -- the runner walks it back in
        armed = true
      end
    end
    if status_of(id) ~= "pending" then break end
  end
  engine_blocked = false
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "stopped after 5 re-entries"),
    "short walk-back: capped after 5 re-entries (" .. tostring(detail) .. ")")
  check(seen == 6, "short walk-back: the first step plus 5 re-entries (" .. seen .. ")")
  check(hazards.standing_in(c) == nil, "short walk-back: outside the fire when it fails")
end

do -- (3) a runner that walks back into the same puddle: stops after 5 re-entries, outside the fire
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  local id = enqueue({ type = "wait_until", need = 100000 })
  local seen = 0
  for _ = 1, 3000 do
    run(1)
    local n = #event_texts("stepped_out")
    if n > seen then
      seen = n
      if status_of(id) == "pending" then
        game.tick = game.tick + 30
        c.position = { x = 0.5, y = 0.5 } -- the runner walks it back into the same puddle
      end
    end
    if status_of(id) ~= "pending" then break end
  end
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "stopped after 5 re-entries"),
    "again and again: fails after 5 re-entries (" .. tostring(detail) .. ")")
  check(seen == 6, "again and again: the first step plus 5 re-entries, the last one walked out too (" .. seen .. ")")
  check(out_of_acid(c.position) and hazards.standing_in(c) == nil, "again and again: outside the fire when it fails")
end

do -- (5) standing on a rail (no collision with a character): a belt inside its box is not crossed
  reset(0.5, 0.5)
  acid(0.5, 0.5)
  ent({ name = "curved-rail-a", type = "curved-rail-a", force = pf, position = { x = 1.5, y = 0.5 },
    bounding_box = { left_top = { x = -1.5, y = -1.5 }, right_bottom = { x = 4.5, y = 2.5 } },
    prototype = { collision_mask = { layers = { rail = true } } } })
  local belt = ent({ name = "transport-belt", type = "transport-belt", force = pf, position = { x = 2.5, y = 0.5 },
    half = 0.5 })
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

do -- (2) on a straight rail (no collision with a character): it steps out; a belt along the line still blocks
  local function on_rail(with_belt)
    reset(0.5, 0.5)
    acid(0.5, 0.5)
    ent({ name = "straight-rail", type = "straight-rail", force = pf, position = { x = 0.5, y = 0.5 },
      bounding_box = { left_top = { x = -0.5, y = -0.5 }, right_bottom = { x = 1.5, y = 1.5 } },
      prototype = { collision_mask = { layers = { rail = true } } } })
    local belt = with_belt and ent({ name = "transport-belt", type = "transport-belt", force = pf,
      position = { x = 2.5, y = 0.5 }, half = 0.5 })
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

do -- a body that can't be read (invalid): hold, then fail with the reason (never run the job blind)
  reset(0.5, 0.5)
  c.valid = false
  local id = enqueue({ type = "insert", target = { x = 0.5, y = 0.5 }, need = 1 })
  run(5)
  c.valid = true
  local st, detail = status_of(id)
  check(st == "failed" and has(detail, "couldn't read my character"), "invalid body: fails with the reason ('"
    .. tostring(detail) .. "')")
  check(ticked[id] == nil, "invalid body: the runner never acted")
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
