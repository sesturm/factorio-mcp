-- Offline tests for #45: fight from a vehicle never hits the force's own
-- entities — not with the blast of an explosive shell at the target, not with
-- a shell that meets an own building on its way (cannon shells collide with
-- everything in their path) — and it reports or approaches targets that are
-- on the map but out of sight instead of calling the area cleared.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end
local function has(s, sub) return type(s) == "string" and string.find(s, sub, 1, true) ~= nil end

_G.storage = {}
_G.defines = {
  inventory = { car_ammo = 1 },
  shooting = { not_shooting = 0, shooting_enemies = 1 },
  riding = { acceleration = { nothing = 0, accelerating = 1, braking = 2, reversing = 3 },
    direction = { left = 0, straight = 1, right = 2 } },
}
local pf, ef = { name = "player" }, { name = "enemy" }
_G.game = { tick = 0, forces = { player = pf, enemy = ef }, connected_players = {} }

local function inventory(size, accepts)
  local slots = {}
  local inv = {}
  for i = 1, size do slots[i] = { valid_for_read = false } end
  setmetatable(inv, { __index = function(_, k) if type(k) == "number" then return slots[k] end end,
    __len = function() return size end })
  inv.insert = function(st)
    for i = 1, size do
      local s = slots[i]
      if (not accepts or accepts(i, st.name)) and not s.valid_for_read then
        s.valid_for_read, s.name, s.count = true, st.name, st.count
        return st.count
      end
    end
    return 0
  end
  inv.clear = function() for i = 1, size do slots[i] = { valid_for_read = false } end end
  return inv
end

-- prototypes: the real 2.1 trigger shapes (get_ammo_type / final_attack_result)
local function projectile_ammo(projectile)
  return function()
    return { target_type = "position", clamp_position = true, range_modifier = 1,
      action = { { type = "direct", force = "all",
        action_delivery = { { type = "projectile", projectile = projectile, starting_speed = 1 } } } } }
  end
end
local function gun(name, range) return { name = name, attack_parameters = { range = range } } end
_G.prototypes = {
  item = {
    ["cannon-shell"] = { name = "cannon-shell", type = "ammo", get_ammo_type = projectile_ammo("cannon-projectile") },
    ["explosive-cannon-shell"] = { name = "explosive-cannon-shell", type = "ammo",
      get_ammo_type = projectile_ammo("explosive-cannon-projectile") },
    ["piercing-rounds-magazine"] = { name = "piercing-rounds-magazine", type = "ammo",
      get_ammo_type = function()
        return { target_type = "entity", action = { { type = "direct", action_delivery = { { type = "instant",
          target_effects = { { type = "damage", damage = { amount = 8, type = "physical" } } } } } } } }
      end },
  },
  entity = {
    ["cannon-projectile"] = { name = "cannon-projectile", type = "projectile",
      attack_result = { { type = "direct", action_delivery = { { type = "instant",
        target_effects = { { type = "damage", damage = { amount = 1000, type = "physical" } } } } } } } },
    ["explosive-cannon-projectile"] = { name = "explosive-cannon-projectile", type = "projectile",
      final_attack_result = { { type = "direct", action_delivery = { { type = "instant", target_effects = {
        { type = "create-entity", entity_name = "big-explosion" },
        { type = "nested-result", action = { { type = "area", radius = 4, force = "all",
          action_delivery = { { type = "instant", target_effects = { { type = "damage",
            damage = { amount = 300, type = "explosion" } } } } } } } },
      } } } } } },
  },
}

