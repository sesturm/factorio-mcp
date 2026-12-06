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
    -- a modded shell: its name matches no fallback rule, its blast comes from the prototype only
    -- ammo the mod cannot fully read: an ammo type that throws, a projectile without a prototype
    ["mystery-ammo"] = { name = "mystery-ammo", type = "ammo", get_ammo_type = function() error("no ammo type") end },
    ["junk-load"] = { name = "junk-load", type = "ammo", get_ammo_type = function() return { action = "broken" } end },
    ["rusty-cannon-shell"] = { name = "rusty-cannon-shell", type = "ammo", get_ammo_type = projectile_ammo("missing-projectile") },
    ["odd-slug"] = { name = "odd-slug", type = "ammo", get_ammo_type = projectile_ammo("missing-projectile") },
    ["heavy-slug"] = { name = "heavy-slug", type = "ammo", get_ammo_type = projectile_ammo("heavy-slug-projectile") },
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
    ["heavy-slug-projectile"] = { name = "heavy-slug-projectile", type = "projectile",
      final_attack_result = { { type = "direct", action_delivery = { { type = "instant", target_effects = {
        { type = "nested-result", action = { { type = "area", radius = 7, force = "all",
          action_delivery = { { type = "instant", target_effects = { { type = "damage",
            damage = { amount = 100, type = "explosion" } } } } } } } } } } } } } },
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
local hidden, shown = {}, {} -- by position: one predicate for entities and points
local unknown = nil          -- function(pos) -> true where the ground is unexplored
local function pkey(p) return string.format("%.1f,%.1f", p.x, p.y) end
local function hide(e) hidden[pkey(e.position)] = true end
local function unhide(e) hidden[pkey(e.position)] = nil end
local function visible_at(pos)
  if hidden[pkey(pos)] then return false end
  if shown[pkey(pos)] then return true end
  local p = c.vehicle and c.vehicle.position or c.position
  return (pos.x - p.x) ^ 2 + (pos.y - p.y) ^ 2 <= VIEW * VIEW
end
local function visible(e) return visible_at(e.position) end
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
    is_visible = function(_, _, pos) return visible_at(pos) end,
    is_known = function(_, _, pos) return not (unknown and unknown(pos)) end,
    view_radius = function() return VIEW end,
    explore_radius = function() return 64 end,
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
    -- a real tank has a collision mask and box; the drive guard refuses one it can't read (#74)
    prototype = { indexed_guns = { gun("tank-cannon", 30), gun("tank-machine-gun", 20) },
      collision_mask = { layers = { object = true, player = true, train = true } },
      collision_box = { left_top = { x = -0.9, y = -1.3 }, right_bottom = { x = 0.9, y = 1.3 } } },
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
  local slug = vf.ammo_profile("heavy-slug")
  check(slug.projectile and slug.splash == 7, "ammo_profile: blast radius read from the prototype, not the name")
  -- no prototype at all: the name decides (explosive shells blast 4 tiles)
  local by_name = vf.ammo_profile("explosive-cannon-shell-unlisted")
  check(by_name.projectile and by_name.splash == 4, "ammo_profile: name fallback without a prototype")
  -- unreadable projectile effects: never read as "no blast"
  local odd = vf.ammo_profile("odd-slug")
  check(odd.projectile and odd.splash >= 4, "ammo_profile: unreadable projectile -> conservative blast radius")
  -- a name rule that knows no blast does not lift the conservative radius of an unreadable projectile
  local rusty = vf.ammo_profile("rusty-cannon-shell")
  check(rusty.projectile and rusty.splash == 4, "ammo_profile: plain-shell name, unreadable projectile -> still a 4-tile blast")
  local mystery = vf.ammo_profile("mystery-ammo")
  check(mystery.unclassified, "ammo_profile: no ammo type and no name rule -> unclassified")
  local car = { position = { x = 5000, y = 0 } }
  local hz = vf.fire_hazard(c, car, { index = 1, name = "tank-cannon", range = 30, ammo = 5, ammo_name = "mystery-ammo" },
    { x = 5000, y = -20 })
  check(hz and has(hz, "mystery-ammo"), "fire_hazard: unclassified ammo holds fire ('" .. tostring(hz) .. "')")
  hz = vf.fire_hazard(c, car, { index = 1, name = "tank-cannon", range = 30, ammo = 5, ammo_name = "odd-slug" },
    { x = 5000, y = -20 })
  check(hz == nil, "fire_hazard: conservatively classified ammo still fires with nothing of ours near")
  -- an ammo type whose action can't be read, and a name no rule knows: unclassified, hold fire
  local junk = vf.ammo_profile("junk-load")
  check(junk.unclassified, "ammo_profile: unreadable ammo action and unknown name -> unclassified")
  hz = vf.fire_hazard(c, car, { index = 1, name = "tank-cannon", range = 30, ammo = 5, ammo_name = "junk-load" },
    { x = 5000, y = -20 })
  check(hz and has(hz, "junk-load"), "fire_hazard: unreadable ammo action holds fire ('" .. tostring(hz) .. "')")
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
  -- the target leaves view while selected: the next tick stops shooting (no rescan needed)
  hide(sp)
  game.tick = 1001
  check(task._vfight.target == sp, "sight: the spawner is still the target")
  fight.tick(task)
  check(c.shooting_state.state == defines.shooting.not_shooting, "sight: stops shooting once the target is out of view")
  game.tick = 2000
  task._vfight.next_scan = 0
  task._vfight.target = nil
  r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "out of sight") and has(r.detail, "biter-spawner"),
    "sight: never seen from the stand-off point -> reported as out of sight ('" .. tostring(r and r.detail) .. "')")
  unhide(sp)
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

