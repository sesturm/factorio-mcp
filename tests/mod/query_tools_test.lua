-- Offline tests for the read-only query tools (0.3.5): resource_report,
-- enemy_overview, logistic_network, find_items and trace_rail. Each stubs
-- just the surface calls its module makes; fog of war comes from a stubbed
-- vision module (known chunks / visible chunks as sets).
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end
local function err_of(fn)
  local ok, e = pcall(fn)
  if ok then return nil end
  return tostring(e)
end
local function has(s, sub) return type(s) == "string" and string.find(s, sub, 1, true) ~= nil end

_G.storage = {}
_G.defines = {
  inventory = {
    chest = 1, cargo_wagon = 2, crafter_input = 3, crafter_output = 4, fuel = 5, turret_ammo = 6,
    character_main = 7, car_trunk = 8, lab_input = 9,
  },
  rail_direction = { front = 0, back = 1 },
  rail_connection_direction = { left = 0, straight = 1, right = 2 },
  train_state = { on_the_path = 0, wait_station = 7 },
}

local pf, ef, nf = { name = "player", index = 1 }, { name = "enemy", index = 2 }, { name = "neutral", index = 3 }
pf.get_evolution_factor = function() return 0.74 end
ef.get_evolution_factor = function() return 0.74 end

-- ---------------------------------------------------------------- prototypes
local function worm_proto(range, hp) return { type = "turret", attack_parameters = { range = range }, get_max_health = function() return hp end } end
local function unit_proto(hp) return { type = "unit", get_max_health = function() return hp end } end
_G.prototypes = {
  entity = {
    ["small-worm-turret"] = worm_proto(25, 200),
    ["medium-worm-turret"] = worm_proto(30, 500),
    ["big-worm-turret"] = worm_proto(38, 1500),
    ["gun-turret"] = { type = "ammo-turret", attack_parameters = { range = 18 } },
    ["laser-turret"] = { type = "electric-turret", attack_parameters = { range = 24 } },
    ["small-biter"] = unit_proto(15),
    ["medium-biter"] = unit_proto(75),
    ["big-biter"] = unit_proto(375),
    ["big-spitter"] = unit_proto(200),
    ["biter-spawner"] = { type = "unit-spawner", get_max_health = function() return 350 end },
    ["spitter-spawner"] = { type = "unit-spawner", get_max_health = function() return 350 end },
  },
  item = {
    ["tank-cannon"] = { type = "gun", attack_parameters = { range = 30 } },
  },
}

