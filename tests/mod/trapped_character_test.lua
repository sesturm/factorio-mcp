-- Offline tests for #82: characters "trapped" in buildings.
-- Measured on 2.1: the manual build check refuses to build on any character,
-- even one only touching the box, and the engine pathfinder finds no path
-- from a start that touches (or lies inside) a collision box.
--   1. place / build_plan refuse a footprint another character stands in,
--      naming who it is (agent or player); nobody is moved.
--   2. a walk that starts in or flush against a collision box first steps
--      clear of it, then paths normally.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.defines = {
  direction = { north = 0, northeast = 2, east = 4, southeast = 6, south = 8, southwest = 10, west = 12, northwest = 14 },
  build_check_type = { manual = "manual" },
}
_G.game = { tick = 0 }
_G.log = function() end
_G.storage = { path_requests = {}, tasks = { by_companion = {} } }

-- Collision layers as in the game: buildings collide with characters, belts
-- don't (a character walks over a belt).
local CHAR_MASK = { layers = { player = true, train = true, is_object = true, is_lower_object = true } }
local BUILDING_MASK = { layers = { item = true, meltable = true, object = true, player = true, water_tile = true,
  is_object = true, is_lower_object = true } }
local BELT_MASK = { layers = { object = true, transport_belt = true, water_tile = true } }
_G.prototypes = {
  item = {},
  entity = {
    character = { name = "character", type = "character", collision_mask = CHAR_MASK,
      collision_box = { left_top = { x = -0.2, y = -0.2 }, right_bottom = { x = 0.2, y = 0.2 } } },
    ["stone-furnace"] = { name = "stone-furnace", type = "furnace", collision_mask = BUILDING_MASK,
      tile_width = 2, tile_height = 2,
      collision_box = { left_top = { x = -0.9, y = -0.9 }, right_bottom = { x = 0.9, y = 0.9 } } },
    ["stone-wall"] = { name = "stone-wall", type = "wall", collision_mask = BUILDING_MASK,
      tile_width = 1, tile_height = 1,
      collision_box = { left_top = { x = -0.49, y = -0.49 }, right_bottom = { x = 0.49, y = 0.49 } } },
    car = { name = "car", type = "car", collision_mask = CHAR_MASK,
      collision_box = { left_top = { x = -0.7, y = -1 }, right_bottom = { x = 0.7, y = 1 } } },
    tree = { name = "tree", type = "tree", collision_mask = BUILDING_MASK,
      mineable_properties = { minable = true, mining_time = 1 },
      collision_box = { left_top = { x = -0.2, y = -0.2 }, right_bottom = { x = 0.2, y = 0.2 } } },
    ["small-biter"] = { name = "small-biter", type = "unit", collision_mask = CHAR_MASK,
      collision_box = { left_top = { x = -0.2, y = -0.2 }, right_bottom = { x = 0.2, y = 0.2 } } },
    ["transport-belt"] = { name = "transport-belt", type = "transport-belt", collision_mask = BELT_MASK,
      tile_width = 1, tile_height = 1,
      collision_box = { left_top = { x = -0.4, y = -0.4 }, right_bottom = { x = 0.4, y = 0.4 } } },
  },
}

for _, n in ipairs({ "stone-furnace", "transport-belt" }) do
  prototypes.item[n] = { place_result = prototypes.entity[n] }
end

-- ------------------------------------------------------------ the world
-- Entities with real boxes; find_entities_filtered and
-- find_non_colliding_position honour them like the engine does.
local world = {}
local teleports = {}
local function box_of(e)
  local cb = prototypes.entity[e.name].collision_box
  return { left_top = { x = e.position.x + cb.left_top.x, y = e.position.y + cb.left_top.y },
    right_bottom = { x = e.position.x + cb.right_bottom.x, y = e.position.y + cb.right_bottom.y } }
end
local function overlaps(b, area)
  return b.left_top.x < area[2][1] and b.right_bottom.x > area[1][1]
    and b.left_top.y < area[2][2] and b.right_bottom.y > area[1][2]
end
local function layers_meet(a, b)
  for k in pairs(a.layers) do if b.layers[k] then return true end end
  return false
end