-- -------------------------------------------------------------- review follow-ups (#45)
local function cannon_tank(x, y, shell)
  local tank = make_tank(x, y, shell)
  c.vehicle, c.position = tank, tank.position
  return tank
end
local function aimed_at(p)
  return c.shooting_state.state == defines.shooting.shooting_enemies
    and math.abs(c.shooting_state.position.x - p.x) < 0.01 and math.abs(c.shooting_state.position.y - p.y) < 0.01
end

do -- a clear verdict is never reused once an own entity stands in the blast
  clear_world()
  local tank = cannon_tank(700, 28)
  local sp = enemy("biter-spawner", "unit-spawner", 700, 0)
  local task = { radius = 20, target = { x = 700, y = 0 }, vehicle_weapon = "cannon" }
  game.tick = 3000
  fight.start(task)
  fight.tick(task)
  check(aimed_at(sp.position) and tank.selected_gun_index == 1, "cache: clear line -> the cannon fires")
  own("gun-turret", 702, 1, 2, 2) -- placed next to the spawner right after
  game.tick = 3001
  fight.tick(task)
  check(c.shooting_state.state == defines.shooting.not_shooting, "cache: a turret placed by the target stops the next shot")
end

do -- kiting: the nearest unit beside an own turret, another unit with a clear shot -> shoot that one
  clear_world()
  cannon_tank(800, 0)
  enemy("small-biter", "unit", 808, 0)
  own("gun-turret", 809, 2, 2, 2)
  local b = enemy("small-biter", "unit", 800, -12)
  local task = { radius = 20, target = { x = 800, y = 0 }, vehicle_weapon = "cannon" }
  game.tick = 4000
  fight.start(task)
  fight.tick(task)
  check(aimed_at(b.position), "units: kiting fires at the next unit when the nearest is beside an own turret")
end

do -- in range: an unsafe nearest unit does not block the safe one
  clear_world()
  cannon_tank(900, 0)
  enemy("small-biter", "unit", 916, 0)
  own("gun-turret", 917, 2, 2, 2)
  local b = enemy("small-biter", "unit", 900, -20)
  local task = { radius = 30, target = { x = 900, y = 0 }, vehicle_weapon = "cannon" }
  game.tick = 5000
  fight.start(task)
  fight.tick(task)
  check(task._vfight.target == b and aimed_at(b.position), "units: picks the unit it can safely shoot")
end

do -- a unit whose approach failed is not picked again
  clear_world()
  local tank = make_tank(1000, 60)
  tank._ammo.insert({ name = "piercing-rounds-magazine", count = 50 })
  c.vehicle, c.position = tank, tank.position
  local u = enemy("big-biter", "unit", 1000, 30)
  local task = { radius = 20, target = { x = 1000, y = 30 } }
  game.tick = 6000
  fight.start(task)
  fight.tick(task)
  check(task._vfight.target == u, "units: approaching the idle unit")
  task._vfight.skipped[u.unit_number] = { name = u.name, x = 1000, y = 30, why = "unreachable", note = "blocked" }
  task._vfight.target, task._vfight.goal, task._vfight.next_scan = nil, nil, 0
  game.tick = 6100
  local r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "no way") and has(r.detail, "big-biter"),
    "units: an unreachable unit is reported, not approached again ('" .. tostring(r and r.detail) .. "')")
