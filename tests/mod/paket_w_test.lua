-- Offline tests for Paket W (0.3.5): combat from a vehicle (fight with
-- stand-off outside worm range, weapon choice, retreat; defend_area from a
-- parked vehicle), service_vehicle (fuel, ammo, repair on foot), armor-grid
-- equipment, chest limits, logistic requests and inserter filters.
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
  inventory = { car_ammo = 1, chest = 2, cargo_wagon = 3, character_armor = 4, character_main = 5,
    character_guns = 6, character_ammo = 7, fuel = 8 },
  shooting = { not_shooting = 0, shooting_enemies = 1 },
  riding = { acceleration = { nothing = 0, accelerating = 1, braking = 2, reversing = 3 },
    direction = { left = 0, straight = 1, right = 2 } },
}
local pf, ef = { name = "player" }, { name = "enemy" }
_G.game = { tick = 0, forces = { player = pf, enemy = ef }, connected_players = {} }

-- inventories ---------------------------------------------------------------
local function inventory(size, accepts)
  local slots = {}
  local inv = {}
  for i = 1, size do
    local s = { valid_for_read = false }
    s.clear = function() s.valid_for_read, s.name, s.count = false, nil, nil end
    -- tools (repair packs) carry durability like the engine's stacks: the
    -- top item's remaining durability; draining past it uses up whole items
    s.drain_durability = function(a)
      while a > 0 and s.valid_for_read do
        if a < s.durability then s.durability = s.durability - a; return end
        a = a - s.durability
        s.count = s.count - 1
        if s.count == 0 then s.clear() else s.durability = prototypes.item[s.name].get_durability() end
      end
    end
    slots[i] = s
  end
  setmetatable(inv, { __index = function(_, k) if type(k) == "number" then return slots[k] end end, __len = function() return size end })
  inv.insert = function(st)
    local left = st.count or 1
    for i = 1, size do
      if left == 0 then break end
      local s = slots[i]
      if (not accepts or accepts(i, st.name)) then
        if s.valid_for_read and s.name == st.name then
          s.count = s.count + left; left = 0
        elseif not s.valid_for_read then
          s.valid_for_read, s.name, s.count = true, st.name, left; left = 0
          local p = prototypes.item[st.name]
          s.durability = p and p.get_durability and p.get_durability() or nil
        end
      end
    end
    return (st.count or 1) - left
  end
  inv.get_item_count = function(name)
    if type(name) == "table" then name = name.name end
    local n = 0
    for i = 1, size do if slots[i].valid_for_read and (name == nil or slots[i].name == name) then n = n + slots[i].count end end
    return n
  end
  inv.remove = function(st)
    local left = st.count or 1
    for i = 1, size do
      local s = slots[i]
      if left > 0 and s.valid_for_read and s.name == st.name then
        local take = math.min(left, s.count)
        s.count = s.count - take; left = left - take
        if s.count == 0 then s.valid_for_read = false; s.name = nil end
      end
    end
    return (st.count or 1) - left
  end
  inv.get_contents = function()
    local t, out = {}, {}
    for i = 1, size do if slots[i].valid_for_read then t[slots[i].name] = (t[slots[i].name] or 0) + slots[i].count end end
    for k, v in pairs(t) do out[#out + 1] = { name = k, count = v, quality = "normal" } end
    return out
  end
  inv._slots = slots
  return inv
end

-- prototypes -------------------------------------------------------------------
local function gun(name, range) return { name = name, attack_parameters = { range = range } } end
_G.prototypes = {
  item = {
    ["cannon-shell"] = { name = "cannon-shell", type = "ammo", stack_size = 200 },
    ["piercing-rounds-magazine"] = { name = "piercing-rounds-magazine", type = "ammo", stack_size = 200 },
    coal = { name = "coal", type = "item", fuel_value = 4e6 },
    ["repair-pack"] = { name = "repair-pack", type = "repair-tool", speed = 2, get_durability = function() return 300 end },
    ["iron-plate"] = { name = "iron-plate", type = "item" },
    ["energy-shield-equipment"] = { name = "energy-shield-equipment", type = "item",
      place_as_equipment_result = { name = "energy-shield-equipment" } },
    ["solar-panel-equipment"] = { name = "solar-panel-equipment", type = "item",
      place_as_equipment_result = { name = "solar-panel-equipment" } },
    ["modular-armor"] = { name = "modular-armor", type = "armor" },
  },
  entity = {},
}

-- world ----------------------------------------------------------------------------
local world = {}
local function add(t) t.valid = true; world[#world + 1] = t; return t end
local function near(e, o)
  local p = o.position
  if not p then return true end
  local px, py = p.x or p[1], p.y or p[2]
  local r = o.radius or 1
  return (e.position.x - px) ^ 2 + (e.position.y - py) ^ 2 <= r * r
end
local surface = {
  name = "nauvis", index = 1,
  find_entities_filtered = function(o)
    local out = {}
    for _, e in ipairs(world) do
      local ok = e.valid and near(e, o)
      if ok and o.force and e.force ~= o.force then ok = false end
      if ok and o.type then
        local ts = type(o.type) == "table" and o.type or { o.type }
        local hit = false
        for _, t in ipairs(ts) do if t == e.type then hit = true end end
        ok = hit
      end
      if ok then out[#out + 1] = e end
    end
    return out
  end,
}

local main = inventory(40)
local c = {
  valid = true, name = "character", type = "character", force = pf, surface = surface,
  position = { x = 0, y = 0 }, reach_distance = 10,
  get_main_inventory = function() return main end,
}
c.get_inventory = function(k) if k == defines.inventory.character_main then return main end return c._invs and c._invs[k] end
-- like LuaControl on a character: count and remove cover every inventory
-- (main first, then the equipment slots in c._invs)
local function char_invs()
  local out = { main }
  for _, k in ipairs({ "character_guns", "character_ammo", "character_armor" }) do
    local inv = c._invs and c._invs[defines.inventory[k]]
    if inv then out[#out + 1] = inv end
  end
  return out
end
c.get_item_count = function(n)
  local total = 0
  for _, inv in ipairs(char_invs()) do total = total + inv.get_item_count(n) end
  return total
end
c.remove_item = function(st)
  local got = 0
  for _, inv in ipairs(char_invs()) do
    if got >= (st.count or 1) then break end
    got = got + inv.remove({ name = st.name, count = (st.count or 1) - got })
  end
  return got
end
c.insert = function(st) return main.insert(st) end

package.preload["scripts.companion"] = function()
  return {
    require_companion = function() return c end, get = function() return c end,
    context = function() return "tester" end, name_of = function() return "Tim" end,
  }
end
package.preload["scripts.vision"] = function()
  local function all(list) local o = {} for _, e in ipairs(list) do if e.valid then o[#o + 1] = e end end return o end
  return { filter_known = all, filter_visible = all, check_walk_goal = function() end,
    is_visible = function() return true end, view_radius = function() return 32 end,
    is_known = function() return true end, explore_radius = function() return 64 end }
end
package.preload["scripts.provenance"] = function() return { record = function() end } end
package.preload["scripts.actions.walk"] = function()
  return { begin = function() end, step = function() return nil end }
end
package.preload["scripts.actions.approach"] = function()
  return {
    ensure = function() return "ok" end,
    find_entity_near = function(_, pos)
      for _, e in ipairs(world) do
        if e.valid and math.abs(e.position.x - pos.x) < 1 and math.abs(e.position.y - pos.y) < 1 then return e end
      end
    end,
  }
end

local vf = require("scripts.actions.vehicle_fight")
local fight = require("scripts.actions.fight")
local defend = require("scripts.actions.defend")
local service = require("scripts.actions.vehicle_service")
local configure = require("scripts.actions.configure")
local equipment = require("scripts.equipment")

-- a tank: gun 1 = cannon (30), gun 2 = machine gun (20)
local function make_tank(x, y)
  local ammo = inventory(3, function(i, name)
    return (i == 1 and name == "cannon-shell") or (i == 2 and name == "piercing-rounds-magazine")
  end)
  local fuel = inventory(2)
  local t = add { name = "tank", type = "car", force = pf, surface = surface, position = { x = x, y = y }, orientation = 0, speed = 0,
    health = 2000, max_health = 2000,
    -- a real tank has a collision mask and box; the drive guard refuses one it can't read (#74)
    prototype = { indexed_guns = { gun("tank-cannon", 30), gun("tank-machine-gun", 20) },
      collision_mask = { layers = { object = true, player = true, train = true } },
      collision_box = { left_top = { x = -0.9, y = -1.3 }, right_bottom = { x = 0.9, y = 1.3 } },
      has_flag = function() return false end, repair_speed_modifier = 1 },
    selected_gun_index = 2 }
  t.get_inventory = function(k) if k == defines.inventory.car_ammo then return ammo end end
  t.get_fuel_inventory = function() return fuel end
  t.set_driver = function(ch) ch.vehicle = t; t.driver = ch end
  t._ammo, t._fuel = ammo, fuel
  return t
end
local function enemy(name, type_, x, y, range)
  return add { name = name, type = type_, force = ef, position = { x = x, y = y }, unit_number = #world + 1000,
    prototype = { attack_parameters = range and { range = range } or nil } }
end

-- ------------------------------------------------------------------ stand-off math
do
  local worms = { { e = { valid = true, position = { x = 0, y = 0 } }, range = 25 } }
  local p = vf.standoff({ x = 0, y = 60 }, { x = 0, y = 0 }, 28, worms, worms[1].e)
  check(p and math.abs(p.y - 28) < 0.01 and math.abs(p.x) < 0.01, "standoff: 28 tiles out on the line toward us")
  local big = { { e = { valid = true, position = { x = 0, y = 0 } }, range = 38 } }
  check(vf.standoff({ x = 0, y = 60 }, { x = 0, y = 0 }, 28, big, big[1].e) == nil,
    "standoff: none when the worm outranges the weapon")
  -- spawner at (0,0), a worm at (-10,20) covers the direct stand-off point: swing around it
  local w2 = { { e = { valid = true, position = { x = -10, y = 20 } }, range = 15 } }
  local q = vf.standoff({ x = 0, y = 60 }, { x = 0, y = 0 }, 28, w2, nil)
  check(q and q.x > 5 and math.sqrt((q.x + 10) ^ 2 + (q.y - 20) ^ 2) >= 18, "standoff: swings around a covering worm (+margin)")
  -- a worm right next to the spawner covers every stand-off point reachable in a straight line
  local w3 = { { e = { valid = true, position = { x = 0, y = 10 } }, range = 25 } }
  check(vf.standoff({ x = 0, y = 60 }, { x = 0, y = 0 }, 28, w3, nil) == nil, "standoff: none when worms cover every approach")
end

do
  local guns = { { index = 1, name = "tank-cannon", range = 30, ammo = 5 }, { index = 2, name = "tank-machine-gun", range = 20, ammo = 50 } }
  check(vf.choose_gun(guns, "auto", "turret").index == 1, "choose_gun: cannon for buildings")
  check(vf.choose_gun(guns, "auto", "unit").index == 2, "choose_gun: machine gun for units")
  check(vf.choose_gun(guns, "machine-gun", "turret").index == 2, "choose_gun: requested weapon wins")
  guns[1].ammo = 0
  check(vf.choose_gun(guns, "auto", "turret").index == 2, "choose_gun: falls back to the loaded gun")
  check(vf.choose_gun(guns, "cannon", "turret") == nil, "choose_gun: requested weapon without ammo = none")
end

-- ------------------------------------------------------------------ fight from the tank
local tank = make_tank(0, 60)
tank._ammo.insert({ name = "cannon-shell", count = 20 })
tank._ammo.insert({ name = "piercing-rounds-magazine", count = 50 })
c.vehicle = tank
c.position = tank.position
local worm = enemy("small-worm-turret", "turret", 0, 0, 25)
local big = enemy("big-worm-turret", "turret", 300, 0, 38)

do
  local task = { radius = 40, target = { x = 0, y = 0 } }
  fight.start(task)
  check(task._vfight ~= nil and task._fight == nil, "fight: in a vehicle it fights with the vehicle")
  local r = fight.tick(task)
  check(r == nil, "fight: still running")
  check(task._vfight.goal and math.abs(task._vfight.goal.y - 28) < 0.01, "fight: drives to the stand-off point 28 tiles out")
  check(c.riding_state and c.riding_state.acceleration ~= defines.riding.acceleration.nothing, "fight: steering the tank")
  check(c.shooting_state.state == defines.shooting.not_shooting, "fight: not shooting out of range")
  -- arrive at the stand-off point
  tank.position = { x = 0, y = 28.5 }
  game.tick = 100
  fight.tick(task)
  check(c.shooting_state.state == defines.shooting.shooting_enemies and c.shooting_state.position.y == 0,
    "fight: shoots the worm from stand-off")
  check(tank.selected_gun_index == 1, "fight: cannon selected for the worm")
  -- the worm dies; nothing else in radius -> done
  worm.valid = false
  game.tick = 200
  r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "1 kill"), "fight: area cleared with one kill")
end

do -- a worm that outranges the cannon is left and reported
  tank.position = { x = 300, y = 60 }
  local task = { radius = 40, target = { x = 300, y = 0 } }
  fight.start(task)
  local r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "big-worm-turret") and has(r.detail, "worms' range"),
    "fight: outranging worm skipped and named")
  big.valid = false
end

do -- retreat below the health threshold
  tank.position = { x = 0, y = 60 }
  local u = enemy("big-biter", "unit", 0, 45)
  local task = { radius = 40, target = { x = 0, y = 40 }, flee_below = 0.4 }
  fight.start(task)
  fight.tick(task)
  check(c.shooting_state.state == defines.shooting.shooting_enemies and tank.selected_gun_index == 2,
    "fight: shoots a unit in range with the machine gun, where it is")
  tank.health = 500
  tank.position = { x = 0, y = 50 }
  local r = fight.tick(task)
  check(r == nil and task._vfight.retreating, "fight: below flee_below it retreats")
  check(c.shooting_state.state == defines.shooting.shooting_enemies and tank.selected_gun_index == 2,
    "fight: keeps firing the machine gun at units in range while retreating")
  tank.position = { x = 0, y = 61 }
  r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "retreated"), "fight: retreat ends at the start point")
  u.valid = false