local surface = {}
function surface.find_entities_filtered(f)
  local out = {}
  for _, e in ipairs(world) do
    if e.valid and (not f.type or (type(f.type) == "string" and e.type == f.type)
        or (type(f.type) == "table" and (function() for _, t in ipairs(f.type) do if t == e.type then return true end end end)()))
      and (not f.area or overlaps(box_of(e), f.area)) then
      out[#out + 1] = e
    end
  end
  return out
end
-- a character fits where no solid (non-character) box overlaps its own
local function char_fits(p)
  local area = { { p.x - 0.2, p.y - 0.2 }, { p.x + 0.2, p.y + 0.2 } }
  for _, e in ipairs(world) do
    if e.valid and e.type ~= "character" and layers_meet(prototypes.entity[e.name].collision_mask, CHAR_MASK)
      and overlaps(box_of(e), area) then return false end
  end
  return true
end
function surface.find_non_colliding_position(name, center, radius, precision)
  assert(name == "character")
  for r = 0, radius, precision do
    for dx = -r, r, precision do
      for _, dy in ipairs({ -r, r }) do
        local p = { x = center.x + dx, y = center.y + dy }
        if char_fits(p) then return p end
        p = { x = center.x + dy, y = center.y + dx }
        if char_fits(p) then return p end
      end
    end
  end
  return nil
end
-- the engine's manual check: refuses when any character touches the box
function surface.can_place_entity(spec)
  local proto = prototypes.entity[spec.name]
  local cb = proto.collision_box
  local area = { { spec.position.x + cb.left_top.x, spec.position.y + cb.left_top.y },
    { spec.position.x + cb.right_bottom.x, spec.position.y + cb.right_bottom.y } }
  if not layers_meet(proto.collision_mask, CHAR_MASK) then return true end
  for _, e in ipairs(world) do
    if e.valid and e.type == "character" then
      local b = box_of(e)
      if b.left_top.x <= area[2][1] and b.right_bottom.x >= area[1][1]
        and b.left_top.y <= area[2][2] and b.right_bottom.y >= area[1][2] then return false end
    end
  end
  return true
end
function surface.create_entity(spec)
  local e = { name = spec.name, type = prototypes.entity[spec.name].type, valid = true,
    position = { x = spec.position.x, y = spec.position.y }, direction = 0 }
  e.prototype = prototypes.entity[spec.name]
  e.bounding_box = box_of(e)
  world[#world + 1] = e
  return e
end

local next_unit = 0
local function character(name, x, y, opts)
  next_unit = next_unit + 1
  local e = { name = "character", type = "character", valid = true, position = { x = x, y = y }, unit_number = next_unit,
    walking_state = { walking = false }, surface = surface, force = "player" }
  e.prototype = prototypes.entity.character
  e.teleport = function(pos)
    teleports[#teleports + 1] = { who = name, pos = pos }
    e.position = { x = pos.x, y = pos.y }
    return true
  end
  for k, v in pairs(opts or {}) do e[k] = v end
  e._agent = name
  world[#world + 1] = e
  return e
end

local builder -- the acting agent
local agents = {}
package.loaded["scripts.companion"] = {
  require_companion = function() return builder end,
  get = function() return builder end,
  context = function() return "Builder" end,
  name_of = function(e)
    for n, a in pairs(agents) do if a == e then return n end end
    return nil
  end,
}
-- perception like the game's rule: an entity flagged _hidden (an uncharted chunk, out of sight)
-- is not perceivable for the acting force
package.loaded["scripts.vision"] = {
  check_walk_goal = function() end,
  require_known = function() end,
  filter_perceivable = function(list)
    local out = {}
    for _, e in ipairs(list) do if not e._hidden then out[#out + 1] = e end end
    return out
  end,
}
package.loaded["scripts.items"] = {
  parse = function(s) return s, "normal" end,
  count = function() return 5 end,
  spec = function(name, n) return { name = name, count = n } end,
}
package.loaded["scripts.actions.approach"] = {
  ensure = function() return "ok" end,
  step_aside = function() return "ok" end,
}
package.loaded["scripts.belts"] = { underground_note = function() return "stub", true end }
package.loaded["scripts.actions.craft"] = {}
package.loaded["scripts.provenance"] = { record = function() end }

local placement = require("scripts.placement")
local build = require("scripts.actions.build")
local build_plan = require("scripts.actions.build_plan")

local function reset()
  world, teleports, agents = {}, {}, {}
  builder = character("Builder", 10.5, 10.5)
  builder.get_main_inventory = function() return {} end
  builder.remove_item = function() end
  builder.build_distance = 10
  agents.Builder = builder
end

local function furnace_area(pos)
  return placement.footprint(prototypes.entity["stone-furnace"], pos, 0)
end

local function place(item, pos)
  local task = { item = item, position = pos }
  build.place.start(task)
  return build.place.tick(task)
end

-- 1a. place: a 2x2 furnace over another agent refuses, naming the agent; nobody moves
do
  reset()
  local bob = character("Bob", 3.3, 4.2)
  agents.Bob = bob
  local before = #world
  local r = place("stone-furnace", { x = 3, y = 4 })
  check(r.status == "failed" and r.detail:find("agent Bob", 1, true) ~= nil,
    "place over another agent refuses and names the agent ('" .. tostring(r.detail) .. "')")
  check(#world == before and #teleports == 0 and bob.position.x == 3.3, "nothing is built and nobody is moved")
end

-- 1b. place: a player's character in the footprint refuses, naming the player
do
  reset()
  local human = character(nil, 3.1, 3.9, { player = { name = "alice" } })
  local before = #world
  local r = place("stone-furnace", { x = 3, y = 4 })
  check(r.status == "failed" and r.detail:find("player alice", 1, true) ~= nil,
    "place over a player's character refuses and names the player ('" .. tostring(r.detail) .. "')")
  check(#world == before and #teleports == 0 and human.position.x == 3.1,
    "the player is not pushed and nothing is built")
end

-- 1c. a character nobody can name (not an agent, no player) also refuses (fail safe)
do
  reset()
  character(nil, 3.1, 3.9)
  local r = place("stone-furnace", { x = 3, y = 4 })
  check(r.status == "failed" and r.detail:find("isn't one of the agents", 1, true) ~= nil and #teleports == 0,
    "an unknown character in the footprint refuses the build ('" .. tostring(r.detail) .. "')")
end

-- 1c2. an agent only touching the footprint's edge counts too (the game refuses on contact)
do
  reset()
  agents.Bob = character("Bob", 3.9 + 0.2, 4) -- contact only: the test furnace's east edge is at 3.9
  local r = place("stone-furnace", { x = 3, y = 4 })
  check(r.status == "failed" and r.detail:find("agent Bob", 1, true) ~= nil,
    "an agent flush against the footprint is named too ('" .. tostring(r.detail) .. "')")
end

-- 1c3. the engine's own refusal (explain, also used by can_place) names the character
do
  reset()
  agents.Bob = character("Bob", 3.3, 4.2)
  local why = placement.explain(builder, "stone-furnace", { x = 3, y = 4 }, 0)
  check(why:find("agent Bob", 1, true) ~= nil, "explain names the agent in the way ('" .. why .. "')")
end

-- 1d. a belt does not collide with characters: nobody is moved
do
  reset()
  agents.Bob = character("Bob", 3.5, 4.5)
  local r = place("transport-belt", { x = 3.5, y = 4.5 })
  check(r.status == "done" and #teleports == 0,
    "a belt over another agent is placed (belts don't collide with characters)")
end

-- 1e. a character standing clear of the footprint is left alone
do
  reset()
  agents.Bob = character("Bob", 5.5, 4)
  local r = place("stone-furnace", { x = 3, y = 4 })
  check(r.status == "done" and #teleports == 0, "an agent clear of the footprint doesn't block it")
end

-- 1f. build_plan (and build_blueprint, which runs build_plan's tick): same rule
do
  reset()
  local bob = character("Bob", 3.3, 4.2)
  agents.Bob = bob
  local task = { steps = { { item = "stone-furnace", position = { x = 3, y = 4 } } },
    _index = 1, _placed = 0, _failures = {}, _auto_crafted = 0, _waiting_for_crafts = false }
  local r = build_plan.tick(task)
  check(r and r.status == "failed" and r.detail:find("agent Bob", 1, true) ~= nil and task._placed == 0,
    "build_plan: another agent in the footprint fails the step, naming the agent ('" .. tostring(r and r.detail) .. "')")

  reset()
  character(nil, 3.1, 3.9, { player = { name = "alice" } })
  task = { steps = { { item = "stone-furnace", position = { x = 3, y = 4 } } },
    _index = 1, _placed = 0, _failures = {}, _auto_crafted = 0, _waiting_for_crafts = false }
  r = build_plan.tick(task)
  check(r and r.status == "failed" and r.detail:find("player alice", 1, true) ~= nil and task._placed == 0,
    "build_plan: a player's character fails the step, naming the player ('" .. tostring(r and r.detail) .. "')")
end

-- 2. walk_to from inside a collision box: step out first, then path normally
local walk = require("scripts.actions.walk")
local UNIT = { [0] = { 0, -1 }, [2] = { 0.7071, -0.7071 }, [4] = { 1, 0 }, [6] = { 0.7071, 0.7071 },
  [8] = { 0, 1 }, [10] = { -0.7071, 0.7071 }, [12] = { -1, 0 }, [14] = { -0.7071, -0.7071 } }
local requests = {}
surface.request_path = function(spec)
  requests[#requests + 1] = spec
  return #requests + 1000
end
local function step_char(c, frozen)
  local ws = c.walking_state
  if frozen or not ws.walking then return end
  local u = UNIT[ws.direction]
  c.position = { x = c.position.x + u[1] * 0.15, y = c.position.y + u[2] * 0.15 }
end

do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 3.2, 4.1)
  builder = c
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  local r
  for _ = 1, 600 do
    game.tick = game.tick + 1
    r = walk.tick(task)
    step_char(c)
    if #requests > 0 then break end
  end
  check(#requests == 1, "trapped walker: a path is requested")
  local start = requests[1] and requests[1].start
  check(start and char_fits(start),
    string.format("trapped walker: the path starts outside the furnace (%.2f, %.2f)", start and start.x or 0, start and start.y or 0))
  walk.on_path_finished({ id = 1001, path = { { position = { x = start.x, y = start.y } }, { position = { x = 20.5, y = 4.5 } } } })
  for _ = 1, 60 * 60 do
    game.tick = game.tick + 1
    r = walk.tick(task)
    step_char(c)
    if r then break end
  end
  check(r and r.status == "done", "trapped walker: walk_to from inside a collision box arrives ('" .. tostring(r and r.detail) .. "')")
  check(r and r.detail:find("stone-furnace", 1, true) ~= nil, "trapped walker: the result names the furnace it was stuck in")
end

-- 2b. held inside (the engine doesn't let it walk out of an overlap): never teleported; the request
-- goes out from where it stands, and a walk that then fails names the furnace
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 3.2, 4.1)
  builder = c
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  local r
  for _ = 1, 10 * 60 do
    game.tick = game.tick + 1
    r = walk.tick(task)
    step_char(c, true) -- can't move at all
    if r or #requests > 0 then break end
  end
  check(r == nil and #requests == 1 and requests[1].start.x == 3.2 and #teleports == 0,
    "held inside: no teleport; the path is asked for from where it stands")
  walk.on_path_finished({ id = 1001, path = nil })
  for _ = 1, 600 do
    game.tick = game.tick + 1
    r = walk.tick(task)
    if r or #requests > 1 then break end
  end
  check(r and r.status == "failed" and r.detail:find("stone-furnace", 1, true) ~= nil and #teleports == 0,
    "held inside: the failed walk names the furnace ('" .. tostring(r and r.detail) .. "')")
end

-- 2d. flush against a building (contact, no overlap): the pathfinder finds no path from there
-- either, so the walker steps clear first
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 3.9 + 0.2, 4) -- contact only: the test furnace's east edge is at 3.9
  builder = c
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  for _ = 1, 600 do
    game.tick = game.tick + 1
    walk.tick(task)
    step_char(c)
    if #requests > 0 then break end
  end
  local st = requests[1] and requests[1].start
  check(st and (st.x - 0.2) - 3.9 > 0.2, string.format(
    "flush walker: the path starts with a real gap beyond the furnace's edge (x %.2f)", st and st.x or 0))
  check(#teleports == 0, "flush walker: it walked clear (no move needed)")
end

-- a step that stops at whatever it walks into (flush against it, like the engine)
local function step_solid(c)
  local ws = c.walking_state
  if not ws.walking then return end
  local u = UNIT[ws.direction]
  local from = c.position
  local function at(t) return { x = from.x + u[1] * 0.15 * t, y = from.y + u[2] * 0.15 * t } end
  if char_fits(at(1)) then c.position = at(1) return end
  local lo, hi = 0, 1
  for _ = 1, 30 do
    local m = (lo + hi) / 2
    if char_fits(at(m)) then lo = m else hi = m end
  end
  c.position = at(lo)
end

local function furnace_gap(p) -- distance from the character's box to the test furnace at (3, 4)
  local dx = math.max(2.1 - (p.x + 0.2), (p.x - 0.2) - 3.9, 0)
  local dy = math.max(3.1 - (p.y + 0.2), (p.y - 0.2) - 4.9, 0)
  return math.max(dx, dy)
end

-- 3a. flush mid-walk (a straight hop into a furnace): the stuck re-path steps clear first
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 0.5, 4)
  builder = c
  local task = { target = { x = 8.5, y = 4 } }
  walk.start(task)
  game.tick = game.tick + 1
  walk.tick(task)
  walk.on_path_finished({ id = 1001, path = nil }) -- no path: a short hop is walked straight
  for _ = 1, 30 * 60 do
    game.tick = game.tick + 1
    walk.tick(task)
    step_solid(c)
    if #requests >= 2 then break end
  end
  local st = requests[2] and requests[2].start
  check(st and furnace_gap(st) > 0.2, string.format(
    "stuck mid-walk: the re-path starts clear of the furnace, not flush against it (gap %.3f)", st and furnace_gap(st) or -1))
end

-- 3b. a biter touching the character is no reason to step aside (it moves; combat walks stay put)
do
  reset()
  requests = {}
  local c = character("Builder", 30.5, 30.5)
  builder = c
  surface.create_entity({ name = "small-biter", position = { x = 30.9, y = 30.5 } })
  local task = { target = { x = 40.5, y = 30.5 } }
  walk.start(task)
  game.tick = game.tick + 1
  walk.tick(task)
  check(#requests == 1 and requests[1].start.x == 30.5 and #teleports == 0,
    "a biter touching the character: no escape step, no teleport, the path is asked for at once")
end

-- answer the walker's latest request with "no path"
local function no_path_answer()
  walk.on_path_finished({ id = #requests + 1000, path = nil })
end

-- run a walk until it ends or has sent `n` requests
local function run_walk(task, c, n, frozen, each)
  local r
  for i = 1, 20 * 60 do
    game.tick = game.tick + 1
    r = walk.tick(task)
    step_char(c, frozen)
    if each then each(i) end
    if r or #requests >= n then break end
  end
  return r
end

-- 3c. flush (not overlapping) and unable to walk away: never moved; the request goes out from
-- where it stands, and if the walk then fails, the failed escape is named in the detail
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 4.1, 4)
  builder = c
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  local r = run_walk(task, c, 1, true)
  check(r == nil and #requests == 1 and requests[1].start.x == 4.1 and #teleports == 0,
    "flush and held: not teleported; the path is asked for from where it stands")
  no_path_answer()
  r = run_walk(task, c, 2, true)
  check(r and r.status == "failed" and r.detail:find("no path", 1, true) ~= nil
    and r.detail:find("stone-furnace", 1, true) ~= nil,
    "the walk fails where it failed before (no path), naming the failed escape ('" .. tostring(r and r.detail) .. "')")
end

-- 3f. the only "free" spot anywhere is the flush position itself: no claim of having stepped clear
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 4.1, 4)
  builder = c
  local real = surface.find_non_colliding_position
  surface.find_non_colliding_position = function() return { x = c.position.x, y = c.position.y } end
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  run_walk(task, c, 1)
  check(#requests == 1 and requests[1].start.x == 4.1 and task._walk.learned.escaped == nil,
    "no spot with a gap: no 'stepped clear' claim; the request goes out from where it stands")
  no_path_answer()
  local r = run_walk(task, c, 2)
  surface.find_non_colliding_position = real
  check(r and r.status == "failed" and r.detail:find("stone-furnace", 1, true) ~= nil,
    "…and the failed walk names the furnace it couldn't step clear of ('" .. tostring(r and r.detail) .. "')")
end

-- 3h. the nearest searches only find the flush position: the search goes on farther out
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 4.1, 4)
  builder = c
  local real = surface.find_non_colliding_position
  surface.find_non_colliding_position = function(name, center, radius, precision)
    if (center.x - 4.1) ^ 2 + (center.y - 4) ^ 2 <= 3.5 ^ 2 then return { x = 4.1, y = 4 } end
    return real(name, center, radius, precision)
  end
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  run_walk(task, c, 1)
  surface.find_non_colliding_position = real
  local st = requests[1] and requests[1].start
  check(st and furnace_gap(st) > 0.2 and task._walk.learned.escaped ~= nil, string.format(
    "nearest spots rejected: a spot farther out is found and the path starts clear (gap %.2f)", st and furnace_gap(st) or -1))
end

-- 3i. parked vehicles count as solid (agents end up flush against wagons); moving ones don't;
-- an unreadable speed counts as parked
for _, case in ipairs({ { 0, true, "a parked car" }, { 0.1, false, "a moving car" }, { "?", true, "a car with unreadable speed" } }) do
  reset()
  requests = {}
  local car = surface.create_entity({ name = "car", position = { x = 3, y = 4 } })
  if case[1] == "?" then
    setmetatable(car, { __index = function(_, k) if k == "speed" then error("unreadable") end end })
  else
    car.speed = case[1]
  end
  local c = character("Builder", 3.7 + 0.2, 4)
  builder = c
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  run_walk(task, c, 1)
  local moved = requests[1] and requests[1].start.x > 4.0
  check(moved == case[2], case[3] .. (case[2] and " flush against the character: it steps clear first"
    or " touching the character: no escape step"))
end

-- 3j. arriving near the spot, but flush with a neighbour there (and held): accepted, the next
-- check before the request handles the rest
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 4.1, 4)
  builder = c
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  local held, r = false, nil
  for _ = 1, 20 * 60 do
    game.tick = game.tick + 1
    r = walk.tick(task)
    step_char(c, held)
    local e = task._walk.escape
    if e and not held and (c.position.x - e.spot.x) ^ 2 + (c.position.y - e.spot.y) ^ 2 <= 0.25 ^ 2 then
      held = true -- a neighbour flush on the far side, and the character stops here
      surface.create_entity({ name = "stone-wall", position = { x = c.position.x + 0.2 + 0.49, y = c.position.y } })
    end
    if r or #requests >= 1 then break end
  end
  check(held and r == nil and #requests == 1,
    "flush with a neighbour at the spot: no failure, the walk asks for its path ('" .. tostring(r and r.detail) .. "')")
  check((task._walk.learned.escapes or 0) >= 2,
    "…and the new neighbour got its own escape check before that first request")
end

-- 3g. escapes are bounded per walk: after 3 the request goes out from where it stands
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 4.1, 4)
  builder = c
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  task._walk.learned.escapes = 3
  game.tick = game.tick + 1
  walk.tick(task)
  check(#requests == 1 and requests[1].start.x == 4.1, "after 3 escapes in one walk no further escape is started")
end

-- 3g'. a walk begun before #108 keeps its escape count on the state itself: still bounded
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 4.1, 4)
  builder = c
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  task._walk.learned = nil -- as the older mod left it
  task._walk.escapes = 3
  game.tick = game.tick + 1
  walk.tick(task)
  check(#requests == 1 and requests[1].start.x == 4.1, "old walk with 3 escapes: no further escape is started")
end

-- 3k. a spot whose surroundings can't be read is not taken as an escape target
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 4.1, 4)
  builder = c
  local real = surface.find_entities_filtered
  surface.find_entities_filtered = function(f)
    if f.area then
      local cx, cy = (f.area[1][1] + f.area[2][1]) / 2, (f.area[1][2] + f.area[2][2]) / 2
      if (cx - 4.6) ^ 2 + (cy - 4) ^ 2 < 0.3 ^ 2 then error("unreadable here") end
    end
    return real(f)
  end
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  game.tick = game.tick + 1
  walk.tick(task)
  local e = task._walk.escape
  surface.find_entities_filtered = real
  check(e and (e.spot.x - 4.6) ^ 2 + (e.spot.y - 4) ^ 2 >= 0.3 ^ 2, string.format(
    "an unreadable spot is turned down; another one is chosen (%.2f, %.2f)", e and e.spot.x or 0, e and e.spot.y or 0))
end

-- 3l. a new body (death and respawn) mid-escape: the old body's spot is dropped, the new body starts fresh
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 4.1, 4)
  builder = c
  local task = { target = { x = 40.5, y = 30.5 } }
  walk.start(task)
  game.tick = game.tick + 1
  walk.tick(task)
  check(task._walk.escape ~= nil, "the first body starts an escape")
  local fresh = character("Builder", 30.5, 30.5) -- respawned elsewhere, free
  builder = fresh
  local before = 0
  for _ = 1, 600 do
    game.tick = game.tick + 1
    walk.tick(task)
    step_char(fresh)
    if #requests > before then break end
  end
  check(#requests == 1 and requests[1].start.x == 30.5 and requests[1].start.y == 30.5,
    "the new body asks for its path from where it stands, not steered to the old spot")
end

-- 3m. real entities are userdata, not tables: a blocker that isn't a Lua table still starts the
-- escape (the double below is a function value carrying the entity's fields, so any type() check
-- on entities fails here as it does in the game)
local props = setmetatable({}, { __mode = "k" })
debug.setmetatable(function() end, {
  __index = function(f, k) local t = props[f] return t and t[k] end,
  __newindex = function(f, k, v) props[f][k] = v end,
})
local function not_a_table(t)
  local f = function() end
  props[f] = t
  return f
end
do
  reset()
  requests = {}
  local furnace = surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  world[#world] = not_a_table(furnace)
  check(type(world[#world]) ~= "table" and world[#world].name == "stone-furnace", "the double is no table but reads like an entity")
  local c = character("Builder", 4.1, 4)
  builder = c
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  run_walk(task, c, 1)
  local st = requests[1] and requests[1].start
  check(st and (st.x - 0.2) - 3.9 > 0.2, string.format(
    "a non-table (userdata-like) furnace flush against the character still makes it step clear (x %.2f)", st and st.x or 0))
end

-- 4a. can_place says what place does: a character within the 0.05 contact margin refuses both
local spatial = require("scripts.spatial")
do
  reset()
  agents.Bob = character("Bob", 3.9 + 0.2 + 0.03, 4) -- 0.03 gap: the engine alone would allow it
  local cp = spatial.can_place({ item = "stone-furnace", position = { x = 3, y = 4 } })
  local r = place("stone-furnace", { x = 3, y = 4 })
  check(r.status == "failed" and cp.can_place == false and tostring(cp.reason):find("agent Bob", 1, true) ~= nil,
    "can_place refuses (naming the agent) where place refuses ('" .. tostring(cp.reason) .. "')")
end

-- 4b. the same-item refresh (fast_replace over the same building) keeps its footprint: a character
-- standing against it doesn't veto it
do
  reset()
  local old = surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  old.mine = function()
    for k, e in ipairs(world) do if e == old then table.remove(world, k) break end end
    old.valid = false
    return true
  end
  agents.Bob = character("Bob", 3.9 + 0.2, 4)
  local task = { item = "stone-furnace", position = { x = 3, y = 4 }, fast_replace = true }
  build.place.start(task)
  local r = build.place.tick(task)
  check(r.status == "done" and r.detail:find("replaced the old one", 1, true) ~= nil,
    "a same-item refresh beside a standing agent goes ahead ('" .. tostring(r.detail) .. "')")
end

-- 5a. a character the force can't perceive: the refusal stands, but names nobody and no position
do
  reset()
  agents.Bob = character("Bob", 3.3, 4.2, { _hidden = true })
  local r = place("stone-furnace", { x = 3, y = 4 })
  local cp = spatial.can_place({ item = "stone-furnace", position = { x = 3, y = 4 } })
  local why = placement.explain(builder, "stone-furnace", { x = 3, y = 4 }, 0)
  check(r.status == "failed" and r.detail:find("something is standing", 1, true) ~= nil
    and r.detail:find("Bob", 1, true) == nil and r.detail:find("3.3", 1, true) == nil,
    "place: an unperceivable character refuses without name or position ('" .. tostring(r.detail) .. "')")
  check(cp.can_place == false and tostring(cp.reason):find("Bob", 1, true) == nil
    and tostring(cp.reason):find("3.3", 1, true) == nil, "can_place: the same ('" .. tostring(cp.reason) .. "')")
  check(why:find("Bob", 1, true) == nil and why:find("3.3", 1, true) == nil, "explain: the same ('" .. why .. "')")
end

-- 5b. the walker doesn't name a blocker the force can't perceive
do
  reset()
  requests = {}
  local f = surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  f._hidden = true
  local c = character("Builder", 4.1, 4)
  builder = c
  local task = { target = { x = 20.5, y = 4.5 } }
  walk.start(task)
  game.tick = game.tick + 1
  walk.tick(task)
  local e = task._walk.escape
  check(e and e.what:find("stone-furnace", 1, true) == nil and e.what:find("3.0", 1, true) == nil,
    "an unperceivable blocker is described generically ('" .. tostring(e and e.what) .. "')")
end

-- 5c. the start check can't be read: retried a few ticks, then the walk goes on and says so
do
  reset()
  requests = {}
  local c = character("Builder", 30.5, 30.5)
  builder = c
  local real = surface.find_entities_filtered
  surface.find_entities_filtered = function(f)
    if f.area then
      local cx, cy = (f.area[1][1] + f.area[2][1]) / 2, (f.area[1][2] + f.area[2][2]) / 2
      if (cx - 30.5) ^ 2 + (cy - 30.5) ^ 2 < 0.01 then error("unreadable") end
    end
    return real(f)
  end
  local task = { target = { x = 40.5, y = 30.5 } }
  walk.start(task)
  local ticks = 0
  for _ = 1, 60 do
    game.tick = game.tick + 1
    ticks = ticks + 1
    walk.tick(task)
    if #requests > 0 then break end
  end
  check(#requests == 1 and ticks > 1 and ticks <= 10, "unreadable start: retried for a few ticks, then the path is asked for")
  walk.on_path_finished({ id = 1001, path = { { position = { x = 30.5, y = 30.5 } }, { position = { x = 40.5, y = 30.5 } } } })
  local r
  for _ = 1, 60 * 60 do
    game.tick = game.tick + 1
    r = walk.tick(task)
    step_char(c)
    if r then break end
  end
  surface.find_entities_filtered = real
  check(r and r.status == "done" and r.detail:find("couldn't be read", 1, true) ~= nil,
    "…and the result says the start check couldn't be read ('" .. tostring(r and r.detail) .. "')")
end

-- 5d. fast_replace with the same item but a shifted footprint is no refresh: the old one is not
-- taken down, and the normal checks (here: a character in the new footprint) apply
do
  reset()
  local old = surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local mined = false
  old.mine = function() mined = true return true end
  agents.Bob = character("Bob", 4.9 + 0.2, 4)
  local task = { item = "stone-furnace", position = { x = 4, y = 4 }, fast_replace = true }
  build.place.start(task)
  local r = build.place.tick(task)
  check(not mined and r.status == "failed" and r.detail:find("agent Bob", 1, true) ~= nil,
    "a shifted same-item fast_replace is no refresh: nothing mined, the character check applies ('" .. tostring(r.detail) .. "')")
end

-- 5e. a walk starting inside a building with the goal within tolerance steps clear first
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })
  local c = character("Builder", 3.2, 4.1)
  builder = c
  local task = { target = { x = 3.5, y = 4.1 }, arrive_within = 1 }
  walk.start(task)
  game.tick = game.tick + 1
  local r = walk.tick(task)
  check(r == nil and task._walk.escape ~= nil, "inside a building, goal within tolerance: an escape starts, no instant 'arrived'")

  reset()
  requests = {}
  local c2 = character("Builder", 30.5, 30.5)
  builder = c2
  task = { target = { x = 30.8, y = 30.5 }, arrive_within = 1 }
  walk.start(task)
  game.tick = game.tick + 1
  r = walk.tick(task)
  check(r and r.status == "done", "a clear start within tolerance still arrives at once")
end

-- 5f. the character check runs before any tree is felled (no partial effect on a refusal)
do
  for _, which in ipairs({ "place", "build_plan" }) do
    reset()
    local tree = surface.create_entity({ name = "tree", position = { x = 2.6, y = 3.6 } })
    tree.minable = true
    agents.Bob = character("Bob", 3.3, 4.2)
    local r, task
    if which == "place" then
      task = { item = "stone-furnace", position = { x = 3, y = 4 } }
      build.place.start(task)
      r = build.place.tick(task)
    else
      task = { steps = { { item = "stone-furnace", position = { x = 3, y = 4 } } },
        _index = 1, _placed = 0, _failures = {}, _auto_crafted = 0, _waiting_for_crafts = false }
      r = build_plan.tick(task)
    end
    check(r and r.status == "failed" and r.detail:find("agent Bob", 1, true) ~= nil
      and not (task._clear and task._clear.target), which .. ": refused before felling the tree in the footprint ('"
      .. tostring(r and r.detail) .. "')")
  end
end

-- 6a. goal within tolerance, start check unreadable: the same bounded retry and note, then arrive
do
  reset()
  requests = {}
  local c = character("Builder", 30.5, 30.5)
  builder = c
  local real = surface.find_entities_filtered
  surface.find_entities_filtered = function(f)
    if f.area then
      local cx, cy = (f.area[1][1] + f.area[2][1]) / 2, (f.area[1][2] + f.area[2][2]) / 2
      if (cx - 30.5) ^ 2 + (cy - 30.5) ^ 2 < 0.01 then error("unreadable") end
    end
    return real(f)
  end
  local task = { target = { x = 30.8, y = 30.5 }, arrive_within = 1 }
  walk.start(task)
  local r, ticks = nil, 0
  for _ = 1, 30 do
    game.tick = game.tick + 1
    ticks = ticks + 1
    r = walk.tick(task)
    if r then break end
  end
  surface.find_entities_filtered = real
  check(r and r.status == "done" and ticks > 1 and r.detail:find("couldn't be read", 1, true) ~= nil,
    "near goal, unreadable start: retried, then arrives with the note ('" .. tostring(r and r.detail) .. "')")
end

-- 6b. near goal: an overlapping furnace is found even behind a merely touching wall listed first
do
  reset()
  requests = {}
  surface.create_entity({ name = "stone-wall", position = { x = 3.2, y = 3.39 } }) -- touches, listed first
  surface.create_entity({ name = "stone-furnace", position = { x = 3, y = 4 } })   -- overlaps
  local c = character("Builder", 3.2, 4.1)
  builder = c
  local task = { target = { x = 3.5, y = 4.1 }, arrive_within = 1 }
  walk.start(task)
  game.tick = game.tick + 1
  local r = walk.tick(task)
  check(r == nil and task._walk.escape ~= nil, "near goal: the overlapping furnace behind a touching wall starts the escape")
end

-- 6c. build_plan: a step refused while clearing leaves no pending clearance for the next step
do
  reset()
  local tree = surface.create_entity({ name = "tree", position = { x = 2.6, y = 3.6 } })
  tree.minable = true
  local task = { steps = { { item = "stone-furnace", position = { x = 3, y = 4 } },
    { item = "stone-furnace", position = { x = 3, y = 4 }, direction = 4 } },
    _index = 1, _placed = 0, _failures = {}, _auto_crafted = 0, _waiting_for_crafts = false }
  build_plan.tick(task) -- step 1 picks the tree to fell
  local picked = task._clear and task._clear.target
  agents.Bob = character("Bob", 3.3, 4.2) -- walks in: step 1 is refused at the next check
  build_plan.tick(task)
  check(picked ~= nil and task._index == 2 and task._clear == nil,
    "a refused step drops its pending clearance (no target carried into the next step)")
  check(placement.clear_natural({ _clear = { key = "stone-furnace@3.0,4.0", target = tree, until_tick = 0 } },
    builder, "stone-furnace", { x = 3, y = 4 }, 4) == nil and tree.valid,
    "the clearance key includes the rotation: another rotation starts over instead of mining the old target")
end

-- 2c. a free start position walks as before (no extra step)
do
  reset()
  requests = {}
  local c = character("Builder", 30.5, 30.5)
  builder = c
  local task = { target = { x = 40.5, y = 30.5 } }
  walk.start(task)
  game.tick = game.tick + 1
  walk.tick(task)
  check(#requests == 1 and requests[1].start.x == 30.5 and #teleports == 0,
    "a free start position requests its path at once, from where it stands")
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