end

do -- kills, then nothing left but the anchor beyond view: not "area cleared"
  clear_world()
  cannon_tank(1100, 100)
  local task = { radius = 20, target = { x = 1100, y = 0 } }
  game.tick = 7000
  fight.start(task)
  task._vfight.kills = 2
  local r = fight.tick(task)
  check(r and r.status == "done" and not has(r.detail, "area cleared") and has(r.detail, "2 kills")
    and has(r.detail, "out of sight"), "sight: kills + anchor beyond view -> not 'area cleared' ('" .. tostring(r and r.detail) .. "')")
end

do -- a visible building keeps the weapon's full stand-off even with a small view radius
  clear_world()
  cannon_tank(1200, 60)
  local sp = enemy("biter-spawner", "unit-spawner", 1200, 0)
  shown[pkey(sp.position)] = true
  VIEW = 8
  local task = { radius = 20, target = { x = 1200, y = 0 } }
  game.tick = 8000
  fight.start(task)
  fight.tick(task)
  local goal = task._vfight.goal
  check(goal and math.abs(math.sqrt((goal.x - 1200) ^ 2 + goal.y ^ 2) - 28) < 0.01,
    "standoff: visible target -> full cannon stand-off despite view radius 8")
  VIEW = 32
  shown = {}
end

do -- a hidden building whose stand-off points lie on unexplored ground far away: not driven to
  clear_world()
  cannon_tank(1300, 200)
  enemy("biter-spawner", "unit-spawner", 1300, 0)
  unknown = function(p) return (p.x - 1300) ^ 2 + p.y ^ 2 > 9 end -- only the spawner's spot is known
  local task = { radius = 20, target = { x = 1300, y = 0 } }
  game.tick = 9000
  fight.start(task)
  local r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "unexplored") and has(r.detail, "biter-spawner"),
    "sight: stand-off on unexplored ground out of reach -> reported ('" .. tostring(r and r.detail) .. "')")
  unknown = nil
end

do -- a unit seen from afar (radar, another character): its stand-off points lie on
  -- unexplored ground beyond one exploration step -> reported, not driven to
  clear_world()
  local tank = make_tank(1600, 0)
  tank._ammo.insert({ name = "piercing-rounds-magazine", count = 50 })
  c.vehicle, c.position = tank, tank.position
  local u = enemy("big-biter", "unit", 1600, -300)
  shown[pkey(u.position)] = true
  unknown = function(p) return math.abs(p.y + 300) > 1 end -- only the unit's spot is known
  local task = { radius = 20, target = { x = 1600, y = -300 } }
  game.tick = 9500
  fight.start(task)
  local r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "unexplored") and has(r.detail, "big-biter"),
    "units: stand-off on unexplored ground out of reach -> reported ('" .. tostring(r and r.detail) .. "')")
  -- unexplored but within one exploration step: still approached
  u.position = { x = 1600, y = -30 }
  shown = {}
  unknown = function() return true end
  task = { radius = 20, target = { x = 1600, y = -30 } }
  fight.start(task)
  r = fight.tick(task)
  check(r == nil and task._vfight.goal and math.abs(task._vfight.goal.y + 12) < 0.01,
    "units: an unexplored stand-off within one exploration step is fine")
  unknown = nil
end

do -- a unit in range, the shot unsafe, no worm-safe firing point elsewhere: left and named, no endless wait
  clear_world()
  cannon_tank(1700, 0)
  local u = enemy("small-biter", "unit", 1716, 0)
  own("gun-turret", 1717, 2, 2, 2)
  enemy("behemoth-worm-turret", "turret", 1716, -1, 45) -- covers every stand-off point
  local task = { radius = 20, target = { x = 1716, y = 0 }, vehicle_weapon = "cannon" }
  game.tick = 9700
  fight.start(task)
  local r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "small-biter") and has(r.detail, "gun-turret"),
    "units: unsafe in-range unit without a safe firing point ends the fight with a report ('" .. tostring(r and r.detail) .. "')")
  check(c.shooting_state.state == defines.shooting.not_shooting, "units: nothing fired at it")
  u.valid = false