end

do -- units closing in: back off away from them while firing
  tank.position = { x = 0, y = 60 }
  tank.health = 2000
  local u = enemy("big-biter", "unit", 0, 52)
  local task = { radius = 40, target = { x = 0, y = 40 } }
  fight.start(task)
  game.tick = 5000
  fight.tick(task)
  local g = task._vfight.kite_goal
  check(g and g.y > 70, "fight: kites away from close units")
  check(c.shooting_state.state == defines.shooting.shooting_enemies and c.shooting_state.position.y == 52,
    "fight: fires at the closing unit while backing off")
  -- the leash: backing off never leaves radius + 30 around the anchor
  check(vf.kite_goal({ x = 0, y = 108 }, { x = 0, y = 100 }, {}, { x = 0, y = 40 }, 70) == nil,
    "fight: never backs off beyond the leash (stands and fights there)")
  local inside = vf.kite_goal({ x = 0, y = 60 }, { x = 0, y = 52 }, {}, { x = 0, y = 40 }, 70)
  check(inside and inside.y > 70, "fight: backs off straight away from the units inside the leash")
  local w = { { e = { valid = true, position = { x = 0, y = 85 } }, range = 25 } }
  local side = vf.kite_goal({ x = 0, y = 60 }, { x = 0, y = 52 }, w, { x = 0, y = 40 }, 70)
  check(side == nil or math.sqrt(side.x ^ 2 + (side.y - 85) ^ 2) >= 28, "fight: backing off avoids worm range")
  u.valid = false
  game.tick = 5101
  local r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "1 kill"), "fight: a unit shot while kiting counts as a kill")