-- world -------------------------------------------------------------------------
local world = {}
local function add(t) t.valid = true; world[#world + 1] = t; return t end
local function matches(e, o)
  if not e.valid then return false end
  if o.position then
    local p = o.position
    local r = o.radius or 1
    if (e.position.x - p.x) ^ 2 + (e.position.y - p.y) ^ 2 > r * r then return false end
  end
  if o.area then
    local a = o.area
    local lt, rb = a.left_top or a[1], a.right_bottom or a[2]
    local x1, y1, x2, y2 = lt.x or lt[1], lt.y or lt[2], rb.x or rb[1], rb.y or rb[2]
    if e.position.x < x1 or e.position.x > x2 or e.position.y < y1 or e.position.y > y2 then return false end
  end
  if o.force and e.force ~= o.force then return false end
  if o.type then
    local ts = type(o.type) == "table" and o.type or { o.type }
    local hit = false
    for _, t in ipairs(ts) do if t == e.type then hit = true end end
    if not hit then return false end
  end
  return true
end
local surface = {
  name = "nauvis", index = 1,
  find_entities_filtered = function(o)
    local out = {}
    for _, e in ipairs(world) do if matches(e, o) then out[#out + 1] = e end end
    return out
  end,
}

local c = { valid = true, name = "character", type = "character", force = pf, surface = surface,
  position = { x = 0, y = 0 } }

-- vision: everything is known; visible only within 32 tiles of the character
-- (= the vehicle) unless a test says otherwise
local VIEW = 32
local hidden = {}
local function visible(e)
  if hidden[e] then return false end
  local p = c.vehicle and c.vehicle.position or c.position
  return (e.position.x - p.x) ^ 2 + (e.position.y - p.y) ^ 2 <= VIEW * VIEW
end
package.preload["scripts.companion"] = function()
  return { require_companion = function() return c end, get = function() return c end,
    context = function() return "tester" end, name_of = function() return "Tim" end }
end
package.preload["scripts.vision"] = function()
  local function filt(pred)
    return function(list) local o = {} for _, e in ipairs(list) do if e.valid and pred(e) then o[#o + 1] = e end end return o end
  end
  return {
    filter_known = filt(function() return true end),
    filter_visible = filt(visible),
    is_visible = function(_, _, pos)
      local p = c.vehicle and c.vehicle.position or c.position
      return (pos.x - p.x) ^ 2 + (pos.y - p.y) ^ 2 <= VIEW * VIEW
    end,
    view_radius = function() return VIEW end,
    check_walk_goal = function() end,
  }
end
package.preload["scripts.provenance"] = function() return { record = function() end } end
package.preload["scripts.actions.walk"] = function()
  return { begin = function() end, step = function() return nil end }
end

local vf = require("scripts.actions.vehicle_fight")
local fight = require("scripts.actions.fight")

local function make_tank(x, y, shell)
  local ammo = inventory(3, function(i, name)
    return (i == 1 and name:find("cannon%-shell")) or (i == 2 and name == "piercing-rounds-magazine")
  end)
  local t = add { name = "tank", type = "car", force = pf, position = { x = x, y = y }, orientation = 0, speed = 0,
    health = 2000, max_health = 2000, unit_number = 1,
    prototype = { indexed_guns = { gun("tank-cannon", 30), gun("tank-machine-gun", 20) } },
    selected_gun_index = 2 }
  t.get_inventory = function(k) if k == defines.inventory.car_ammo then return ammo end end
  t.get_fuel_inventory = function() return inventory(1) end
  ammo.insert({ name = shell or "explosive-cannon-shell", count = 20 })
  t._ammo = ammo
  return t
end
local function enemy(name, type_, x, y, range)
  return add { name = name, type = type_, force = ef, position = { x = x, y = y }, unit_number = #world + 1000,
    prototype = { attack_parameters = range and { range = range } or nil } }
end
-- an own building of size w x h centred on (x, y)
local function own(name, x, y, w, h)
  w, h = w or 1, h or w or 1
  return add { name = name, type = name, force = pf, position = { x = x, y = y }, health = 400,
    is_entity_with_health = true, unit_number = #world + 5000,
    bounding_box = { left_top = { x = x - w / 2 + 0.1, y = y - h / 2 + 0.1 },
      right_bottom = { x = x + w / 2 - 0.1, y = y + h / 2 - 0.1 } },
    prototype = { collision_mask = { layers = { object = true, player = true, item = true } } } }
end
local function clear_world()
  for _, e in ipairs(world) do e.valid = false end
  world = {}
end
local function seg_clear(a, b, p, need)
  local vx, vy = b.x - a.x, b.y - a.y
  local t = math.max(0, math.min(1, ((p.x - a.x) * vx + (p.y - a.y) * vy) / (vx * vx + vy * vy)))
  local qx, qy = a.x + t * vx, a.y + t * vy
  return math.sqrt((p.x - qx) ^ 2 + (p.y - qy) ^ 2) >= need
end

-- -------------------------------------------------------------- ammo from prototypes
do
  local ex = vf.ammo_profile("explosive-cannon-shell")
  check(ex.projectile and ex.splash == 4, "ammo_profile: explosive shell = projectile with a 4-tile blast (prototype)")
  local plain = vf.ammo_profile("cannon-shell")
  check(plain.projectile and plain.splash == 0, "ammo_profile: plain cannon shell = projectile without blast")
  local mg = vf.ammo_profile("piercing-rounds-magazine")
  check(not mg.projectile and mg.splash == 0, "ammo_profile: bullets hit the target directly")
end

-- -------------------------------------------------------------- blast radius at the target
do -- own turret 3 tiles from the spawner: the cannon is never fired at it, the machine gun is
  clear_world()
  local tank = make_tank(0, 60)
  tank._ammo.insert({ name = "piercing-rounds-magazine", count = 50 })
  c.vehicle, c.position = tank, tank.position
  local sp = enemy("biter-spawner", "unit-spawner", 0, 0)
  local turret = own("gun-turret", 3, 1, 2, 2)
  local task = { radius = 20, target = { x = 0, y = 0 } }
  fight.start(task)
  local r = fight.tick(task)
  check(r == nil, "blast: still fighting")
  local goal = task._vfight.goal
  check(goal and math.abs(math.sqrt(goal.x ^ 2 + goal.y ^ 2) - 18) < 0.01,
    "blast: an own turret in the blast radius -> machine-gun stand-off (20 - 2 tiles)")
  tank.position = { x = goal.x, y = goal.y }
  game.tick = 100
  fight.tick(task)
  check(c.shooting_state.state == defines.shooting.shooting_enemies and tank.selected_gun_index == 2,
    "blast: shoots the spawner with the machine gun, not the cannon")
  -- the cannon in range never fires at it, even when standing inside its range
  tank.position = { x = 0, y = 25 }
  game.tick = 200
  fight.tick(task)
  check(not (c.shooting_state.state == defines.shooting.shooting_enemies and tank.selected_gun_index == 1),
    "blast: the cannon never fires at a target next to an own building")
  sp.valid = false
  turret.valid = false
end

do -- vehicle_weapon = cannon: the target is left and the own building named
  clear_world()
  local tank = make_tank(0, 60)
  c.vehicle, c.position = tank, tank.position
  enemy("biter-spawner", "unit-spawner", 0, 0)
  own("gun-turret", 3, 1, 2, 2)
  local task = { radius = 20, target = { x = 0, y = 0 }, vehicle_weapon = "cannon" }
  fight.start(task)
  local r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "biter-spawner") and has(r.detail, "gun-turret")
    and has(r.detail, "blast"), "blast: cannon only -> spawner left, the own turret named ('" .. tostring(r and r.detail) .. "')")
  check(c.shooting_state.state == defines.shooting.not_shooting, "blast: nothing fired")
end

do -- an own wall 6 tiles away is outside the 4-tile blast (+ margin): the cannon fires
  clear_world()
  local tank = make_tank(0, 60)
  c.vehicle, c.position = tank, tank.position
  enemy("biter-spawner", "unit-spawner", 0, 0)
  own("stone-wall", -7, 0)
  local task = { radius = 20, target = { x = 0, y = 0 } }
  fight.start(task)
  fight.tick(task)
  local goal = task._vfight.goal
  check(goal and math.abs(math.sqrt(goal.x ^ 2 + goal.y ^ 2) - 28) < 0.01, "blast: wall clear of the blast -> cannon stand-off")
end

-- -------------------------------------------------------------- the shell's flight path
do -- a wall on the straight line: the stand-off swings so the path stays clear
  clear_world()
  local tank = make_tank(100, 60, "cannon-shell")
  c.vehicle, c.position = tank, tank.position
  enemy("biter-spawner", "unit-spawner", 100, 0)
  local wall = own("stone-wall", 100.5, 15.5)
  local task = { radius = 20, target = { x = 100, y = 0 } }
  fight.start(task)
  fight.tick(task)
  local goal = task._vfight.goal
  check(goal and seg_clear(goal, { x = 100, y = 0 }, wall.position, 1.2),
    "path: stand-off chosen so the shell's path misses the own wall")
  check(goal and math.abs(math.sqrt((goal.x - 100) ^ 2 + goal.y ^ 2) - 28) < 0.01, "path: still a cannon stand-off")
  -- standing right behind the wall: no cannon shot through it
  tank.position = { x = 100, y = 27 }
  game.tick = 300
  task._vfight.next_scan = 10 ^ 9
  fight.tick(task)
  check(not (c.shooting_state.state == defines.shooting.shooting_enemies and tank.selected_gun_index == 1),
    "path: never fires the cannon through an own wall")
  local hz = vf.fire_hazard(c, tank, { index = 1, name = "tank-cannon", range = 30, ammo = 20, ammo_name = "cannon-shell" },
    { x = 100, y = 0 })
  check(hz and has(hz, "stone-wall"), "path: fire_hazard names the wall in the way ('" .. tostring(hz) .. "')")
end

do -- explosive shells keep their blast radius away from own buildings along the whole path
  clear_world()
  local tank = make_tank(200, 60)
  c.vehicle, c.position = tank, tank.position
  local g = { index = 1, name = "tank-cannon", range = 30, ammo = 20, ammo_name = "explosive-cannon-shell" }
  own("gun-turret", 203, 14, 2, 2) -- 3 tiles beside the line of fire
  tank.position = { x = 200, y = 28 }
  local hz = vf.fire_hazard(c, tank, g, { x = 200, y = 0 })
  check(hz and has(hz, "gun-turret"), "path: an explosive shell stopped on the way could blast a turret beside the line")
  g.ammo_name = "cannon-shell"
  check(vf.fire_hazard(c, tank, g, { x = 200, y = 0 }) == nil, "path: a plain shell passes 2 tiles beside it")
  local mg = { index = 2, name = "tank-machine-gun", range = 20, ammo = 50, ammo_name = "piercing-rounds-magazine" }
  own("stone-wall", 200.5, 10.5)
  tank.position = { x = 200, y = 18 }
  check(vf.fire_hazard(c, tank, mg, { x = 200, y = 0 }) == nil, "path: bullets hit the target directly (no path check)")
end

-- -------------------------------------------------------------- targets out of sight
do -- a known spawner beyond view: approach the stand-off point instead of "area cleared"
  clear_world()
  local tank = make_tank(300, 100)
  c.vehicle, c.position = tank, tank.position
  local sp = enemy("biter-spawner", "unit-spawner", 300, 0)
  local task = { radius = 20, target = { x = 300, y = 0 } }
  fight.start(task)
  local r = fight.tick(task)
  check(r == nil, "sight: a known spawner out of sight is not 'cleared'")
  local goal = task._vfight.goal
  check(goal and math.abs(math.sqrt((goal.x - 300) ^ 2 + goal.y ^ 2) - 28) < 0.01, "sight: drives to its stand-off point")
  check(c.shooting_state.state == defines.shooting.not_shooting, "sight: doesn't shoot what it can't see")
  tank.position = { x = goal.x, y = goal.y }
  game.tick = 1000
  fight.tick(task)
  check(c.shooting_state.state == defines.shooting.shooting_enemies and c.shooting_state.position.y == 0,
    "sight: in view from the stand-off point -> shoots")
  -- still hidden at the stand-off point (smaller view radius): left and reported
  hidden[sp] = true
  game.tick = 2000
  task._vfight.next_scan = 0
  task._vfight.target = nil
  r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "out of sight") and has(r.detail, "biter-spawner"),
    "sight: never seen from the stand-off point -> reported as out of sight ('" .. tostring(r and r.detail) .. "')")
  hidden[sp] = nil