end

do -- a visible spawner (seen from afar) whose stand-off points lie on unexplored ground far away: not driven to
  clear_world()
  cannon_tank(1800, 200)
  local sp = enemy("biter-spawner", "unit-spawner", 1800, 0)
  shown[pkey(sp.position)] = true
  unknown = function(p) return (p.x - 1800) ^ 2 + p.y ^ 2 > 9 end -- only the spawner's spot is known
  local task = { radius = 20, target = { x = 1800, y = 0 } }
  game.tick = 9800
  fight.start(task)
  local r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "unexplored") and has(r.detail, "biter-spawner"),
    "standoff: visible building, stand-off on unexplored ground out of reach -> reported ('" .. tostring(r and r.detail) .. "')")
  unknown = nil
  shown = {}
end

do -- a "hold fire" verdict cached between scans does not become a permanent skip once the obstacle is gone
  clear_world()
  cannon_tank(1900, 0)
  local u = enemy("small-biter", "unit", 1916, 0)
  enemy("behemoth-worm-turret", "turret", 1916, -1, 45) -- no worm-safe firing point elsewhere
  local task = { radius = 20, target = { x = 1916, y = 0 }, vehicle_weapon = "cannon" }
  game.tick = 12000
  fight.start(task)
  fight.tick(task)
  check(aimed_at(u.position), "hold cache: the unit is shot while the way is clear")
  local turret = own("gun-turret", 1917, 2, 2, 2)
  game.tick = 12029 -- between scans: the hold verdict is cached until 12059
  fight.tick(task)
  check(c.shooting_state.state == defines.shooting.not_shooting, "hold cache: a turret beside it -> holds fire")
  turret.valid = false
  game.tick = 12030 -- next scan, the cached hold still unexpired
  local r = fight.tick(task)
  check(r == nil and not task._vfight.skipped[u.unit_number] and aimed_at(u.position),
    "hold cache: turret gone -> not skipped, fires again ('" .. tostring(r and r.detail) .. "')")
  u.valid = false
end

do -- give-up after the stand-off shrink steps: a fresh check that finds a safe gun keeps the target and fires
  clear_world()
  local tank = cannon_tank(2000, 60)
  local sp = enemy("biter-spawner", "unit-spawner", 2000, 0)
  local task = { radius = 20, target = { x = 2000, y = 0 }, vehicle_weapon = "cannon" }
  game.tick = 13000
  fight.start(task)
  fight.tick(task)
  local f = task._vfight
  local goal = f.goal
  tank.position = { x = goal.x, y = goal.y }
  f.next_scan = 10 ^ 9
  f.shrink = { [sp.unit_number] = 6 }
  -- a stale "hold fire" verdict for exactly this shot (the own entity has gone since)
  f.hz = { ["tank-cannon"] = { key = string.format("%s|%s|%.1f,%.1f|%.0f,%.0f", "tank-cannon", "explosive-cannon-shell",
    0 + 2000, 0, goal.x, goal.y), until_tick = 10 ^ 9, hz = "gun-turret at (2001, 1) in the blast radius" } }
  game.tick = 13001
  fight.tick(task)
  check(not f.skipped[sp.unit_number] and f.target == sp and aimed_at(sp.position),
    "give-up: the fresh check finds a safe shot -> keeps the target and fires")
end

do -- defend_area: a stale cached hold does not decide the scan
  clear_world()
  local tank = cannon_tank(2100, 0)
  local w = enemy("small-worm-turret", "turret", 2100, -20)
  local task = { radius = 30, vehicle_weapon = "cannon" }
  local def = { anchor = { x = 2100, y = 0 }, kills = 0,
    hz = { ["tank-cannon"] = { key = string.format("%s|%s|%.1f,%.1f|%.0f,%.0f", "tank-cannon", "explosive-cannon-shell",
      2100, -20, 2100, 0), until_tick = 10 ^ 9, hz = "gun-turret at (2101, -19) in the blast radius" } } }
  game.tick = 13100
  local r = vf.guard_tick(task, c, tank, def)
  check(r == nil and def.vtarget == w and aimed_at(w.position), "defend: scans on fresh verdicts, not a stale hold")
