-- Offline tests for repair (issue #81): the shared repair mechanics
-- (scripts/repair.lua: numbers from the repair pack's prototype, one target
-- healed per tick, durability drained from the pack stack) and the one-shot
-- repair job (actions/repair.lua: the building at a point or every damaged
-- own entity within a radius, worst first, within reach, truthful report),
-- plus defend_area repairing through the same helper.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end
local function has(s, sub) return type(s) == "string" and string.find(s, sub, 1, true) ~= nil end
local function err_of(fn)
  local ok, e = pcall(fn)
  if ok then return nil end
  return tostring(e)
end

local pf, ef = { name = "player" }, { name = "enemy" }
_G.game = { tick = 0, forces = { player = pf, enemy = ef } }
_G.defines = { shooting = { not_shooting = 0, shooting_enemies = 1 }, inventory = { character_ammo = 1 } }

local PACK_DURABILITY = 300
_G.prototypes = { item = {
  ["repair-pack"] = { name = "repair-pack", type = "repair-tool", speed = 2,
    get_durability = function() return PACK_DURABILITY end },
} }

-- ---------------------------------------------------------------- stubs
-- An inventory of slots; repair packs carry durability like engine stacks
-- (the top item's remaining durability; draining past it uses up items).
local function inventory(contents)
  local inv = {}
  for _, it in ipairs(contents or {}) do
    local s = { valid_for_read = true, name = it.name, count = it.count, durability = it.durability }
    s.drain_durability = function(a)
      while a > 1e-9 and s.valid_for_read do
        if a < s.durability then s.durability = s.durability - a; return end
        a = a - s.durability
        s.count = s.count - 1
        if s.count == 0 then s.valid_for_read, s.name = false, nil else s.durability = PACK_DURABILITY end
      end
    end
    inv[#inv + 1] = s
  end
  inv.count_of = function(name)
    local n = 0
    for i = 1, #inv do if inv[i].valid_for_read and inv[i].name == name then n = n + inv[i].count end end
    return n
  end
  inv.get_contents = function() return {} end
  return inv
end

local function packs(n, durability)
  return inventory({ { name = "repair-pack", count = n, durability = durability or PACK_DURABILITY } })
end

local world = {}
local c -- the character (character() below); entities share its surface
local function entity(o)
  local flags = o.flags or {}
  local e = {
    name = o.name, type = o.type or o.name, force = o.force or pf, valid = true,
    position = { x = o.x, y = o.y }, health = o.health, max_health = o.max,
    unknown = o.unknown, surface = o.surface or (c and c.surface),
    prototype = {
      repair_speed_modifier = (not o.no_modifier) and (o.modifier or 1) or nil,
      has_flag = function(f) return flags[f] == true end,
    },
  }
  if o.no_proto then e.prototype = nil end
  world[#world + 1] = e
  return e
end

local function character(main, x, y)
  world = {}
  c = { valid = true, name = "character", type = "character", force = pf, position = { x = x or 0, y = y or 0 },
    reach_distance = 10, vehicle = nil }
  c.get_main_inventory = function() return main end
  c.get_item_count = function(n) return main.count_of(n) end
  c.surface = {
    index = 1, name = "nauvis",
    find_entities_filtered = function(f)
      local out = {}
      for _, e in ipairs(world) do
        local p = f.position
        local ok = e.valid and (e.position.x - p.x) ^ 2 + (e.position.y - p.y) ^ 2 <= f.radius * f.radius
        if ok and f.force and e.force ~= f.force then ok = false end
        if ok and f.type then
          local ts = type(f.type) == "table" and f.type or { f.type }
          local hit = false
          for _, t in ipairs(ts) do if t == e.type then hit = true end end
          ok = hit
        end
        if ok then out[#out + 1] = e end
      end
      return out
    end,
  }
  return c
end

local approached = {}
local unreachable = {}
local delayed = {} -- "x,y" -> approach ticks still pending (the walk takes time)
package.loaded["scripts.companion"] = {
  require_companion = function() return c end,
  get = function() return c end,
}
package.loaded["scripts.vision"] = {
  -- known ground only: entities flagged unknown stand in fog
  filter_known = function(list)
    local out = {}
    for _, e in ipairs(list) do if not e.unknown then out[#out + 1] = e end end
    return out
  end,
  filter_visible = function() return {} end,
}
package.loaded["scripts.actions.approach"] = {
  -- walks within reach: arrives at once unless the target is unreachable;
  -- refuses to report "ok" while out of reach
  ensure = function(_, ch, pos, reach)
    approached[#approached + 1] = { x = pos.x, y = pos.y }
    local key = pos.x .. "," .. pos.y
    if (delayed[key] or 0) > 0 then delayed[key] = delayed[key] - 1; return nil end
    for _, u in ipairs(unreachable) do
      if u.x == pos.x and u.y == pos.y then return { status = "failed", detail = "couldn't get in range: no path" } end
    end
    if (ch.position.x - pos.x) ^ 2 + (ch.position.y - pos.y) ^ 2 > reach * reach then
      ch.position = { x = pos.x + reach - 1, y = pos.y }
    end
    return "ok"
  end,
  -- the entity whose footprint (1x1 here) covers the point, else the nearest
  pick_on_rails = function(cands, pos, accept)
    local best, bd
    for _, e in ipairs(cands) do
      if e.valid and (not accept or accept(e)) then
        local d = (e.position.x - pos.x) ^ 2 + (e.position.y - pos.y) ^ 2
        if not best or d < bd then best, bd = e, d end
      end
    end
    return best, nil, best ~= nil
  end,
}

local rep = require("scripts.repair")
local job = require("scripts.actions.repair")

local function run(task, max_ticks, each)
  job.start(task)
  for i = 1, max_ticks or 5000 do
    game.tick = game.tick + 1
    if each then each(i) end
    local r = job.tick(task)
    if r then return r end
  end
  return nil
end

-- ------------------------------------------------------- shared helper
do
  local main = packs(5)
  character(main)
  local chest = entity({ name = "iron-chest", type = "container", x = 2, y = 0, health = 10, max = 200 })
  local wall = entity({ name = "stone-wall", type = "wall", x = 3, y = 0, health = 10, max = 350, modifier = 2 })
  local n = rep.numbers(chest)
  check(n.source == "prototype" and n.hp_per_durability == 2 and n.heal_per_tick == 2 and n.pack_durability == 300,
    "numbers: base pack (durability 300, speed 2) = 2 HP per durability, 2 HP per tick, 600 HP per pack")
  local nw = rep.numbers(wall)
  check(nw.heal_per_tick == 4 and nw.hp_per_durability == 4, "numbers: a wall's repair_speed_modifier 2 doubles it")

  local heal, used = rep.heal_tick(c, chest, pf, n)
  check(heal == 2 and used == 1 and chest.health == 12 and main[1].durability == 299,
    "heal_tick: one tick heals 2 HP and drains 1 durability from the pack stack")

  prototypes.item["repair-pack"].speed = nil
  local nf, nwhy, nunknown = rep.numbers(chest)
  check(nf == nil and nwhy == "the repair pack's repair speed can't be read" and nunknown == true,
    "numbers: pack speed unreadable -> refused as unknown data (no assumed rate)")
  local hf, rf, wf, uf = rep.heal_tick(c, chest, pf)
  check(hf == nil and rf == "cant" and has(wf, "repair speed can't be read") and uf == true and chest.health == 12,
    "heal_tick: pack speed unreadable -> heals nothing, unknown")
  prototypes.item["repair-pack"].speed = 2

  local enemy_wall = entity({ name = "stone-wall", type = "wall", force = ef, x = 4, y = 0, health = 10, max = 350 })
  local ghost = entity({ name = "entity-ghost", x = 5, y = 0, health = 0, max = 1 })
  local flagged = entity({ name = "thing", type = "simple-entity-with-owner", x = 6, y = 0, health = 1, max = 10,
    flags = { ["not-repairable"] = true } })
  local blind = entity({ name = "odd", type = "container", x = 7, y = 0, health = 1, max = 10, no_proto = true })
  check(not rep.can_repair(enemy_wall, pf), "can_repair: not ours -> no")
  check(not rep.can_repair(ghost, pf), "can_repair: a ghost -> no")
  check(not rep.can_repair(flagged, pf), "can_repair: not-repairable flag -> no")
  local ok, why = rep.can_repair(blind, pf)
  check(not ok and has(why, "can't be read"), "can_repair: unreadable prototype refuses with a reason")
  local h, r = rep.heal_tick(c, enemy_wall, pf)
  check(h == nil and r == "cant" and enemy_wall.health == 10, "heal_tick: never heals an entity of another force")

  local empty = inventory({})
  character(empty)
  local chest2 = entity({ name = "iron-chest", type = "container", x = 2, y = 0, health = 10, max = 200 })
  local h2, r2 = rep.heal_tick(c, chest2, pf)
  check(h2 == nil and r2 == "no_packs" and chest2.health == 10, "heal_tick: no pack -> no_packs, nothing healed")

  -- a stack whose durability can't be read refuses (fail safe on unknown data)
  local odd = inventory({ { name = "repair-pack", count = 1 } })
  odd[1].durability = nil
  character(odd)
  local chest3 = entity({ name = "iron-chest", type = "container", x = 2, y = 0, health = 10, max = 200 })
  local h3, r3 = rep.heal_tick(c, chest3, pf)
  check(h3 == nil and r3 == "unreadable" and chest3.health == 10, "heal_tick: unreadable pack durability heals nothing")
  check(rep.packs_text(450, 300) == "1.5 repair packs" and rep.packs_text(300, 300) == "1 repair pack",
    "packs_text: pack equivalents")
  check(rep.packs_text(2, 300) == "less than 0.1 repair packs" and rep.packs_text(0, 300) == "0 repair packs",
    "packs_text: a little durability used is not reported as 0 packs")
end

-- ------------------------------------------------- repair job: one target
do -- acceptance: damaged turret at x,y + packs -> full health, packs consumed
  local main = packs(10)
  character(main, 40, 0)
  approached = {}
  local turret = entity({ name = "gun-turret", type = "ammo-turret", x = 0.5, y = 0.5, health = 100, max = 400 })
  local r = run({ target = { x = 0.5, y = 0.5 } })
  check(r and r.status == "done", "repair x,y: done (" .. tostring(r and r.detail) .. ")")
  check(turret.health == 400, "repair x,y: the turret is at full health")
  check(main.count_of("repair-pack") == 10 and math.abs(main[1].durability - 150) < 1e-6,
    "repair x,y: 300 HP took 150 durability (half a pack; the started pack stays)")
  check(#approached > 0 and (c.position.x - 0.5) ^ 2 + (c.position.y - 0.5) ^ 2 <= 100,
    "repair x,y: walked within reach before repairing")
  check(has(r.detail, "gun-turret@(0.5, 0.5) 100→400") and has(r.detail, "restored 300 HP with 0.5 repair packs"),
    "repair x,y: report names entity, HP before→after and packs used")
  check(not has(r.detail, "PARTIAL"), "repair x,y: complete repair is not marked partial")
end

do -- progress: what was healed so far, read-only (the step-out guard ends a job without its tick)
  local main = packs(10)
  character(main, 40, 0)
  approached = {}
  local turret = entity({ name = "gun-turret", type = "ammo-turret", x = 0.5, y = 0.5, health = 100, max = 400 })
  local task = { target = { x = 0.5, y = 0.5 } }
  local seen_before, p1
  local r = run(task, 5000, function(i)
    if i == 1 then seen_before = job.progress(task) or false end
    if turret.health > 100 and turret.health < 400 and not p1 then
      local before = task._rp.entries[1].state
      p1 = job.progress(task)
      check(task._rp.entries[1].state == before, "progress: the entries are only read")
    end
  end)
  check(seen_before == false, "progress: nothing before the first heal (" .. tostring(seen_before) .. ")")
  check(has(p1, "gun-turret@(0.5, 0.5) 100→") and has(p1, "still damaged 1"), "progress: names what was healed ("
    .. tostring(p1) .. ")")
  check(r and r.status == "done" and turret.health == 400, "progress: the job itself goes on unchanged")
end

do -- acceptance: no packs -> failed with a clear message
  character(inventory({}), 0, 0)
  local turret = entity({ name = "gun-turret", type = "ammo-turret", x = 0.5, y = 0.5, health = 100, max = 400 })
  local r = run({ target = { x = 0.5, y = 0.5 } })
  check(r and r.status == "failed" and has(r.detail, "I carry no repair packs")
    and has(r.detail, "gun-turret@(0.5, 0.5) 100/400"), "repair: no packs -> failed, names the damaged turret")
  check(turret.health == 100, "repair: no packs -> nothing healed")
end

do -- nothing damaged: done, even without packs
  character(inventory({}), 0, 0)
  entity({ name = "gun-turret", type = "ammo-turret", x = 0.5, y = 0.5, health = 400, max = 400 })
  local r = run({ target = { x = 0.5, y = 0.5 } })
  check(r and r.status == "done" and has(r.detail, "full health"), "repair x,y: at full health -> done")
  local r2 = run({ target = { x = 0.5, y = 0.5 }, radius = 10 })
  check(r2 and r2.status == "done" and has(r2.detail, "nothing damaged"), "repair radius: nothing damaged -> done")
  local r3 = run({ target = { x = 20, y = 20 } })
  check(r3 and r3.status == "failed" and has(r3.detail, "nothing of ours"), "repair x,y: nothing there -> failed")
end

do -- an enemy building at the point is not ours
  character(packs(5), 0, 0)
  local nest = entity({ name = "gun-turret", type = "ammo-turret", force = ef, x = 0.5, y = 0.5, health = 1, max = 400 })
  local r = run({ target = { x = 0.5, y = 0.5 } })
  check(r and r.status == "failed" and nest.health == 1, "repair x,y: no own entity -> failed, enemy untouched")
end

do -- bad parameters refuse at start
  character(packs(5), 0, 0)
  check(has(err_of(function() job.start({ target = { x = 0, y = 0 }, radius = 33 }) end), "between 0 and 32"),
    "repair: radius above 32 refused")
  check(has(err_of(function() job.start({ radius = 3 }) end), "target"), "repair: target required")
  c.vehicle = { name = "car" }
  check(has(err_of(function() job.start({ target = { x = 0, y = 0 } }) end), "on foot"),
    "repair: in a vehicle -> refused (repairing is done on foot)")
end

-- ------------------------------------------------- repair job: radius
do -- worst first, own known entities only
  local main = packs(10)
  character(main, 0, 0)
  approached = {}
  local a = entity({ name = "stone-furnace", type = "furnace", x = 3, y = 0, health = 100, max = 200 })   -- 50 %
  local b = entity({ name = "gun-turret", type = "ammo-turret", x = -3, y = 0, health = 40, max = 400 })  -- 10 %
  local d = entity({ name = "iron-chest", type = "container", x = 0, y = 3, health = 180, max = 200 })     -- 90 %
  local foe = entity({ name = "stone-wall", type = "wall", force = ef, x = 1, y = 1, health = 1, max = 350 })
  local fog = entity({ name = "iron-chest", type = "container", x = 5, y = 5, health = 1, max = 200, unknown = true })
  local far = entity({ name = "iron-chest", type = "container", x = 30, y = 0, health = 1, max = 200 })
  local r = run({ target = { x = 0, y = 0 }, radius = 10 })
  check(r and r.status == "done" and a.health == 200 and b.health == 400 and d.health == 200,
    "repair radius: every damaged own entity repaired (" .. tostring(r and r.detail) .. ")")
  check(approached[1].x == -3 and has(r.detail, "repaired 3: gun-turret@(-3.0, 0.0) 40→400, stone-furnace"),
    "repair radius: worst first (10 % turret, then 50 % furnace, then 90 % chest)")
  check(foe.health == 1 and fog.health == 1 and far.health == 1,
    "repair radius: enemy, fogged and out-of-radius entities untouched")
end

do -- packs run out mid-way: PARTIAL, names what is still damaged
  local main = packs(1) -- 600 HP
  character(main, 0, 0)
  local a = entity({ name = "gun-turret", type = "ammo-turret", x = 2, y = 0, health = 0.5 * 400, max = 400 })
  local b = entity({ name = "stone-furnace", type = "furnace", x = -2, y = 0, health = 100, max = 1000 })
  local r = run({ target = { x = 0, y = 0 }, radius = 5 })
  check(r and r.status == "done" and has(r.detail, "PARTIAL"), "repair: packs ran out -> done, marked PARTIAL")
  check(b.health == 700 and a.health == 200, "repair: the worst (10 % furnace) got the pack's 600 HP, the turret none")
  check(has(r.detail, "still damaged 2 (out of repair packs): stone-furnace@(-2.0, 0.0) 100→700/1000, "
    .. "gun-turret@(2.0, 0.0) 200/400") and has(r.detail, "restored 600 HP with 1 repair pack")
    and not has(r.detail, "repaired "),
    "repair: report says what is still damaged and why, with the HP really restored (" .. tostring(r.detail) .. ")")
  check(main.count_of("repair-pack") == 0, "repair: the one pack is used up")
end

do -- health is a float32 in the game: a hair below max counts as full (live: 200→400/400 "still damaged")
  local main = packs(1, 100) -- 200 HP left
  character(main, 0, 0)
  local a = entity({ name = "gun-turret", type = "ammo-turret", x = 0, y = 0, health = 200, max = 400 })
  local b = entity({ name = "iron-chest", type = "container", x = 3, y = 0, health = 100, max = 200 })
  local real_heal = rep.heal_tick
  -- the engine stores health as float32: an exact 400 may read back as 399.99997
  rep.heal_tick = function(...)
    local h, u, w = real_heal(...)
    if h and a.health == 400 then a.health = 399.99997 end
    return h, u, w
  end
  local r = run({ target = { x = 0, y = 0 }, radius = 5 })
  rep.heal_tick = real_heal
  check(r and has(r.detail, "repaired 1: gun-turret@(0.0, 0.0) 200→400") and has(r.detail, "still damaged 1")
    and not has(r.detail, "gun-turret@(0.0, 0.0) 200→400/400"),
    "repair: a target a hair below max after the last pack counts as repaired (" .. tostring(r and r.detail) .. ")")
  local hair = entity({ name = "iron-chest", type = "container", x = 9, y = 9, health = 199.99998, max = 200 })
  check(not rep.is_damaged(hair, pf), "is_damaged: a hair below max is not damaged")
  check(b.health == 100, "repair: the chest got nothing after the pack ran out")
end

-- like the engine: reading anything but .valid from a destroyed entity errors
local function destroy(e)
  e.valid = false
  local pos = e.position
  e.position = nil
  setmetatable(e, { __index = function(_, k)
    if k == "position" then error("LuaEntity API call when LuaEntity was invalid.") end
  end })
  return pos
end

do -- the current target destroyed mid-repair: marked gone, the job goes on and reports
  character(packs(5), 0, 0)
  local a = entity({ name = "gun-turret", type = "ammo-turret", x = 2, y = 0, health = 40, max = 400 })
  local b = entity({ name = "iron-chest", type = "container", x = -2, y = 0, health = 100, max = 200 })
  local ok, r = pcall(run, { target = { x = 0, y = 0 }, radius = 5 }, 2000, function(i)
    if i == 3 then destroy(a) end
  end)
  check(ok and r and r.status == "done" and b.health == 200,
    "repair: current target destroyed -> no Lua error, the next one is repaired (" .. tostring(r and r.detail or r) .. ")")
  check(ok and r and has(r.detail, "gun-turret@(2.0, 0.0) (it is gone)"), "repair: the destroyed target is reported as gone")
end

do -- radius 0: a proxy or ghost on the point doesn't hide the damaged building
  character(packs(5), 0, 0)
  entity({ name = "item-request-proxy", type = "item-request-proxy", x = 0.5, y = 0.5, health = 0, max = 0 })
  entity({ name = "tile-ghost", type = "tile-ghost", x = 0.6, y = 0.5, health = 0, max = 0 })
  entity({ name = "character-corpse", type = "character-corpse", x = 0.4, y = 0.5, health = 0, max = 0 })
  local t = entity({ name = "gun-turret", type = "ammo-turret", x = 1, y = 1, health = 100, max = 400 })
  local r = run({ target = { x = 0.5, y = 0.5 } })
  check(r and r.status == "done" and t.health == 400,
    "repair x,y: the damaged turret under a proxy/ghost/corpse is repaired (" .. tostring(r and r.detail) .. ")")
end

do -- an unreachable target is skipped and named; all unreachable -> failed
  character(packs(5), 0, 0)
  local a = entity({ name = "iron-chest", type = "container", x = 4, y = 0, health = 100, max = 200 })
  local b = entity({ name = "iron-chest", type = "container", x = -4, y = 0, health = 150, max = 200 })
  unreachable = { { x = 4, y = 0 } }
  local r = run({ target = { x = 0, y = 0 }, radius = 6 })
  check(r and r.status == "done" and b.health == 200 and a.health == 100 and has(r.detail, "PARTIAL")
    and has(r.detail, "skipped 1: iron-chest@(4.0, 0.0) (couldn't get in range: no path)"),
    "repair: unreachable one skipped and named, the other repaired")
  unreachable = { { x = 4, y = 0 }, { x = -4, y = 0 } }
  b.health = 150
  local r2 = run({ target = { x = 0, y = 0 }, radius = 6 })
  check(r2 and r2.status == "failed", "repair: nothing reachable -> failed")
  unreachable = {}
end

do -- checked at the moment of action: a target that changes hands after the scan is not healed
  character(packs(5), 0, 0)
  local a = entity({ name = "iron-chest", type = "container", x = 2, y = 0, health = 100, max = 200 })
  local task = { target = { x = 0, y = 0 }, radius = 5 }
  local r = run(task, 100, function(i) if i == 2 then a.force = ef end end)
  check(r and a.health < 200 and has(r.detail, "skipped 1") and has(r.detail, "isn't ours"),
    "repair: entity of another force at heal time -> skipped with the reason, healing stopped")
end

do -- every job ends: an entity under constant fire is given up after a bound
  character(packs(100), 0, 0)
  local a = entity({ name = "iron-chest", type = "container", x = 2, y = 0, health = 100, max = 200 })
  local r = run({ target = { x = 0, y = 0 }, radius = 5 }, 5000, function() a.health = math.max(1, a.health - 3) end)
  check(r ~= nil and has(r.detail, "keeps taking damage"), "repair: taking damage faster than repaired -> ends, says so")
end

-- ------------------------------------------- defend_area uses the helper
do
  package.loaded["scripts.equipment"] = { current_gun = function() return "pistol" end }
  package.loaded["scripts.actions.walk"] = { begin = function() end, step = function() return "arrived" end }
  package.loaded["scripts.chat"] = { say = function(m) _G.said = (_G.said or "") .. m.text .. "\n" end }
  package.loaded["scripts.events"] = { push = function() end }
  package.loaded["scripts.actions.vehicle_fight"] = { in_vehicle = function() return nil end }
  local defend = require("scripts.actions.defend")
  local main = packs(2)
  character(main, 0, 0)
  c.get_inventory = function() return nil end
  c.get_main_inventory = function() return main end
  local chest = entity({ name = "iron-chest", type = "container", x = 2, y = 0, health = 100, max = 200 })
  local task = { radius = 10, center = { x = 0, y = 0 } }
  defend.start(task)
  for _ = 1, 200 do
    game.tick = game.tick + 1
    defend.tick(task)
  end
  check(chest.health == 200, "defend_area: repairs through the shared helper")
  check(main.count_of("repair-pack") == 2 and math.abs(main[1].durability - 250) < 1e-6,
    "defend_area: 100 HP drained 50 durability from the pack (prototype numbers)")
end
do -- defend_area names a damaged structure it can't judge (once), and doesn't heal it
  local defend = require("scripts.actions.defend")
  _G.said = nil
  local main = packs(2)
  character(main, 0, 0)
  c.get_inventory = function() return nil end
  local odd = entity({ name = "odd-chest", type = "container", x = 2, y = 0, health = 100, max = 200, no_modifier = true })
  local task = { radius = 10, center = { x = 0, y = 0 } }
  defend.start(task)
  for _ = 1, 400 do
    game.tick = game.tick + 1
    defend.tick(task)
  end
  local _, n = string.gsub(_G.said or "", "repair speed can't be read", "")
  check(odd.health == 100 and n == 1 and has(_G.said, "odd-chest"),
    "defend_area: an unjudgeable damaged structure is named once with the reason, not healed (" .. tostring(_G.said) .. ")")
  local _, r, why, unknown = rep.heal_tick(c, odd, pf)
  local zero = entity({ name = "zero-wall", type = "wall", x = 3, y = 0, health = 10, max = 350, modifier = 0 })
  local _, r0, _, unknown0 = rep.heal_tick(c, zero, pf)
  check(r == "cant" and has(why, "repair speed") and unknown == true and r0 == "cant" and not unknown0,
    "heal_tick: passes on whether a refusal is unknown data")
end

do -- the character is lost after some heals: failed, but the report keeps what was done
  character(packs(5), 0, 0)
  local a = entity({ name = "iron-chest", type = "container", x = 2, y = 0, health = 100, max = 200 })
  local r = run({ target = { x = 0, y = 0 }, radius = 5 }, 100, function(i) if i == 6 then c = nil end end)
  check(r and r.status == "failed" and has(r.detail, "the companion character is gone")
    and has(r.detail, "restored 10 HP") and has(r.detail, "iron-chest@(2.0, 0.0) 100→110/200"),
    "repair: character gone mid-job -> failed with the summary (" .. tostring(r and r.detail) .. ")")
  character(packs(5), 0, 0)
  local t = { target = { x = 0, y = 0 }, radius = 5 }
  job.start(t)
  c = nil
  local ok, r2 = pcall(job.tick, t)
  check(ok and r2 and r2.status == "failed" and r2.detail == "the companion character is gone",
    "repair: character gone before the scan -> failed, no Lua error")
end

do -- the current target got repaired by someone else during the walk: done, not skipped
  character(packs(5), 0, 0)
  local a = entity({ name = "iron-chest", type = "container", x = 4, y = 0, health = 100, max = 200 })
  unreachable = { { x = 4, y = 0 } }
  delayed = { ["4,0"] = 3 }
  local r = run({ target = { x = 0, y = 0 }, radius = 5 }, 100, function(i) if i == 2 then a.health = 200 end end)
  unreachable, delayed = {}, {}
  check(r and r.status == "done" and not has(r.detail, "skipped"),
    "repair: target full before the approach ends -> settled as done (" .. tostring(r and r.detail) .. ")")
end


-- -------------------------------------- review round (PR #85)
do -- repair_speed_modifier 0 or unreadable refuses (fail safe), positive ones (walls 2) work
  character(packs(5), 0, 0)
  local zero = entity({ name = "odd-wall", type = "wall", x = 2, y = 0, health = 10, max = 350, modifier = 0 })
  local blank = entity({ name = "odd-chest", type = "container", x = 3, y = 0, health = 10, max = 200, no_modifier = true })
  local wall = entity({ name = "stone-wall", type = "wall", x = 4, y = 0, health = 10, max = 350, modifier = 2 })
  local ok0, why0 = rep.can_repair(zero, pf)
  check(not ok0 and has(why0, "repair speed"), "can_repair: repair_speed_modifier 0 refuses with a reason (" .. tostring(why0) .. ")")
  local okn, whyn = rep.can_repair(blank, pf)
  check(not okn and has(whyn, "repair speed"), "can_repair: unreadable repair_speed_modifier refuses with a reason")
  check(rep.can_repair(wall, pf), "can_repair: a wall (modifier 2) is repairable")
  local h0, r0 = rep.heal_tick(c, zero, pf)
  local hn, rn = rep.heal_tick(c, blank, pf)
  check(h0 == nil and r0 == "cant" and zero.health == 10 and hn == nil and rn == "cant" and blank.health == 10,
    "heal_tick: modifier 0 or unreadable heals nothing")
  check(rep.numbers(zero) == nil and rep.numbers(blank) == nil, "numbers: no numbers without a positive modifier")
end

do -- radius: an entity whose prototype can't be read is named with the reason, not silently left out
  character(packs(5), 0, 0)
  local blind = entity({ name = "odd", type = "container", x = 2, y = 0, health = 1, max = 10, no_proto = true })
  local r = run({ target = { x = 0, y = 0 }, radius = 5 })
  check(r and r.status == "failed" and not has(r.detail, "nothing damaged")
    and has(r.detail, "odd@(2.0, 0.0) (its prototype can't be read)"),
    "repair radius: only an unreadable entity -> failed, named with the reason (" .. tostring(r and r.detail) .. ")")
  local chest = entity({ name = "iron-chest", type = "container", x = -2, y = 0, health = 100, max = 200 })
  local r2 = run({ target = { x = 0, y = 0 }, radius = 5 })
  check(r2 and r2.status == "done" and chest.health == 200 and has(r2.detail, "PARTIAL")
    and has(r2.detail, "odd@(2.0, 0.0) (its prototype can't be read)"),
    "repair radius: the readable one repaired, the unreadable one named, PARTIAL (" .. tostring(r2 and r2.detail) .. ")")
  character(inventory({}), 0, 0)
  entity({ name = "odd", type = "container", x = 2, y = 0, health = 1, max = 10, no_proto = true })
  entity({ name = "iron-chest", type = "container", x = -2, y = 0, health = 100, max = 200 })
  local ok3, r3 = pcall(run, { target = { x = 0, y = 0 }, radius = 5 })
  check(ok3 and r3 and r3.status == "failed" and has(r3.detail, "I carry no repair packs")
    and has(r3.detail, "damaged: iron-chest@(-2.0, 0.0) 100/200; can't check: odd@(2.0, 0.0) (its prototype can't be read)"),
    "repair radius: no packs -> names the unreadable one too, no Lua error ("
    .. tostring(r3 and r3.detail or r3) .. ")")
  -- entities without health (projectiles, beams: max_health 0) are known exclusions
  character(packs(5), 0, 0)
  entity({ name = "laser-beam", type = "beam", x = 1, y = 0, health = 0, max = 0 })
  local r4 = run({ target = { x = 0, y = 0 }, radius = 5 })
  check(r4 and r4.status == "done" and has(r4.detail, "nothing damaged"), "repair radius: an entity without health is no reason to fail")
end

do -- a target that moves to another surface (at the same coordinates) is not healed
  character(packs(5), 0, 0)
  local car = entity({ name = "car", type = "car", x = 2, y = 0, health = 100, max = 450 })
  local other = { index = 2, name = "elsewhere" }
  local r = run({ target = { x = 0, y = 0 }, radius = 5 }, 400, function(i) if i == 3 then car.surface = other end end)
  local hp_then = car.health
  check(r and has(r.detail, "car@(2.0, 0.0) (it is on another surface)") and hp_then < 450,
    "repair: target on another surface -> skipped with the reason (" .. tostring(r and r.detail) .. ")")
  car.surface = other
  local h, res = rep.heal_tick(c, car, pf)
  check(h == nil and res == "cant" and car.health == hp_then, "heal_tick: never heals across surfaces")
end

do -- the heal that crosses the budget and fills the target settles it as repaired
  character(packs(5), 0, 0)
  local a = entity({ name = "iron-chest", type = "container", x = 2, y = 0, health = 6, max = 10 })
  -- damaged back to 6 for 15 ticks (30 HP healed = the budget), then left alone
  local r = run({ target = { x = 0, y = 0 }, radius = 5 }, 200, function(i) if i <= 15 then a.health = 6 end end)
  check(r and r.status == "done" and a.health == 10 and not has(r.detail, "PARTIAL")
    and not has(r.detail, "keeps taking damage") and has(r.detail, "repaired 1: iron-chest"),
    "repair: last heal past the budget that makes it full -> repaired, not skipped (" .. tostring(r and r.detail) .. ")")
end

do -- repaired to full, then destroyed: stays in the repaired list, noted as lost; PARTIAL, not failed
  character(packs(5), 0, 0)
  local a = entity({ name = "gun-turret", type = "ammo-turret", x = 2, y = 0, health = 100, max = 200 })
  local b = entity({ name = "iron-chest", type = "container", x = -2, y = 0, health = 150, max = 200 })
  local ok, r = pcall(run, { target = { x = 0, y = 0 }, radius = 5 }, 500, function(i) if i == 60 then destroy(a) end end)
  check(ok and r and r.status == "done" and b.health == 200 and has(r.detail, "PARTIAL")
    and not has(r.detail, "→gone") and has(r.detail, "repaired 2: gun-turret@(2.0, 0.0) 100→200 (lost afterwards)")
    and not has(r.detail, "(it is gone)"),
    "repair: a repaired target destroyed later stays repaired, noted as lost, PARTIAL (" .. tostring(r and r.detail or r) .. ")")
  -- the only healed target lost afterwards, the other unreachable: still done (HP were restored), PARTIAL
  character(packs(5), 0, 0)
  local a2 = entity({ name = "gun-turret", type = "ammo-turret", x = 2, y = 0, health = 100, max = 200 })
  entity({ name = "iron-chest", type = "container", x = -4, y = 0, health = 150, max = 200 })
  unreachable = { { x = -4, y = 0 } }
  local ok2, r2 = pcall(run, { target = { x = 0, y = 0 }, radius = 5 }, 500, function(i)
    if i > 1 and a2.valid and a2.health == 200 then destroy(a2) end
  end)
  unreachable = {}
  check(ok2 and r2 and r2.status == "done" and has(r2.detail, "PARTIAL")
    and has(r2.detail, "gun-turret@(2.0, 0.0) 100→200 (lost afterwards)"),
    "repair: lost-after-repair target keeps the job done, not failed (" .. tostring(r2 and r2.detail or r2) .. ")")
end

do -- radius over an undamaged area with an unreadable full-health entity: nothing damaged -> done
  character(packs(5), 0, 0)
  entity({ name = "iron-chest", type = "container", x = 2, y = 0, health = 200, max = 200 })
  entity({ name = "odd-chest", type = "container", x = -2, y = 0, health = 200, max = 200, no_modifier = true })
  entity({ name = "odd", type = "container", x = 0, y = 2, health = 10, max = 10, no_proto = true })
  local r = run({ target = { x = 0, y = 0 }, radius = 5 })
  check(r and r.status == "done" and has(r.detail, "nothing damaged"),
    "repair radius: full-health entities with unreadable prototype/modifier -> done (" .. tostring(r and r.detail) .. ")")
  -- radius 0: same rule at the point
  local rp0 = run({ target = { x = -2, y = 0 } })
  check(rp0 and rp0.status == "done" and has(rp0.detail, "full health"),
    "repair x,y: full-health entity with unreadable modifier -> done (" .. tostring(rp0 and rp0.detail) .. ")")
  -- damaged with an unreadable modifier, or health unreadable: still named
  character(packs(5), 0, 0)
  entity({ name = "odd-chest", type = "container", x = -2, y = 0, health = 100, max = 200, no_modifier = true })
  local nohp = entity({ name = "blank", type = "container", x = 2, y = 0, health = 100, max = 200 })
  nohp.health = nil
  local r2 = run({ target = { x = 0, y = 0 }, radius = 5 })
  check(r2 and r2.status == "failed" and has(r2.detail, "odd-chest@(-2.0, 0.0) (its repair speed can't be read)")
    and has(r2.detail, "blank@(2.0, 0.0) (its health can't be read)"),
    "repair radius: damaged+unreadable modifier and unreadable health are named (" .. tostring(r2 and r2.detail) .. ")")
end

do -- untouched target destroyed before packs run out: still reported as gone
  character(packs(1, 50), 0, 0) -- 100 HP
  local a = entity({ name = "stone-furnace", type = "furnace", x = 2, y = 0, health = 100, max = 1000 })
  local b = entity({ name = "iron-chest", type = "container", x = -2, y = 0, health = 150, max = 200 })
  local ok, r = pcall(run, { target = { x = 0, y = 0 }, radius = 5 }, 500, function(i) if i == 10 then destroy(b) end end)
  check(ok and r and has(r.detail, "PARTIAL") and has(r.detail, "iron-chest@(-2.0, 0.0) (it is gone)"),
    "repair: an untouched target destroyed meanwhile is named as gone (" .. tostring(r and r.detail or r) .. ")")
end

if failures > 0 then
  print(failures .. " check(s) failed")
  os.exit(1)
end
print("repair: all ok")
os.exit(0)