-- ---------------------------------------------------------------- world
local world = {}        -- every entity on the surface
local function add(t)
  t.valid = true
  t.position = t.position or { x = 0, y = 0 }
  world[#world + 1] = t
  return t
end

local function in_box(p, box)
  return p.x >= box[1][1] and p.x <= box[2][1] and p.y >= box[1][2] and p.y <= box[2][2]
end
local function matches(e, o)
  if o.area and not in_box(e.position, o.area) then return false end
  if o.position then
    local px, py = o.position.x or o.position[1], o.position.y or o.position[2]
    local dx, dy = e.position.x - px, e.position.y - py
    local r = o.radius or 0.5
    if dx * dx + dy * dy > r * r then return false end
  end
  if o.force then
    local f = o.force
    if type(f) == "string" then f = ({ player = pf, enemy = ef, neutral = nf })[f] end
    if e.force ~= f then return false end
  end
  if o.name then
    if type(o.name) == "table" then
      local ok = false
      for _, n in ipairs(o.name) do if n == e.name then ok = true end end
      if not ok then return false end
    elseif o.name ~= e.name then return false end
  end
  if o.type then
    if type(o.type) == "table" then
      local ok = false
      for _, n in ipairs(o.type) do if n == e.type then ok = true end end
      if not ok then return false end
    elseif o.type ~= e.type then return false end
  end
  return true
end

local surface = {
  name = "nauvis", index = 1, peaceful_mode = false,
  find_entities_filtered = function(o)
    local out = {}
    for _, e in ipairs(world) do
      if e.valid and matches(e, o) then out[#out + 1] = e end
    end
    return out
  end,
  find_logistic_network_by_position = function() return nil end,
}
surface.count_entities_filtered = function(o) return #surface.find_entities_filtered(o) end
surface.get_chunks = function()
  local list, n = {}, 0
  for cx = -40, 40, 4 do for cy = -40, 40, 4 do list[#list + 1] = { x = cx, y = cy } end end
  return function() n = n + 1 return list[n] end
end

_G.game = {
  tick = 1000,
  forces = { player = pf, enemy = ef, neutral = nf },
  surfaces = { nauvis = surface },
  map_settings = { enemy_expansion = { enabled = true } },
}

local c = { force = pf, surface = surface, position = { x = 0, y = 0 }, valid = true }
package.preload["scripts.companion"] = function()
  return {
    require_companion = function() return c end,
    get = function() return c end,
    context = function() return "tester" end,
    name_of = function(e) return e.char_name end,
  }
end

-- fog of war: known chunks and visible chunks as sets ("cx,cy")
local known, visible = {}, {}
local function ck(p) return math.floor(p.x / 32) .. "," .. math.floor(p.y / 32) end
package.preload["scripts.vision"] = function()
  return {
    known_chunks = function(_, _, x1, y1, x2, y2)
      local out = {}
      for cx = math.floor(x1 / 32), math.floor(x2 / 32) do
        for cy = math.floor(y1 / 32), math.floor(y2 / 32) do
          if known[cx .. "," .. cy] then out[#out + 1] = { cx, cy } end
        end
      end
      return out
    end,
    is_known = function(_, _, p) return known[ck(p)] == true end,
    is_visible = function(_, _, p) return visible[ck(p)] == true end,
    known_fn = function() return function(cx, cy) return known[cx .. "," .. cy] == true end end,
    require_known = function(_, _, p, what)
      if not known[ck(p)] then error("(" .. p.x .. ", " .. p.y .. ") is unexplored — walk closer to see " .. (what or "it")) end
    end,
    filter_known = function(list)
      local out = {}
      for _, e in ipairs(list) do if known[ck(e.position)] then out[#out + 1] = e end end
      return out
    end,
    filter_visible = function(list)
      local out = {}
      for _, e in ipairs(list) do if visible[ck(e.position)] then out[#out + 1] = e end end
      return out
    end,
  }
end

local resources = require("scripts.resources")
local enemies = require("scripts.enemies")
local logistics = require("scripts.logistics")
local find_items = require("scripts.find_items")
local rail_trace = require("scripts.rail_trace")
local combat = require("scripts.combat")

-- =========================================================== resource_report
local stone_proto = { infinite_resource = false, mineable_properties = { mining_time = 1, products = { { name = "stone", amount = 1 } } } }
local oil_proto = { infinite_resource = true, normal_resource_amount = 300000,
  mineable_properties = { mining_time = 1, products = { { type = "fluid", name = "crude-oil", amount = 10 } } } }
-- stone field A: 10x6 tiles at x 100..109, y 100..105, 1000 each, with a 1-tile hole
for x = 100, 109 do
  for y = 100, 105 do
    if not (x == 104 and y == 102) then
      add { name = "stone", type = "resource", position = { x = x + 0.5, y = y + 0.5 }, amount = 1000, force = nf, prototype = stone_proto }
    end
  end
end
-- stone field B: 3 tiles far away (x 130), separate
for y = 100, 102 do
  add { name = "stone", type = "resource", position = { x = 130.5, y = y + 0.5 }, amount = 500, force = nf, prototype = stone_proto }
end
-- iron in an UNKNOWN chunk (x 200 -> chunk 6): never reported
add { name = "iron-ore", type = "resource", position = { x = 200.5, y = 100.5 }, amount = 9999, force = nf, prototype = stone_proto }
-- oil: two wells 10 tiles apart (one field), 150% and 50%
local well1 = add { name = "crude-oil", type = "resource", position = { x = 110.5, y = 120.5 }, amount = 450000, force = nf, prototype = oil_proto }
add { name = "crude-oil", type = "resource", position = { x = 120.5, y = 122.5 }, amount = 150000, force = nf, prototype = oil_proto }
-- our drills: two on field A, one pumpjack on the oil
local stone_tile = nil
for _, e in ipairs(world) do if e.name == "stone" and e.position.x == 101.5 and e.position.y == 101.5 then stone_tile = e end end
add { name = "electric-mining-drill", type = "mining-drill", position = { x = 101.5, y = 101.5 }, force = pf, mining_target = stone_tile }
add { name = "electric-mining-drill", type = "mining-drill", position = { x = 106.5, y = 103.5 }, force = pf, mining_target = stone_tile }
add { name = "pumpjack", type = "mining-drill", position = { x = 110.5, y = 120.5 }, force = pf, mining_target = well1 }
known["3,3"] = true -- x 96..127, y 96..127

do
  local r = resources.resource_report({ x1 = 90, y1 = 90, x2 = 220, y2 = 130 })
  local stone, oil = {}, nil
  for _, f in ipairs(r.fields) do
    if f.name == "stone" then stone[#stone + 1] = f end
    if f.name == "crude-oil" then oil = f end
    check(f.name ~= "iron-ore", "resource_report: ore in an unexplored chunk is not reported")
  end
  check(#stone == 1, "resource_report: field B (x 130, chunk 4) is unexplored, so one stone field (got " .. #stone .. ")")
  local a = stone[1]
  check(a and a.tiles == 59 and a.amount == 59000, "resource_report: field A counts 59 tiles, 59000 stone")
  check(a and a.bbox.x1 == 100 and a.bbox.x2 == 110 and a.bbox.y1 == 100 and a.bbox.y2 == 106,
    "resource_report: bounding box in tile edges")
  check(a and math.abs(a.center.x - 105) < 0.2 and math.abs(a.center.y - 103) < 0.2, "resource_report: centre of the field")
  check(a and a.drills == 2, "resource_report: two of our drills mine field A")
  check(oil and oil.wells == 2 and oil.yield_pct == 200 and oil.per_s == 20 and oil.drills == 1,
    "resource_report: oil field = 2 wells, 150%+50% yield, 20/s at speed 1, one pumpjack")
  check(r.totals.stone.amount == 59000 and r.totals.stone.fields == 1, "resource_report: totals per resource")
  check(r.unknown_chunks > 0, "resource_report: unexplored chunks in the area are counted")
end

known["4,3"] = true
do
  local r = resources.resource_report({ x = 115, y = 103, radius = 40, name = "stone" })
  check(#r.fields == 2, "resource_report: name filter + circle finds both stone fields once explored")
  check(r.fields[1].amount >= r.fields[2].amount, "resource_report: biggest field first")
  local e = err_of(function() resources.resource_report({ x1 = 0, y1 = 0, x2 = 5000, y2 = 10 }) end)
  check(has(e, "too large"), "resource_report: oversized area refused")
end
do
  local r = resources.resource_report({ x1 = 104, y1 = 90, x2 = 140, y2 = 130, name = "stone" })
  local cut = false
  for _, f in ipairs(r.fields) do if f.bbox.x1 == 104 and f.cut then cut = true end end
  check(cut, "resource_report: a field touching the area edge is flagged as cut")
end

-- =========================================================== enemy_overview
-- nest at (560,-200): 3 spawners, 2 small + 1 big worm, units around
local function enemy(name, type_, x, y)
  return add { name = name, type = type_, position = { x = x, y = y }, force = ef, prototype = prototypes.entity[name] }
end
enemy("biter-spawner", "unit-spawner", 551.5, -198.5)
enemy("biter-spawner", "unit-spawner", 564.5, -198.5)
enemy("spitter-spawner", "unit-spawner", 570.5, -192.5)
enemy("small-worm-turret", "turret", 549, -203.5)
enemy("small-worm-turret", "turret", 557, -193)
enemy("big-worm-turret", "turret", 575, -205)
for i = 1, 16 do enemy("big-biter", "unit", 555 + (i % 4), -195 - (i % 3)) end
for i = 1, 6 do enemy("medium-biter", "unit", 566 + (i % 2), -201) end
-- a second, far nest whose chunk is known but not visible: units hidden
enemy("biter-spawner", "unit-spawner", 700.5, -200.5)
enemy("small-biter", "unit", 702, -198)
-- an unknown nest: nothing reported
enemy("biter-spawner", "unit-spawner", 900.5, -200.5)
known["17,-7"] = true; visible["17,-7"] = true
known["21,-7"] = true
add { name = "gun-turret", type = "ammo-turret", position = { x = 558, y = -215 }, force = pf }
c.position = { x = 500, y = -200 }

do
  local r = enemies.enemy_overview({ x = 600, y = -200, radius = 400 })
  check(r.evolution == 0.74 and r.peaceful == false and r.expansion == true, "enemy_overview: evolution, peaceful mode, expansion")
  check(#r.nests == 2, "enemy_overview: two nests on known ground (the unknown one hidden)")
  local n = r.nests[1]
  check(n and math.abs(n.center.x - 563) < 5, "enemy_overview: nearest nest first")
  local sp, worms, units = {}, {}, {}
  for _, s in ipairs(n.spawners) do sp[s.name] = s.count end
  for _, w in ipairs(n.worms) do worms[w.name] = w end
  for _, u in ipairs(n.units) do units[u.name] = u.count end
  check(sp["biter-spawner"] == 2 and sp["spitter-spawner"] == 1, "enemy_overview: spawners by type")
  check(worms["small-worm-turret"].count == 2 and worms["big-worm-turret"].count == 1, "enemy_overview: worms by prototype")
  check(worms["big-worm-turret"].range == 38 and n.worms[1].name == "big-worm-turret",
    "enemy_overview: worm range from the prototype, biggest worm first")
  check(units["big-biter"] == 16 and units["medium-biter"] == 6, "enemy_overview: 16 big + 6 medium biters counted at the nest")
  check(n.units[1].name == "big-biter", "enemy_overview: units ordered by strength (max health)")
  check(n.distance_character == math.floor(math.sqrt((n.center.x - 500) ^ 2 + (n.center.y + 200) ^ 2) + 0.5),
    "enemy_overview: distance to the character")
  check(n.distance_spawn and n.distance_spawn > 500, "enemy_overview: distance to spawn")
  check(n.units_visible == true, "enemy_overview: nest in view reports units as visible")
  check(n.nearest_own and n.nearest_own.name == "gun-turret", "enemy_overview: nearest own entity")
  local far = r.nests[2]
  check(far.units_visible == false and #far.units == 0, "enemy_overview: units at a nest out of view are not reported")
  local w = {}
  for _, x in ipairs(r.weapons) do w[x.name] = x.range end
  check(w["gun-turret"] == 18 and w["laser-turret"] == 24 and w["tank-cannon"] == 30, "enemy_overview: our weapon ranges")
  check(r.worm_ranges["big-worm-turret"] == 38 and r.worm_ranges["small-worm-turret"] == 25,
    "enemy_overview: ranges of the worms present")
end

-- battle_report names everything, strongest first (point 29: four names by
-- count hid the big biters behind leftover small ones)
do
  local saved_c = c.position
  local r = combat.report({})
  local nest
  for _, cl in ipairs(r.enemy_clusters or {}) do
    if math.abs(cl.center.x - 563) < 8 then nest = cl end
  end
  check(nest ~= nil, "battle_report: the nest cluster exists")
  local names = {}
  for _, x in ipairs(nest and nest.names or {}) do names[#names + 1] = x.name end
  local joined = table.concat(names, ",")
  check(has(joined, "big-worm-turret") and has(joined, "big-biter") and has(joined, "medium-biter")
    and has(joined, "spitter-spawner"), "battle_report: every enemy name is listed")
  local bi, si = nil, nil
  for i, n in ipairs(names) do
    if n == "big-biter" then bi = i end
    if n == "small-worm-turret" then si = i end
  end
  check(bi and si and nest.names[bi].count == 16, "battle_report: 16 big biters counted")
  check(nest.names[1].name == "spitter-spawner" or nest.names[1].name == "biter-spawner",
    "battle_report: spawners first, then worms, then units")
  c.position = saved_c
end

-- =========================================================== logistic_network
local function inv(map)
  return {
    get_contents = function()
      local out = {}
      for k, v in pairs(map) do out[#out + 1] = { name = k, count = v, quality = "normal" } end
      return out
    end,
    get_item_count = function(name)
      if type(name) == "table" then name = name.name end
      return map[name] or 0
    end,
    is_empty = function() return next(map) == nil end,
  }
end
local function lchest(name, mode, x, y, map, unit)
  local e = { name = name, type = "logistic-container", position = { x = x, y = y }, force = pf, unit_number = unit,
    prototype = { logistic_mode = mode } }
  local i = inv(map)
  e.get_inventory = function() return i end
  e.get_item_count = i.get_item_count
  return e
end
local st1 = lchest("storage-chest", "storage", 1.5, 4.5, { ["iron-plate"] = 200, ["copper-cable"] = 50 }, 11)
local st2 = lchest("storage-chest", "storage", 2.5, 4.5, { ["iron-plate"] = 100 }, 12)
local pp = lchest("passive-provider-chest", "passive-provider", 5.5, 4.5, { ["steel-plate"] = 40 }, 13)
local rq = lchest("requester-chest", "requester", 8.5, 4.5, { ["iron-gear-wheel"] = 10 }, 14)
local rp1 = { name = "roboport", type = "roboport", position = { x = 0, y = -6 }, force = pf, unit_number = 21 }
local rp2 = { name = "roboport", type = "roboport", position = { x = 50, y = -6 }, force = pf, unit_number = 22 }
local net = {
  valid = true, network_id = 2,
  cells = { { owner = rp1, mobile = false }, { owner = rp2, mobile = false } },
  all_construction_robots = 263, available_construction_robots = 250,
  all_logistic_robots = 40, available_logistic_robots = 38,
  storages = { st1, st2 }, providers = { st1, st2, pp, rp1, rp2 }, requesters = { rq },
  requester_points = {
    { owner = rq, mode = 3, filters = { { name = "iron-gear-wheel", count = 100 } },
      targeted_items_deliver = { { name = "iron-gear-wheel", count = 30 } } },
    { owner = rq, mode = 3, filters = { { name = "steel-plate", count = 20 } }, targeted_items_deliver = {} },
  },
  get_item_count = function(name)
    local t = { ["iron-plate"] = 300, ["copper-cable"] = 50, ["steel-plate"] = 40, ["iron-gear-wheel"] = 0 }
    return t[name] or 0
  end,
}
rq.get_item_count = function(n) if n == "iron-gear-wheel" then return 10 end return 0 end
pf.logistic_networks = { nauvis = { net } }

do
  local r = logistics.logistic_network({})
  check(#r.networks == 1, "logistic_network: one network")
  local n = r.networks[1]
  check(n.id == 2 and n.cells == 2 and n.roboports == 2, "logistic_network: id, cells, roboports")
  check(n.construction.all == 263 and n.construction.available == 250, "logistic_network: construction robots all/free")
  check(n.logistic.all == 40 and n.logistic.available == 38, "logistic_network: logistic robots all/free")
  local s = n.storage["storage"]
  check(s and s.chests == 2 and s.items["iron-plate"] == 300 and s.total == 350, "logistic_network: storage chests summed")
  check(n.storage["passive-provider"].items["steel-plate"] == 40, "logistic_network: contents by chest type")
  check(n.storage["requester"].items["iron-gear-wheel"] == 10, "logistic_network: requester chest contents listed")
  local req = {}
  for _, q in ipairs(n.requests) do req[q.item] = q end
  local g = req["iron-gear-wheel"]
  check(g and g.requested == 100 and g.have == 10 and g.incoming == 30 and g.missing == 60 and g.in_network == 0,
    "logistic_network: open request = requested - have - on the way, with network stock")
  check(req["steel-plate"] and req["steel-plate"].missing == 20 and req["steel-plate"].in_network == 40,
    "logistic_network: request the network could serve")
  check(n.area and n.area.x1 <= 0 and n.area.x2 >= 50, "logistic_network: roboport extent")
end
do
  surface.find_logistic_network_by_position = function(pos) if pos.x < 100 then return net end end
  local r = logistics.logistic_network({ x = 3, y = 4 })
  check(#r.networks == 1 and r.networks[1].id == 2, "logistic_network: network at a position")
  local e = err_of(function() logistics.logistic_network({ x = 500, y = 4 }) end)
  check(has(e, "no logistic network"), "logistic_network: no network at a position explains itself")
end

-- ================================================================ find_items
prototypes.item["uranium-238"] = { name = "uranium-238" }
local function chest(name, x, y, map)
  local e = add { name = name, type = "container", position = { x = x, y = y }, force = pf }
  local i = inv(map)
  e.get_inventory = function(k) if k == defines.inventory.chest then return i end end
  return e
end
chest("steel-chest", 92.5, 18.5, { ["uranium-238"] = 500 })
chest("steel-chest", -3.5, 2.5, { ["uranium-238"] = 20, ["iron-plate"] = 5 })
local cent = add { name = "centrifuge", type = "assembling-machine", position = { x = 80.5, y = 10.5 }, force = pf }
local cin, cout = inv({ ["uranium-ore"] = 10 }), inv({ ["uranium-238"] = 7, ["uranium-235"] = 1 })
cent.get_inventory = function(k)
  if k == defines.inventory.crafter_input then return cin end
  if k == defines.inventory.crafter_output then return cout end
end
local function belt(x, y, n)
  local line = { get_item_count = function(name) if name == "uranium-238" then return n end return 0 end }
  return add { name = "transport-belt", type = "transport-belt", position = { x = x, y = y }, force = pf,
    get_max_transport_line_index = function() return 2 end,
    get_transport_line = function() return line end }
end
belt(70.5, 10.5, 2); belt(71.5, 10.5, 3); belt(72.5, 10.5, 1) -- one belt run: 12 items
belt(10.5, 50.5, 1)                                            -- a lone belt elsewhere: 2
local wagon = add { name = "cargo-wagon", type = "cargo-wagon", position = { x = 300, y = 5 }, force = pf }
local winv = inv({ ["uranium-238"] = 1000 })
wagon.get_inventory = function(k) if k == defines.inventory.cargo_wagon then return winv end end
add { name = "item-on-ground", type = "item-entity", position = { x = 100.5, y = 100.5 }, force = nf,
  stack = { valid_for_read = true, name = "uranium-238", count = 1, quality = { name = "normal" } } }
add { name = "item-on-ground", type = "item-entity", position = { x = 900.5, y = 900.5 }, force = nf,
  stack = { valid_for_read = true, name = "uranium-238", count = 3, quality = { name = "normal" } } }
local ins = add { name = "inserter", type = "inserter", position = { x = 81.5, y = 12.5 }, force = pf,
  held_stack = { valid_for_read = true, name = "uranium-238", count = 1, quality = { name = "normal" } } }

do
  local r = find_items.find_items({ name = "uranium-238" })
  check(r.total == 500 + 20 + 7 + 12 + 2 + 1000 + 1 + 1, "find_items: total over every place (got " .. tostring(r.total) .. ")")
  check(r.places[1].kind == "wagon" and r.places[1].count == 1000, "find_items: biggest place first (the wagon)")
  check(r.places[2].name == "steel-chest" and r.places[2].x == 92.5, "find_items: then the chest at (92.5, 18.5)")
  local belts, out_ = nil, nil
  for _, p in ipairs(r.places) do
    if p.kind == "belt" and p.count == 12 then belts = p end
    if p.kind == "machine_output" then out_ = p end
  end
  check(belts and belts.tiles == 3, "find_items: adjacent belts merge into one run with tile count")
  check(out_ and out_.name == "centrifuge" and out_.count == 7, "find_items: machine output counted apart from input")
  check(r.by_kind.ground == 1, "find_items: items on the ground only on explored ground")
  check(r.by_kind.inserter == 1, "find_items: an inserter's hand counts")
end
do
  local r = find_items.find_items({ name = "uranium-238", x1 = 60, y1 = 0, x2 = 100, y2 = 20 })
  check(r.total == 500 + 7 + 12 + 1, "find_items: area limits the search")
  local e = err_of(function() find_items.find_items({ name = "no-such-item" }) end)
  check(has(e, "unknown item"), "find_items: unknown item refused")
end

-- ================================================================ trace_rail
-- a straight line of 5 rails (x 1..9, y 1) ending at both sides; a second
-- line 4 tiles past the east end (gap); a stop at the west end; a train.
local rails = {}
for i = 0, 4 do
  rails[i] = add { name = "straight-rail", type = "straight-rail", position = { x = 1 + 2 * i, y = 1 }, force = pf, direction = 4, unit_number = 100 + i }
end
local other = add { name = "straight-rail", type = "straight-rail", position = { x = 15, y = 1 }, force = pf, direction = 4, unit_number = 200 }
for i = 0, 4 do
  local r = rails[i]
  r.get_connected_rail = function(o)
    if o.rail_connection_direction ~= defines.rail_connection_direction.straight then return nil end
    if o.rail_direction == defines.rail_direction.front then return rails[i + 1] end
    return rails[i - 1]
  end
  r.get_rail_end = function(d)
    local dx = (d == defines.rail_direction.front) and 1 or -1
    return { location = { position = { x = r.position.x + dx, y = 1 }, direction = 4 } }
  end
end
other.get_connected_rail = function() return nil end
other.get_rail_end = function(d) return { location = { position = { x = other.position.x + ((d == 0) and 1 or -1), y = 1 } } } end
add { name = "train-stop", type = "train-stop", position = { x = 1, y = 3 }, force = pf, backer_name = "Erz West", connected_rail = rails[0] }
add { name = "rail-signal", type = "rail-signal", position = { x = 5.5, y = 2.5 }, force = pf,
  get_connected_rails = function() return { rails[2] } end }
local loco = { name = "locomotive", position = { x = 5, y = 1 } }
local train = { id = 7, state = defines.train_state.wait_station, carriages = { loco, {} },
  front_end = { rail = rails[2] }, back_end = { rail = rails[1] }, station = { backer_name = "Erz West" } }
game.train_manager = { get_trains = function() return { train } end }
known["0,0"] = true

do
  local r = rail_trace.trace_rail({ x = 5, y = 1.4 })
  check(r.pieces == 5 and r.counts["straight-rail"] == 5, "trace_rail: five pieces on the line")
  check(#r.ends == 2, "trace_rail: two open ends")
  local east
  for _, e in ipairs(r.ends) do if e.x == 10 then east = e end end
  check(east and east.gap and east.gap.distance and east.gap.distance <= 5, "trace_rail: the east end has a gap to the next rail")
  check(#r.stops == 1 and r.stops[1].name == "Erz West", "trace_rail: stops on the line")
  check(r.signals == 1, "trace_rail: signals on the line")
  check(#r.trains == 1 and r.trains[1].id == 7 and r.trains[1].station == "Erz West", "trace_rail: trains on the line")
  local e = err_of(function() rail_trace.trace_rail({ x = 400, y = 400 }) end)
  check(has(e, "unexplored"), "trace_rail: unexplored point refused")
  known["12,12"] = true
  e = err_of(function() rail_trace.trace_rail({ x = 400, y = 400 }) end)
  check(has(e, "no rail"), "trace_rail: no rail near the point explains itself")
end

if failures > 0 then
  print(failures .. " check(s) failed")
  os.exit(1)
end
print("all query tool checks passed")
os.exit(0)