end

do -- nothing known and the area lies beyond view: the reply says so
  clear_world()
  local tank = make_tank(500, 100)
  c.vehicle, c.position = tank, tank.position
  local task = { radius = 20, target = { x = 500, y = 0 } }
  fight.start(task)
  local r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "out of sight") and has(r.detail, "closer"),
    "sight: an area beyond view is not reported as plainly cleared ('" .. tostring(r and r.detail) .. "')")
end

do -- idle units left out of range: drive into machine-gun range instead of waiting forever
  clear_world()
  local tank = make_tank(600, 60)
  tank._ammo.insert({ name = "piercing-rounds-magazine", count = 50 })
  c.vehicle, c.position = tank, tank.position
  enemy("big-biter", "unit", 600, 30)
  local task = { radius = 20, target = { x = 600, y = 30 } }
  fight.start(task)
  local r = fight.tick(task)
  local goal = task._vfight.goal
  check(r == nil and goal and math.abs(math.sqrt((goal.x - 600) ^ 2 + (goal.y - 30) ^ 2) - 18) < 0.01,
    "units: an idle unit out of range -> drives to machine-gun stand-off")
end

if failures > 0 then
  print(failures .. " check(s) failed")
  os.exit(1)
end
print("vehicle fight safety: all ok")
os.exit(0)