end

do -- #5: the retreat never rams an own building; blocked, it stops and names it
  local t2 = make_tank(400, 50)
  t2.prototype.collision_mask = { layers = { object = true } }
  t2.prototype.collision_box = { left_top = { x = -0.9, y = -1.3 }, right_bottom = { x = 0.9, y = 1.3 } }
  t2._ammo.insert({ name = "piercing-rounds-magazine", count = 50 })
  c.vehicle = t2
  local task = { radius = 40, target = { x = 400, y = 30 }, flee_below = 0.4 }
  fight.start(task) -- home = (400, 50)
  local u = enemy("big-biter", "unit", 400, 20)
  t2.position = { x = 400, y = 40 }
  t2.orientation = 0.5 -- facing south, toward home
  t2.health = 500
  local pole = add { name = "small-electric-pole", type = "electric-pole", force = pf, position = { x = 400, y = 42 },
    bounding_box = { left_top = { x = 399.85, y = 41.85 }, right_bottom = { x = 400.15, y = 42.15 } },
    prototype = { collision_mask = { layers = { object = true } } } }
  local r
  for i = 1, 4 do
    game.tick = 20000 + i * 60
    r = fight.tick(task)
    if r then break end
  end
  check(r and r.status == "failed" and has(r.detail, "small-electric-pole at (400.0, 42.0)"),
    "fight: a retreat blocked by an own pole stops and names it ('" .. tostring(r and r.detail) .. "')")
  check(c.riding_state.acceleration ~= defines.riding.acceleration.accelerating, "fight: never accelerates into it")
  pole.valid, u.valid, t2.valid = false, false, false
  c.vehicle = tank