end

do -- a unit in the outer band (range - 1 .. range), the shot unsafe, no worm-safe point: left and named, no endless wait
  clear_world()
  cannon_tank(2200, 0)
  local u = enemy("small-biter", "unit", 2229.5, 0)
  own("gun-turret", 2230.5, 2, 2, 2)
  enemy("behemoth-worm-turret", "turret", 2229.5, -1, 45)
  local task = { radius = 20, target = { x = 2229.5, y = 0 }, vehicle_weapon = "cannon" }
  game.tick = 14000
  fight.start(task)
  local r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "small-biter") and has(r.detail, "gun-turret"),
    "units: outer range band, unsafe shot -> left and named ('" .. tostring(r and r.detail) .. "')")
  u.valid = false
end

do -- a unit out of range with worms all around: waited for a bounded time, then left and named
  clear_world()
  cannon_tank(2309, 0) -- 31 tiles: in view, out of cannon range
  local u = enemy("small-biter", "unit", 2340, 0)
  enemy("behemoth-worm-turret", "turret", 2340, -1, 45)
  local task = { radius = 20, target = { x = 2340, y = 0 }, vehicle_weapon = "cannon" }
  game.tick = 15000
  fight.start(task)
  local r = fight.tick(task)
  check(r == nil and task._vfight.target == u and not task._vfight.goal, "units: out of range, worms all around -> waits")
  game.tick = 15000 + 300
  r = fight.tick(task)
  check(r == nil, "units: still waiting after 5 s")
  game.tick = 15000 + 630
  r = fight.tick(task)
  check(r and r.status == "done" and has(r.detail, "small-biter") and has(r.detail, "waited"),
    "units: the wait ends with a report ('" .. tostring(r and r.detail) .. "')")
  u.valid = false
end

do -- defend_area, parked, cannon only: skip the enemy beside an own turret, shoot the clear one
  clear_world()
  local tank = cannon_tank(1400, 0)
  enemy("small-worm-turret", "turret", 1410, 0)
  own("gun-turret", 1411, 2, 2, 2)
  local b = enemy("small-worm-turret", "turret", 1400, -20)
  local task = { radius = 30, vehicle_weapon = "cannon" }
  local def = { anchor = { x = 1400, y = 0 }, kills = 0 }
  game.tick = 10000
  local r = vf.guard_tick(task, c, tank, def)
  check(r == nil and def.vtarget == b and aimed_at(b.position), "defend: shoots the enemy it can safely hit")
  -- only the unsafe one left: holds fire and says why, no phantom kill
  b.valid = false
  def.vengaged = false
  game.tick = 10100
  local r2, why = vf.guard_tick(task, c, tank, def)
  check(r2 == "held" and has(why, "gun-turret") and has(why, "small-worm-turret"),
    "defend: holding fire is reported ('" .. tostring(why) .. "')")
  check(c.shooting_state.state == defines.shooting.not_shooting and def.kills == 0, "defend: nothing fired, no kill counted")
end

do -- defend_area job: holding fire is said once in chat, not every scan
  clear_world()
  cannon_tank(1500, 0)
  enemy("small-worm-turret", "turret", 1510, 0)
  own("gun-turret", 1511, 2, 2, 2)
  local defend = require("scripts.actions.defend")
  local said = {}
  package.loaded["scripts.chat"].say = function(m) said[#said + 1] = m.text end
  local task = { radius = 30, center = { x = 1500, y = 0 }, vehicle_weapon = "cannon" }
  defend.start(task)
  for i = 0, 3 do
    game.tick = 11000 + i * 40
    defend.tick(task)
  end
  check(#said == 1 and has(said[1], "holding fire") and has(said[1], "gun-turret"),
    "defend: held fire reported once ('" .. tostring(said[1]) .. "', " .. #said .. "x)")
end

if failures > 0 then
  print(failures .. " check(s) failed")
  os.exit(1)
end
print("vehicle fight safety: all ok")
os.exit(0)