end

do -- no ammo refused at start
  local empty = make_tank(50, 50)
  c.vehicle = empty
  local e = err_of(function() fight.start({ radius = 20 }) end)
  check(has(e, "no ammo loaded"), "fight: a vehicle without ammo is refused")
  c.vehicle = tank
end

do -- defend_area from the parked tank
  tank.position = { x = 0, y = 60 }
  tank.health = 2000
  local u = enemy("medium-biter", "unit", 5, 45)
  local task = { radius = 16, center = { x = 0, y = 60 } }
  defend.start(task)
  game.tick = 1000
  defend.tick(task)
  check(c.shooting_state.state == defines.shooting.shooting_enemies and c.shooting_state.position.x == 5,
    "defend_area: the parked tank shoots an enemy in range")
  check(c.riding_state.acceleration == defines.riding.acceleration.braking, "defend_area: the tank stays put")
  u.valid = false
end

-- ------------------------------------------------------------------ service_vehicle
do
  main.insert({ name = "coal", count = 50 })
  main.insert({ name = "cannon-shell", count = 30 })
  main.insert({ name = "repair-pack", count = 10 })
  tank.health = 1100
  c.vehicle = tank
  c.driving = true
  local task = { fuel = { coal = 50 }, ammo = { ["cannon-shell"] = 30 } }
  service.start(task)
  local r
  for _ = 1, 1000 do
    r = service.tick(task)
    if r then break end
    if c.driving == false and c.vehicle == tank then c.vehicle = nil end
  end
  check(r and r.status == "done", "service_vehicle: done")
  check(tank._fuel.get_item_count("coal") == 50 and main.get_item_count("coal") == 0, "service_vehicle: 50 coal fuelled")
  check(tank._ammo.get_item_count("cannon-shell") == 20 + 30, "service_vehicle: cannon shells loaded into the cannon slot")
  check(tank.health == 2000, "service_vehicle: repaired to full")
  -- base 2.x numbers via scripts/repair.lua: 300 durability x speed 2 = 600 HP per pack
  local top
  for i = 1, #main do if main[i].valid_for_read and main[i].name == "repair-pack" then top = main[i] end end
  check(main.get_item_count("repair-pack") == 9 and top and top.durability == 150,
    "service_vehicle: 900 HP = 1.5 packs at 600 each, the started pack stays with half its durability")
  check(has(r.detail, "repaired 900 HP with 1.5 repair packs"), "service_vehicle: report names HP and packs ("
    .. tostring(r.detail) .. ")")
  check(c.vehicle == tank and has(r.detail, "back at the wheel"), "service_vehicle: back in the driver's seat")
  local e = err_of(function() service.start({ fuel = { coal = 5 } }) end)
  check(has(e, "I carry 0 coal"), "service_vehicle: missing items refused up front")
end

do -- repair-only service that runs out of packs with damage left fails (stops chained jobs)
  main.remove({ name = "repair-pack", count = main.get_item_count("repair-pack") })
  main.insert({ name = "repair-pack", count = 1 }) -- 600 HP
  c.vehicle = nil
  c.driving = false
  tank.health = 1000
  local task = { repair = true }
  service.start(task)
  local r
  for _ = 1, 1000 do
    r = service.tick(task)
    if r then break end
  end
  check(r and r.status == "failed" and tank.health == 1600 and has(r.detail, "out of repair packs"),
    "service_vehicle: repair-only, packs ran out with damage left -> failed (" .. tostring(r and r.detail) .. ")")
  -- with fuel as well, the fuel was delivered: done, the report says NOT at full health
  main.insert({ name = "repair-pack", count = 1 })
  main.insert({ name = "coal", count = 5 })
  tank._fuel.remove({ name = "coal", count = 50 })
  tank.health = 1000
  local task2 = { fuel = { coal = 5 }, repair = true }
  service.start(task2)
  local r2
  for _ = 1, 1000 do
    r2 = service.tick(task2)
    if r2 then break end
  end
  check(r2 and r2.status == "done" and has(r2.detail, "NOT at full health") and has(r2.detail, "fuel 5 coal"),
    "service_vehicle: fuel + repair, packs ran out -> done, says NOT at full health (" .. tostring(r2 and r2.detail) .. ")")
  tank.health = 2000
end

do -- a vehicle moved to another surface is neither loaded nor repaired
  main.insert({ name = "coal", count = 5 })
  main.insert({ name = "repair-pack", count = 1 })
  c.vehicle = nil
  tank.health = 1000
  tank.surface = { name = "elsewhere", index = 2 }
  local fuel_before = tank._fuel.get_item_count("coal")
  local task = { fuel = { coal = 5 }, repair = true, target = { x = tank.position.x, y = tank.position.y } }
  service.start(task)
  task._sv.car = tank -- picked before it moved
  local r
  for _ = 1, 100 do
    r = service.tick(task)
    if r then break end
  end
  check(r and r.status == "failed" and has(r.detail, "another surface") and tank.health == 1000
    and tank._fuel.get_item_count("coal") == fuel_before,
    "service_vehicle: vehicle on another surface -> failed, nothing moved or healed (" .. tostring(r and r.detail) .. ")")
  tank.surface = surface
  tank.health = 2000
  main.remove({ name = "coal", count = 5 })
end

do -- the vehicle moves away or is destroyed after the first tick: refused, the work done is reported
  local function run_until_lost(lose, x)
    main.remove({ name = "repair-pack", count = main.get_item_count("repair-pack") })
    main.insert({ name = "coal", count = 5 })
    main.insert({ name = "repair-pack", count = 2 })
    c.vehicle = nil
    local v = make_tank(x, x)
    v.health = 1000
    local task = { fuel = { coal = 5 }, repair = true, target = { x = x, y = x } }
    service.start(task)
    local r = service.tick(task) -- loads the fuel and heals once
    if not r then
      lose(v)
      r = service.tick(task)
    end
    return r
  end
  local r = run_until_lost(function(v) v.surface = { name = "elsewhere", index = 2 } end, 70)
  check(r and r.status == "failed" and has(r.detail, "another surface") and has(r.detail, "fuel 5 coal")
    and has(r.detail, "repaired 2 HP"),
    "service_vehicle: moved to another surface after a tick -> failed, says what was done (" .. tostring(r and r.detail) .. ")")
  local r2 = run_until_lost(function(v) v.valid = false end, 80)
  check(r2 and r2.status == "failed" and has(r2.detail, "gone") and has(r2.detail, "fuel 5 coal")
    and has(r2.detail, "repaired 2 HP"),
    "service_vehicle: destroyed after a tick -> failed, says what was done (" .. tostring(r2 and r2.detail) .. ")")
end

do -- the repair walk fails after the fuel went in: failed, the fuel is still reported
  main.remove({ name = "repair-pack", count = main.get_item_count("repair-pack") })
  main.insert({ name = "coal", count = 5 })
  main.insert({ name = "repair-pack", count = 1 })
  c.vehicle = nil
  local v = make_tank(110, 110)
  v.health = 1000
  local ap = require("scripts.actions.approach")
  local real, calls = ap.ensure, 0
  ap.ensure = function()
    calls = calls + 1
    if calls == 1 then return "ok" end
    return { status = "failed", detail = "couldn't get in range: no path" }
  end
  local task = { fuel = { coal = 5 }, repair = true, target = { x = 110, y = 110 } }
  service.start(task)
  local r
  for _ = 1, 10 do
    r = service.tick(task)
    if r then break end
  end
  ap.ensure = real
  check(r and r.status == "failed" and has(r.detail, "no path") and has(r.detail, "fuel 5 coal"),
    "service_vehicle: approach fails after loading -> failed, says the fuel went in (" .. tostring(r and r.detail) .. ")")
  v.valid = false
end

do -- fuel + repair where no fuel fits and the repair can't happen: failed, says 0 moved
  main.remove({ name = "repair-pack", count = main.get_item_count("repair-pack") })
  main.insert({ name = "coal", count = 5 })
  c.vehicle = nil
  local v = make_tank(90, 90)
  v.health = 1000
  v._fuel.insert({ name = "wood", count = 50 })
  v._fuel.insert({ name = "solid-fuel", count = 50 })
  local task = { fuel = { coal = 5 }, repair = true, target = { x = 90, y = 90 } }
  service.start(task)
  local r
  for _ = 1, 50 do
    r = service.tick(task)
    if r then break end
  end
  check(r and r.status == "failed" and has(r.detail, "fuel 0 coal") and has(r.detail, "NOT repaired"),
    "service_vehicle: nothing loaded and repair incomplete -> failed (" .. tostring(r and r.detail) .. ")")
  main.remove({ name = "coal", count = 5 })
  v.valid = false
end

do -- #64: the gun's own magazines are never loaded into the vehicle
  local gun_ammo = inventory(3)
  gun_ammo.insert({ name = "piercing-rounds-magazine", count = 10 })
  c._invs = { [defines.inventory.character_ammo] = gun_ammo }
  main.insert({ name = "piercing-rounds-magazine", count = 20 })
  c.vehicle = nil
  local v = make_tank(95, 95)
  local e = err_of(function()
    service.start({ ammo = { ["piercing-rounds-magazine"] = 30 }, repair = false, target = { x = 95, y = 95 } })
  end)
  check(has(e, "I carry 20 piercing-rounds-magazine in my main inventory, not 30")
    and has(e, "10 more are in my ammo slots and are not handed out"),
    "service_vehicle: equipped ammo is not counted as carried (" .. tostring(e) .. ")")
  local task = { ammo = { ["piercing-rounds-magazine"] = 20 }, repair = false, target = { x = 95, y = 95 } }
  service.start(task)
  local r
  for _ = 1, 50 do
    r = service.tick(task)
    if r then break end
  end
  -- the gun's 10 leave between start and loading: still only main inventory
  check(r and r.status == "done" and v._ammo.get_item_count("piercing-rounds-magazine") == 20
    and gun_ammo.get_item_count("piercing-rounds-magazine") == 10,
    "service_vehicle: 20 loaded from the main inventory, the gun keeps its 10 (" .. tostring(r and r.detail) .. ")")
  -- short at loading time: says how many it really had, not "no room"
  main.insert({ name = "piercing-rounds-magazine", count = 5 })
  local task2 = { ammo = { ["piercing-rounds-magazine"] = 5 }, repair = false, target = { x = 95, y = 95 } }
  service.start(task2)
  main.remove({ name = "piercing-rounds-magazine", count = 3 })
  local r2
  for _ = 1, 50 do
    r2 = service.tick(task2)
    if r2 then break end
  end
  check(r2 and has(r2.detail, "ammo 2 piercing-rounds-magazine (I only had 2; 10 more are in my ammo slots")
    and gun_ammo.get_item_count("piercing-rounds-magazine") == 10,
    "service_vehicle: a shortfall at loading time names the real reason (" .. tostring(r2 and r2.detail) .. ")")
  c._invs = nil
  v.valid = false
end

-- ------------------------------------------------------------------ armor grid
do
  local grid_items = {}
  local grid = {
    width = 5, height = 5, shield = 0, max_shield = 100, available_in_batteries = 0, battery_capacity = 0,
    put = function(o)
      if #grid_items >= 3 then return nil end
      grid_items[#grid_items + 1] = o.name
      return { name = o.name }
    end,
    get_contents = function()
      local t, out = {}, {}
      for _, n in ipairs(grid_items) do t[n] = (t[n] or 0) + 1 end
      for k, v in pairs(t) do out[#out + 1] = { name = k, count = v, quality = "normal" } end
      return out
    end,
    take_all = function()
      local out = {}
      local t = {}
      for _, n in ipairs(grid_items) do t[n] = (t[n] or 0) + 1 end
      for k, v in pairs(t) do out[#out + 1] = { name = k, count = v, quality = "normal" } end
      grid_items = {}
      return out
    end,
    get_generator_energy = function() return 0 end,
  }
  local armor = inventory(1)
  armor._slots[1] = { valid_for_read = true, name = "modular-armor", count = 1, grid = grid }
  c._invs = { [defines.inventory.character_armor] = armor, [defines.inventory.character_guns] = inventory(3),
    [defines.inventory.character_ammo] = inventory(3) }
  main.insert({ name = "energy-shield-equipment", count = 2 })
  main.insert({ name = "solar-panel-equipment", count = 4 })
  local r = equipment.equip({ armor_equipment = { ["energy-shield-equipment"] = 2, ["solar-panel-equipment"] = 4 } })
  check(r.placed_equipment["energy-shield-equipment"] == 2, "equip: two shields into the grid")
  check(r.placed_equipment["solar-panel-equipment"] == 1 and r.equipment_notes and has(r.equipment_notes[1], "no free room"),
    "equip: a full grid stops and says so")
  check(main.get_item_count("solar-panel-equipment") == 3 and main.get_item_count("energy-shield-equipment") == 0,
    "equip: only placed pieces leave the inventory")
  check(r.grid and r.grid.equipment["energy-shield-equipment"] == 2 and r.grid.max_shield == 100, "equip: grid summary")
  local e = err_of(function() equipment.equip({ armor_equipment = { ["iron-plate"] = 1 } }) end)
  check(has(e, "not armor equipment"), "equip: non-equipment refused")
  r = equipment.equip({ unequip = { "armor_equipment" } })
  check(main.get_item_count("energy-shield-equipment") == 2 and main.get_item_count("solar-panel-equipment") == 4,
    "equip: unequip armor_equipment empties the grid into the inventory")
end

-- ------------------------------------------------------------------ chest limit
do
  local inv = inventory(48)
  local bar = 49
  inv.supports_bar = function() return true end
  inv.set_bar = function(n) bar = n or 49 end
  inv.get_bar = function() return bar end
  local chest = add { name = "steel-chest", type = "container", force = pf, position = { x = 7.5, y = 2.5 } }
  chest.get_inventory = function(k) if k == defines.inventory.chest then return inv end end
  local task = { target = { x = 7.5, y = 2.5 }, slots = 10 }
  configure.set_chest_limit.start(task)
  local r = configure.set_chest_limit.tick(task)
  check(r.status == "done" and bar == 11 and has(r.detail, "limited to 10 of 48"), "set_chest_limit: 10 slots = bar 11")
  task = { target = { x = 7.5, y = 2.5 } }
  configure.set_chest_limit.start(task)
  r = configure.set_chest_limit.tick(task)
  check(bar == 49 and has(r.detail, "no limit"), "set_chest_limit: no slots removes the limit")
  check(has(err_of(function() configure.set_chest_limit.start({ target = { x = 1, y = 1 }, slots = -2 }) end), "whole number"),
    "set_chest_limit: negative refused")
end

-- ------------------------------------------------------------------ logistic requests
local function section()
  local slots = {}
  local sec = { active = true }
  sec.set_slot = function(i, f) slots[i] = f end
  sec.clear_slot = function(i) slots[i] = nil end
  setmetatable(sec, {
    __index = function(_, k)
      if k == "filters" then
        local out = {}
        local n = 0
        for i in pairs(slots) do if i > n then n = i end end
        for i = 1, n do out[i] = slots[i] or {} end
        return out
      end
      if k == "filters_count" then local n = 0 for i in pairs(slots) do if i > n then n = i end end return n end
    end,
    __newindex = function(t, k, v) if k == "filters" then slots = {} else rawset(t, k, v) end end,
  })
  return sec
end
do
  local sec = section()
  local point = { sections_count = 1, get_section = function() return sec end }
  local rq = add { name = "requester-chest", type = "logistic-container", force = pf, position = { x = 0.5, y = 6.5 } }
  rq.get_requester_point = function() return point end
  local task = { target = { x = 0.5, y = 6.5 }, requests = { { item = "iron-plate", min = 200 }, { item = "coal", min = 50 } },
    request_from_buffers = true }
  configure.set_logistic_request.start(task)
  local r = configure.set_logistic_request.tick(task)
  check(r.status == "done" and has(r.detail, "iron-plate 200") and has(r.detail, "coal 50"), "set_logistic_request: chest requests set")
  check(rq.request_from_buffers == true, "set_logistic_request: request from buffers")
  task = { target = { x = 0.5, y = 6.5 }, requests = { { item = "iron-plate", min = 400 } } }
  configure.set_logistic_request.start(task)
  r = configure.set_logistic_request.tick(task)
  check(has(r.detail, "iron-plate 400") and has(r.detail, "coal 50"), "set_logistic_request: same item updates its slot, others stay")
  task = { target = { x = 0.5, y = 6.5 }, requests = {}, clear = true }
  configure.set_logistic_request.start(task)
  r = configure.set_logistic_request.tick(task)
  check(has(r.detail, "no requests"), "set_logistic_request: clear removes all")

  -- own character: needs the force's personal requests
  local csec = section()
  c.get_requester_point = function() return { sections_count = 1, get_section = function() return csec end } end
  pf.character_logistic_requests = false
  check(has(err_of(function() configure.set_logistic_request.start({ requests = { { item = "coal", min = 5 } } }) end),
    "logistic robotics"), "set_logistic_request: personal requests need the research")
  pf.character_logistic_requests = true
  task = { requests = { { item = "repair-pack", min = 20, max = 50 } } }
  prototypes.item["repair-pack"].name = "repair-pack"
  configure.set_logistic_request.start(task)
  r = configure.set_logistic_request.tick(task)
  check(r.status == "done" and has(r.detail, "my own requests: repair-pack 20–50"), "set_logistic_request: own requests with max")
  check(has(err_of(function() configure.set_logistic_request.start({ requests = { { item = "coal", min = 5, max = 2 } } }) end),
    "max must be"), "set_logistic_request: max < min refused")
end

-- ------------------------------------------------------------------ inserter filter
do
  local filters = {}
  local ins = add { name = "fast-inserter", type = "inserter", force = pf, position = { x = 3.5, y = 3.5 },
    filter_slot_count = 5, use_filters = false, inserter_filter_mode = "whitelist" }
  ins.set_filter = function(i, f) filters[i] = f end
  local task = { target = { x = 3.5, y = 3.5 }, items = { "coal", "iron-plate" }, mode = "blacklist" }
  configure.set_inserter_filter.start(task)
  local r = configure.set_inserter_filter.tick(task)
  check(r.status == "done" and ins.use_filters == true and filters[1].name == "coal" and filters[2].name == "iron-plate"
    and filters[3] == nil, "set_inserter_filter: filters set in order")
  check(ins.inserter_filter_mode == "blacklist" and has(r.detail, "blacklist coal, iron-plate"), "set_inserter_filter: mode")
  task = { target = { x = 3.5, y = 3.5 }, items = {} }
  configure.set_inserter_filter.start(task)
  r = configure.set_inserter_filter.tick(task)
  check(ins.use_filters == false and filters[1] == nil and has(r.detail, "cleared"), "set_inserter_filter: empty list clears")
  local plain = add { name = "burner-inserter", type = "inserter", force = pf, position = { x = 9.5, y = 3.5 }, filter_slot_count = 0 }
  task = { target = { x = 9.5, y = 3.5 }, items = { "coal" } }
  configure.set_inserter_filter.start(task)
  r = configure.set_inserter_filter.tick(task)
  check(r.status == "failed" and has(r.detail, "no filter slots"), "set_inserter_filter: inserter without filter slots")
end

if failures > 0 then
  print(failures .. " check(s) failed")
  os.exit(1)
end
print("paket W: all ok")
os.exit(0)
