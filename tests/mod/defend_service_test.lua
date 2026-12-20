-- Offline tests for defend_area's service scan (issue #84): a need the
-- character can't meet (a turret wanting ammo it doesn't carry or that
-- doesn't fit, a target it can't reach, damage without repair packs) must not
-- be picked again every scan and starve the work behind it; it is taken up
-- again as soon as it can be met.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end
local function has(s, sub) return type(s) == "string" and string.find(s, sub, 1, true) ~= nil end
local function count_of(s, sub)
  local n, i = 0, 1
  while s do
    local a, b = string.find(s, sub, i, true)
    if not a then break end
    n, i = n + 1, b + 1
  end
  return n
end

local pf, ef = { name = "player" }, { name = "enemy" }
_G.game = { tick = 0, forces = { player = pf, enemy = ef } }
_G.defines = {
  shooting = { not_shooting = 0, shooting_enemies = 1 },
  inventory = { character_ammo = 1, turret_ammo = 2 },
}

local PACK_DURABILITY = 300
_G.prototypes = { item = {
  ["repair-pack"] = { name = "repair-pack", type = "repair-tool", speed = 2,
    get_durability = function() return PACK_DURABILITY end },
  ["firearm-magazine"] = { name = "firearm-magazine", type = "ammo" },
  ["cannon-shell"] = { name = "cannon-shell", type = "ammo" },
} }

-- ---------------------------------------------------------------- stubs
-- The character's main inventory: slots with name/count (repair packs carry
-- durability like engine stacks), get_contents as the game returns it.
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
  inv.get_item_count = function(name)
    local n = 0
    for i = 1, #inv do if inv[i].valid_for_read and inv[i].name == name then n = n + inv[i].count end end
    return n
  end
  inv.get_contents = function()
    local out, seen = {}, {}
    for i = 1, #inv do
      local s = inv[i]
      if s.valid_for_read and not seen[s.name] then
        seen[s.name] = true
        out[#out + 1] = { name = s.name, count = inv.get_item_count(s.name), quality = "normal" }
      end
    end
    return out
  end
  inv.add = function(name, n)
    inv[#inv + 1] = { valid_for_read = true, name = name, count = n }
  end
  -- LuaInventory.remove takes an item spec; the tests also call it as (name, n)
  inv.remove = function(name, n)
    if type(name) == "table" then name, n = name.name, name.count or 1 end
    local removed = 0
    for i = 1, #inv do
      local s = inv[i]
      if removed < n and s.valid_for_read and s.name == name then
        local take = math.min(n - removed, s.count)
        s.count = s.count - take
        removed = removed + take
        if s.count == 0 then s.valid_for_read, s.name = false, nil end
      end
    end
    return removed
  end
  return inv
end

local world = {}
local c
local function entity(o)
  local e = {
    name = o.name, type = o.type or o.name, force = pf, valid = true, unit_number = #world + 1,
    position = { x = o.x, y = o.y }, health = o.health, max_health = o.max,
    surface = c and c.surface,
    prototype = { repair_speed_modifier = o.modifier or 1, has_flag = function() return false end },
  }
  world[#world + 1] = e
  return e
end

-- A gun turret: its ammo slot accepts only `accepts` (like the game, where
-- a gun turret takes bullets but not cannon shells).
local function turret(x, y, accepts, ammo)
  local t = entity({ name = "gun-turret", type = "ammo-turret", x = x, y = y, health = 400, max = 400 })
  t.ammo = ammo or 0
  t.accepts = accepts or { ["firearm-magazine"] = true }
  t.get_inventory = function(i)
    if i ~= defines.inventory.turret_ammo then return nil end
    return { get_item_count = function() return t.ammo end }
  end
  t.can_insert = function(st) return t.accepts[st.name] == true and t.ammo < 200 end
  t.insert = function(st)
    if not t.accepts[st.name] then return 0 end
    local n = math.min(st.count, 200 - t.ammo)
    t.ammo = t.ammo + n
    return n
  end
  return t
end

local main
local function character(contents)
  world = {}
  main = inventory(contents)
  c = { valid = true, name = "character", type = "character", force = pf, position = { x = 0, y = 0 },
    reach_distance = 10, vehicle = nil }
  c.get_main_inventory = function() return main end
  c.get_inventory = function() return nil end
  c.get_item_count = function(n) return main.get_item_count(n) end
  c.remove_item = function(st) return main.remove(st.name, st.count) end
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

local function walker_no_path(goal)
  return string.format("the pathfinder found no path — (%.1f, %.1f) is 20 tiles away; water, cliffs or buildings "
    .. "may block every way (an island?). Try a goal on this side, or walk in shorter legs", goal.x, goal.y)
end
local approached = {}
local unreachable = {}
local function approaches_to(x, y)
  local n = 0
  for _, p in ipairs(approached) do if p.x == x and p.y == y then n = n + 1 end end
  return n
end
package.loaded["scripts.companion"] = {
  require_companion = function() return c end,
  get = function() return c end,
}
package.loaded["scripts.vision"] = {
  filter_known = function(list) return list end,
  -- enemies are visible only in the #87 tests (enemies_visible = true)
  filter_visible = function(list)
    if not _G.enemies_visible then return {} end
    local out = {}
    for _, e in ipairs(list) do if e.valid and not e.hidden then out[#out + 1] = e end end
    return out
  end,
}
package.loaded["scripts.actions.approach"] = {
  -- like approach.ensure: within reach is "ok" before any pathfinding; only
  -- a target out of reach can fail to be reached
  ensure = function(_, ch, pos, reach)
    approached[#approached + 1] = { x = pos.x, y = pos.y }
    if (ch.position.x - pos.x) ^ 2 + (ch.position.y - pos.y) ^ 2 <= reach * reach then return "ok" end
    for _, u in ipairs(unreachable) do
      if u.x == pos.x and u.y == pos.y then
        return { status = "failed", detail = "couldn't get in range: " .. (u.why or walker_no_path(pos)) }
      end
    end
    if (ch.position.x - pos.x) ^ 2 + (ch.position.y - pos.y) ^ 2 > reach * reach then
      ch.position = { x = pos.x + reach - 1, y = pos.y }
    end
    return "ok"
  end,
}
package.loaded["scripts.equipment"] = { current_gun = function() return "pistol" end }
-- walk toward an enemy (#87): a goal listed in unreachable_enemies fails the
-- way walk.step does, {failed = <walker text>}; the text is the walker's
-- "no path" one (it names the goal's position) unless the entry gives `why`;
-- every begin is recorded
local walks = {}
local unreachable_enemies = {}
package.loaded["scripts.actions.walk"] = {
  begin = function(w, _, goal) w.goal = goal; walks[#walks + 1] = { x = goal.x, y = goal.y } end,
  step = function(w)
    for _, u in ipairs(unreachable_enemies) do
      if w.goal and u.x == w.goal.x and u.y == w.goal.y then
        return { failed = u.why or walker_no_path(w.goal) }
      end
    end
    return "arrived"
  end,
}
package.loaded["scripts.chat"] = { say = function(m) _G.said = (_G.said or "") .. m.text .. "\n" end }
local pushed = {}
package.loaded["scripts.events"] = { push = function(kind, text) pushed[#pushed + 1] = { kind = kind, text = text } end }
package.loaded["scripts.actions.vehicle_fight"] = { in_vehicle = function() return nil end }

local defend = require("scripts.actions.defend")

local function guard(ticks, task)
  task = task or { radius = 16, center = { x = 0, y = 0 } }
  if not task._def then defend.start(task) end
  for _ = 1, ticks do
    game.tick = game.tick + 1
    local r = defend.tick(task)
    if r then return task, r end
  end
  return task, nil
end

local function packs(n) return { name = "repair-pack", count = n, durability = PACK_DURABILITY } end

-- --------------------------------------------- acceptance tests from #84
do -- an empty turret and no magazines: the damaged wall still gets repaired
  _G.said, approached, unreachable = nil, {}, {}
  character({ packs(5) })
  local t = turret(3, 0)
  local wall = entity({ name = "stone-wall", type = "wall", x = -3, y = 0, health = 50, max = 350, modifier = 2 })
  local task = guard(600)
  check(wall.health == 350, "no magazines: the empty turret doesn't starve the repair (wall at " .. wall.health .. ")")
  check(t.ammo == 0, "no magazines: nothing put into the turret")
  check(count_of(_G.said, "bring me magazines") == 1,
    "no magazines: the missing ammo is said once (" .. tostring(_G.said) .. ")")
  check(approaches_to(3, 0) == 0, "no magazines: the character doesn't walk to a turret it can't fill")

  -- magazines arrive: the turret is refilled on a later scan
  main.add("firearm-magazine", 20)
  guard(300, task)
  check(t.ammo == 10 and main.get_item_count("firearm-magazine") == 10,
    "magazines added later: the turret is refilled (" .. t.ammo .. " in the turret)")
  check(task._def.refills == 1, "magazines added later: the refill is counted")

  -- out again and empty again: warned again (the warning re-arms after a refill)
  t.ammo = 0
  main.remove("firearm-magazine", 10)
  guard(300, task)
  check(count_of(_G.said, "bring me magazines") == 2, "out of magazines again: said again after the refill")
end

do -- the character carries ammo the turret doesn't take: no starving either
  _G.said, approached, unreachable = nil, {}, {}
  character({ packs(5), { name = "cannon-shell", count = 20 } })
  local t = turret(3, 0)
  local wall = entity({ name = "stone-wall", type = "wall", x = -3, y = 0, health = 50, max = 350, modifier = 2 })
  guard(600)
  check(wall.health == 350, "ammo that doesn't fit: the wall still gets repaired")
  check(t.ammo == 0 and main.get_item_count("cannon-shell") == 20, "ammo that doesn't fit: nothing taken or inserted")
  check(count_of(_G.said, "bring me magazines") == 1 and has(_G.said, "gun-turret"),
    "ammo that doesn't fit: said once, naming the turret (" .. tostring(_G.said) .. ")")
end

do -- the right ammo after the wrong one: the fitting item is picked
  _G.said, approached, unreachable = nil, {}, {}
  character({ { name = "cannon-shell", count = 20 }, { name = "firearm-magazine", count = 20 } })
  local t = turret(3, 0)
  guard(300)
  check(t.ammo == 10 and main.get_item_count("cannon-shell") == 20,
    "two ammo kinds carried: the turret gets the one it takes")
end

do -- the turret's ammo slot accepts nothing readable: held, said, no starving
  _G.said, approached, unreachable = nil, {}, {}
  character({ packs(5), { name = "firearm-magazine", count = 20 } })
  local t = turret(3, 0)
  t.can_insert = function() error("can't read") end
  local wall = entity({ name = "stone-wall", type = "wall", x = -3, y = 0, health = 50, max = 350, modifier = 2 })
  guard(600)
  check(wall.health == 350 and t.ammo == 0, "turret that can't be checked: not filled blindly, wall repaired")
  check(count_of(_G.said, "can't tell whether the gun-turret") == 1 and not has(_G.said, "bring me magazines"),
    "turret that can't be checked: said once, as unknown (" .. tostring(_G.said) .. ")")
end

do -- a turret it can't reach doesn't starve the repairs; said once, retried later
  _G.said, approached, unreachable = nil, {}, { { x = 14, y = 0 } } -- out of reach (10), inside the radius
  character({ packs(5), { name = "firearm-magazine", count = 20 } })
  local t = turret(14, 0)
  local wall = entity({ name = "stone-wall", type = "wall", x = -3, y = 0, health = 50, max = 350, modifier = 2 })
  local task = guard(600)
  check(wall.health == 350, "unreachable turret: the wall still gets repaired")
  check(approaches_to(14, 0) == 1, "unreachable turret: tried once in 10 s, not every scan (" .. approaches_to(14, 0) .. ")")
  check(count_of(_G.said, "can't reach the gun-turret") == 1,
    "unreachable turret: said once with the name (" .. tostring(_G.said) .. ")")
  unreachable = {}
  guard(1800, task)
  check(t.ammo == 10, "unreachable turret: tried again later and refilled once a path exists")
end

do -- an unreachable damaged structure doesn't starve the next one
  _G.said, approached, unreachable = nil, {}, { { x = -14, y = 0 } }
  character({ packs(5) })
  local far = entity({ name = "stone-wall", type = "wall", x = -14, y = 0, health = 50, max = 350, modifier = 2 })
  local near = entity({ name = "stone-wall", type = "wall", x = 4, y = 0, health = 50, max = 350, modifier = 2 })
  guard(600)
  check(near.health == 350 and far.health == 50, "unreachable wall: the next damaged wall gets repaired")
  check(approaches_to(-14, 0) == 1, "unreachable wall: tried once, not every scan")
end

do -- no repair packs: damage is reported once, no walking to every damaged wall
  _G.said, approached, unreachable = nil, {}, {}
  character({})
  local wall = entity({ name = "stone-wall", type = "wall", x = -3, y = 0, health = 50, max = 350, modifier = 2 })
  local task = guard(600)
  check(count_of(_G.said, "no repair packs") == 1, "no packs: said once (" .. tostring(_G.said) .. ")")
  check(approaches_to(-3, 0) == 0, "no packs: the character doesn't walk to a wall it can't repair")
  main.add("repair-pack", 1)
  main[#main].durability = PACK_DURABILITY
  main[#main].drain_durability = function(a) main[#main].durability = main[#main].durability - a end
  guard(300, task)
  check(wall.health == 350, "packs added later: the wall is repaired")
end

do -- unreadable repair packs: a pack problem, not the wall's; no wandering from wall to wall
  _G.said, approached, unreachable = nil, {}, {}
  character({ packs(5) })
  main[1].durability = nil -- the game wouldn't tell us
  local w1 = entity({ name = "stone-wall", type = "wall", x = -3, y = 0, health = 50, max = 350, modifier = 2 })
  local w2 = entity({ name = "stone-wall", type = "wall", x = 4, y = 0, health = 50, max = 350, modifier = 2 })
  local task = guard(600)
  check(approaches_to(-3, 0) + approaches_to(4, 0) == 1,
    "unreadable packs: one wall tried, then repairs held (" .. approaches_to(-3, 0) + approaches_to(4, 0) .. " walks)")
  check(count_of(_G.said, "can't read my repair packs") == 1, "unreadable packs: said once (" .. tostring(_G.said) .. ")")
  -- the packs change (readable again, one more): repairs resume at once
  main[1].durability = PACK_DURABILITY
  main[1].count = 6
  guard(600, task)
  check(w1.health == 350 and w2.health == 350, "pack state changed: both walls repaired")
end

do -- unreadable packs that don't change: tried again after the skip time, not before
  _G.said, approached, unreachable = nil, {}, {}
  character({ packs(5) })
  main[1].durability = nil
  entity({ name = "stone-wall", type = "wall", x = -3, y = 0, health = 50, max = 350, modifier = 2 })
  local task = guard(1700)
  local before = approaches_to(-3, 0)
  guard(400, task)
  local after = approaches_to(-3, 0)
  guard(1300, task)
  check(before == 1 and after == 2 and approaches_to(-3, 0) == 2,
    "unchanged unreadable packs: retried once after 30 s, then held again (" .. before .. "/" .. after .. ")")
end

do -- a turret whose repair is refused still gets refilled
  _G.said, approached, unreachable = nil, {}, {}
  character({ packs(5) })
  local t = turret(3, 0)
  t.health = 100
  t.surface = { index = 2, name = "elsewhere" } -- heal_tick refuses it ("another surface")
  local task = guard(300)
  check(t.health == 100 and approaches_to(3, 0) == 1, "refused repair: tried once, not healed")
  main.add("firearm-magazine", 20)
  guard(300, task)
  check(t.ammo == 10, "refused repair: the turret is still refilled within the skip time (" .. t.ammo .. ")")
end

do -- a turret whose refill took nothing is still repaired
  _G.said, approached, unreachable = nil, {}, {}
  character({ packs(5), { name = "firearm-magazine", count = 20 } })
  local t = turret(3, 0)
  t.health = 100
  t.insert = function() return 0 end -- can_insert says yes, the insert takes nothing
  guard(600)
  check(t.health == 400 and t.ammo == 0 and main.get_item_count("firearm-magazine") == 20,
    "refill took nothing: the turret is still repaired, no ammo lost (" .. t.health .. ")")
end

do -- unreachable is the target's state: a turret needing ammo and repair is approached once per 30 s
  _G.said, approached, unreachable = nil, {}, { { x = 14, y = 0 } }
  character({ packs(5), { name = "firearm-magazine", count = 20 } })
  local t = turret(14, 0)
  t.health = 100
  local task = guard(1700)
  check(approaches_to(14, 0) == 1,
    "unreachable turret needing ammo and repair: one approach in 30 s (" .. approaches_to(14, 0) .. ")")
  check(count_of(_G.said, "can't reach the gun-turret") == 1, "unreachable turret needing both: said once")
  unreachable = {}
  guard(600, task)
  check(t.ammo == 10 and t.health == 400, "reachable again after 30 s: refilled and repaired")
end

do -- an unreadable inventory is reported as such, not as "I carry none"
  _G.said, approached, unreachable = nil, {}, {}
  character({ { name = "firearm-magazine", count = 20 } })
  main.get_contents = function() error("can't read") end
  local t = turret(3, 0)
  guard(300)
  check(t.ammo == 0 and has(_G.said, "can't read my inventory") and not has(_G.said, "carry none"),
    "inventory unreadable: not filled, said as unreadable (" .. tostring(_G.said) .. ")")
end

do -- an empty inventory read fine: "I carry none it takes"
  _G.said, approached, unreachable = nil, {}, {}
  character({})
  local t = turret(3, 0)
  guard(300)
  check(t.ammo == 0 and has(_G.said, "carry none it takes") and not has(_G.said, "can't read"),
    "inventory empty: said as carrying none (" .. tostring(_G.said) .. ")")
end

do -- unreachable warnings don't flood the shared event ring: one event per 30 s, chat names each
  _G.said, approached, unreachable, pushed = nil, {}, { { x = 14, y = 0 }, { x = -14, y = 0 }, { x = 0, y = 14 } }, {}
  character({ packs(5), { name = "firearm-magazine", count = 20 } })
  turret(14, 0)
  turret(-14, 0)
  turret(0, 14)
  local task = guard(1700)
  local n = 0
  for _, ev in ipairs(pushed) do if has(ev.text, "couldn't reach") then n = n + 1 end end
  check(count_of(_G.said, "can't reach the gun-turret") == 3, "three unreachable turrets: each named in chat once")
  check(n == 1, "three unreachable turrets within 30 s: one supply_warning event (" .. n .. ")")
  guard(1900, task)
  n = 0
  for _, ev in ipairs(pushed) do if has(ev.text, "couldn't reach") then n = n + 1 end end
  check(n <= 2, "unreachable events stay at one per 30 s (" .. n .. " after 60 s)")
  local all = ""
  for _, ev in ipairs(pushed) do all = all .. ev.text .. "\n" end
  check(has(all, "(14.0, 0.0)") and has(all, "(-14.0, 0.0)") and has(all, "(0.0, 14.0)"),
    "every unreachable turret appears in an event within 60 s (" .. all .. ")")
  guard(3600, task)
  n = 0
  for _, ev in ipairs(pushed) do if has(ev.text, "couldn't reach") then n = n + 1 end end
  check(n <= 2, "nothing new to report: no further unreachable events (" .. n .. " after 2 min)")
end

do -- a combined unreachable event names at most 5 targets and counts the rest
  _G.said, approached, unreachable, pushed = nil, {}, {}, {}
  character({ packs(5), { name = "firearm-magazine", count = 20 } })
  for i = 0, 7 do
    local x, y = 14 * math.cos(i * math.pi / 4), 14 * math.sin(i * math.pi / 4)
    x, y = math.floor(x * 10 + 0.5) / 10, math.floor(y * 10 + 0.5) / 10
    unreachable[#unreachable + 1] = { x = x, y = y }
    turret(x, y)
  end
  local task = guard(3600)
  local second = pushed[2] and pushed[2].text or ""
  check(#pushed == 2 and has(second, "+2 more") and count_of(second, "couldn't reach") == 5,
    "eight unreachable turrets: the combined event names 5 and counts 2 more (" .. second .. ")")
  guard(1900, task)
  local third = pushed[3] and pushed[3].text or ""
  check(#pushed == 3 and count_of(third, "couldn't reach") == 2 and not has(third, "more"),
    "eight unreachable turrets: the 2 counted ones are named in the next window (" .. third .. ")")
  local all = ""
  for _, ev in ipairs(pushed) do all = all .. ev.text .. "\n" end
  check(count_of(all, "couldn't reach") == 8, "eight unreachable turrets: each named in exactly one event")
end

do -- a target destroyed while its report waits is not reported as unreachable
  _G.said, approached, unreachable, pushed = nil, {}, { { x = 14, y = 0 }, { x = -14, y = 0 }, { x = 0, y = 14 } }, {}
  character({ packs(5), { name = "firearm-magazine", count = 20 } })
  turret(14, 0)
  local gone = turret(-14, 0)
  turret(0, 14)
  local task = guard(600)
  gone.valid = false
  guard(1500, task)
  local all = ""
  for _, ev in ipairs(pushed) do all = all .. ev.text .. "\n" end
  check(#pushed == 2 and not has(all, "(-14.0, 0.0)") and has(all, "(0.0, 14.0)"),
    "destroyed meanwhile: dropped from the waiting report (" .. all .. ")")
end

do -- cancelling or replacing the duty reports what still waits, at once
  _G.said, approached, unreachable, pushed = nil, {}, { { x = 14, y = 0 }, { x = -14, y = 0 }, { x = 0, y = 14 } }, {}
  character({ packs(5), { name = "firearm-magazine", count = 20 } })
  turret(14, 0)
  turret(-14, 0)
  turret(0, 14)
  local task = guard(600)
  check(#pushed == 1, "before the stop: one unreachable event")
  defend.stop(task)
  local last = pushed[#pushed] and pushed[#pushed].text or ""
  check(#pushed == 2 and has(last, "(-14.0, 0.0)") and has(last, "(0.0, 14.0)"),
    "duty stopped: the waiting targets go out in one event right away (" .. last .. ")")
  local all = ""
  for _, ev in ipairs(pushed) do all = all .. ev.text .. "\n" end
  check(not has(all, "try again") and count_of(all, "I couldn't reach the gun-turret") == 3,
    "events carry no retry promise, only what happened (" .. all .. ")")
  defend.stop(task)
  check(#pushed == 2, "duty stopped again with nothing waiting: no event")
end

do -- #64: the refill comes from the main inventory; the gun's own magazines stay
  _G.said, approached, unreachable = nil, {}, {}
  character({ { name = "firearm-magazine", count = 5 } })
  local gun_ammo = inventory({ { name = "firearm-magazine", count = 10 } })
  c.get_inventory = function(i) if i == defines.inventory.character_ammo then return gun_ammo end end
  -- like LuaControl on a character: count and remove cover every inventory, main first
  c.get_item_count = function(n) return main.get_item_count(n) + gun_ammo.get_item_count(n) end
  c.remove_item = function(st)
    local got = main.remove(st.name, st.count)
    return got + gun_ammo.remove(st.name, st.count - got)
  end
  local t = turret(3, 0)
  guard(300)
  check(t.ammo == 5 and main.get_item_count("firearm-magazine") == 0
    and gun_ammo.get_item_count("firearm-magazine") == 10,
    "turret refill: 5 from the main inventory, the gun keeps its 10 (" .. t.ammo .. " in the turret)")
end

-- --------------------------------------------- acceptance tests from #87
local function biter(x, y)
  local b = entity({ name = "small-biter", type = "unit", x = x, y = y, health = 15, max = 15 })
  b.force = ef
  return b
end
local function walks_to(x, y)
  local n = 0
  for _, w in ipairs(walks) do if w.x == x and w.y == y then n = n + 1 end end
  return n
end
local function with_ammo(n)
  local inv = { { valid_for_read = n > 0, count = n } }
  c.get_inventory = function(i) if i == defines.inventory.character_ammo then return inv end end
end

do -- an unreachable enemy doesn't starve the repair; it is retried after the skip time
  _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
  _G.enemies_visible = true
  unreachable_enemies = { { x = 20, y = 0 } }
  character({ packs(5) })
  with_ammo(10)
  local b = biter(20, 0)
  local wall = entity({ name = "stone-wall", type = "wall", x = -3, y = 0, health = 50, max = 350, modifier = 2 })
  local task = guard(600)
  check(wall.health == 350, "unreachable enemy: the damaged wall still gets repaired (wall at " .. wall.health .. ")")
  check(walks_to(20, 0) == 1, "unreachable enemy: walked at once, then left out of the scan (" .. walks_to(20, 0) .. ")")
  local all = ""
  for _, ev in ipairs(pushed) do all = all .. ev.text .. "\n" end
  check(count_of(all, "I couldn't reach the small-biter at (20.0, 0.0)") == 1,
    "unreachable enemy: named once in an event (" .. all .. ")")
  check(count_of(_G.said, "1 enemy in the area can't be reached") == 1,
    "unreachable enemy: the area is not called clear, it says the enemy can't be reached (" .. tostring(_G.said) .. ")")
  check(count_of(all, "1 enemy in the area can't be reached") == 1, "unreachable enemy: the summary is an event too")

  -- after the skip time it is tried again
  guard(1800, task)
  check(walks_to(20, 0) == 2, "unreachable enemy: retried after the skip time (" .. walks_to(20, 0) .. " walks)")
  check(count_of(_G.said, "1 enemy in the area can't be reached") == 1,
    "unreachable enemy: the unchanged summary is not repeated")

  -- it comes into gun range while skipped: shot from where we stand, no walk
  b.position = { x = c.position.x + 5, y = c.position.y }
  guard(130, task)
  check(task._def.enemy == b and c.shooting_state and c.shooting_state.state == defines.shooting.shooting_enemies,
    "unreachable enemy: shot once it is in range, skip or not")

  -- it dies: its bookkeeping is pruned at the next scan
  b.valid = false
  guard(1900, task)
  local left = 0
  for k in pairs(task._def.skip or {}) do if has(tostring(k), "enemy:") then left = left + 1 end end
  for _ in pairs(task._def.warned_unreachable or {}) do left = left + 1 end
  check(left == 0, "unreachable enemy: dead enemy and expired skips are pruned (" .. left .. " left)")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

do -- several unreachable enemies: counted, the bookkeeping stays bounded
  _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
  _G.enemies_visible = true
  unreachable_enemies = {}
  character({ packs(5) })
  with_ammo(10)
  for i = 1, 3 do
    unreachable_enemies[#unreachable_enemies + 1] = { x = 20, y = i }
    biter(20, i)
  end
  local wall = entity({ name = "stone-wall", type = "wall", x = -3, y = 0, health = 50, max = 350, modifier = 2 })
  local task = guard(900)
  check(wall.health == 350, "three unreachable enemies: the wall gets repaired")
  check(has(_G.said, "3 enemies in the area can't be reached"),
    "three unreachable enemies: counted (" .. tostring(_G.said) .. ")")
  -- they all leave the area: nothing of them stays in the duty's memory
  for _, e in ipairs(world) do if e.force == ef then e.position = { x = 200, y = 0 } end end
  guard(1900, task)
  local n = 0
  for _ in pairs(task._def.skip or {}) do n = n + 1 end
  for _ in pairs(task._def.warned_unreachable or {}) do n = n + 1 end
  check(n == 0, "enemies gone from the area: skip and warning entries pruned (" .. n .. " left)")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

do -- out of personal ammo with an enemy in the area: turret service and repairs still run
  _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
  _G.enemies_visible = true
  character({ packs(5) })
  with_ammo(0)
  biter(20, 0)
  local wall = entity({ name = "stone-wall", type = "wall", x = -3, y = 0, health = 50, max = 350, modifier = 2 })
  guard(600)
  check(wall.health == 350, "no personal ammo: the enemy doesn't starve the repair (wall at " .. wall.health .. ")")
  check(count_of(_G.said, "out of personal ammo") == 1, "no personal ammo: said once (" .. tostring(_G.said) .. ")")
  _G.enemies_visible = false
end

-- --------------------------------------------- review round on #87 (PR #93)
local function events_text()
  local all = ""
  for _, ev in ipairs(pushed) do all = all .. ev.text .. "\n" end
  return all
end
-- n unreachable biters on a circle of 20 tiles, each walked at and failed;
-- the scan is forced every other tick so they fail within one event window
local function fail_biters(n, task)
  local list = {}
  for i = 1, n do
    local a = i * 2 * math.pi / n
    local x, y = math.floor(20 * math.cos(a) * 10 + 0.5) / 10, math.floor(20 * math.sin(a) * 10 + 0.5) / 10
    unreachable_enemies[#unreachable_enemies + 1] = { x = x, y = y }
    list[#list + 1] = biter(x, y)
  end
  for _ = 1, 2 * n + 4 do
    task._def.next_scan = 0
    guard(1, task)
  end
  return list
end

do -- overflow only: the 50 listed enemies die, the counted rest is still reported (rate-limited)
  _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
  _G.enemies_visible = true
  unreachable_enemies = {}
  character({})
  with_ammo(10)
  local task = guard(1)
  local list = fail_biters(54, task)
  check(count_of(events_text(), "I couldn't reach the small-biter") == 1,
    "54 unreachable enemies: only the first went out at once (" .. events_text() .. ")")
  for _, b in ipairs(list) do b.valid = false end
  local before = #pushed
  guard(100, task)
  check(#pushed == before, "overflow only: still held by the rate limit")
  guard(1900, task)
  local all = events_text()
  check(has(all, "3 more enemies"), "overflow only: the counted enemies are reported once the window opens (" .. all .. ")")
  local n = #pushed
  guard(3700, task)
  check(#pushed == n, "overflow only: reported once, not again")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

do -- overflow only at the stop of the duty: reported then
  _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
  _G.enemies_visible = true
  unreachable_enemies = {}
  character({})
  with_ammo(10)
  local task = guard(1)
  local list = fail_biters(54, task)
  for _, b in ipairs(list) do b.valid = false end
  defend.stop(task)
  check(has(pushed[#pushed] and pushed[#pushed].text, "3 more enemies"),
    "overflow only, duty stopped: the counted enemies are reported (" .. events_text() .. ")")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

do -- upkeep targets are never dropped by the enemy cap
  _G.said, approached, unreachable, pushed, walks = nil, {}, { { x = 14, y = 0 } }, {}, {}
  _G.enemies_visible = true
  unreachable_enemies = {}
  character({ packs(5), { name = "firearm-magazine", count = 20 } })
  with_ammo(10)
  local task = guard(1)
  fail_biters(54, task)
  turret(14, 0)
  guard(400, task)
  check(has(_G.said, "can't reach the gun-turret"), "enemy cap full: the unreachable turret is still tried")
  defend.stop(task)
  local last = pushed[#pushed] and pushed[#pushed].text or ""
  check(has(last, "gun-turret at (14.0, 0.0)") and has(last, "3 more enemies"),
    "enemy cap full: the turret is reported, the enemy overflow counted (" .. last .. ")")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

do -- an enemy that left the area and comes back reached is not reported stale
  _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
  _G.enemies_visible = true
  unreachable_enemies = { { x = 19, y = 0 }, { x = 0, y = 20 } }
  character({})
  with_ammo(10)
  biter(19, 0) -- fails first, its event opens the window
  local b = biter(0, 20) -- fails next, waits for the window
  local task = guard(300)
  check(walks_to(0, 20) == 1 and not has(events_text(), "(0.0, 20.0)"), "second unreachable enemy waits for the window")
  b.position = { x = 0, y = 200 } -- leaves the area
  guard(130, task)
  b.position = { x = 0, y = 5 } -- comes back within gun range: reached
  guard(130, task)
  check(task._def.enemy == b, "back within gun range: engaged")
  guard(1900, task) -- still alive, still in range, the window opens again
  check(not has(events_text(), "small-biter at (0.0, 20.0)") and not has(events_text(), "small-biter (couldn't"),
    "left and came back reached: no stale warning (" .. events_text() .. ")")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

do -- an enemy that left and comes back unreachable is named once, not twice
  _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
  _G.enemies_visible = true
  unreachable_enemies = { { x = 19, y = 0 }, { x = 0, y = 20 }, { x = 0, y = 21 } }
  character({})
  with_ammo(10)
  biter(19, 0)
  local b = biter(0, 20)
  local task = guard(300)
  b.position = { x = 0, y = 200 }
  guard(130, task)
  b.position = { x = 0, y = 21 }
  guard(1900, task) -- skip expired: walked at again, fails again
  check(walks_to(0, 21) >= 1, "came back unreachable: walked at again")
  guard(5600, task)
  check(count_of(events_text(), "small-biter at (0.0, 2") == 1,
    "came back unreachable: named in exactly one event entry (" .. events_text() .. ")")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

do -- a skipped enemy shot in range that steps out of range is let go, not walked at
  _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
  _G.enemies_visible = true
  unreachable_enemies = { { x = 20, y = 0 } }
  character({})
  with_ammo(10)
  local b = biter(20, 0)
  local task = guard(300)
  check(walks_to(20, 0) == 1, "skip test: walked at once and failed")
  b.position = { x = 13.9, y = 0 }
  guard(130, task)
  check(task._def.enemy == b and c.shooting_state.state == defines.shooting.shooting_enemies,
    "skipped enemy within gun range: shot")
  b.position = { x = 14.1, y = 0 }
  guard(2, task)
  check(walks_to(14.1, 0) == 0, "skipped enemy stepped out of range: no walk (" .. walks_to(14.1, 0) .. ")")
  check(task._def.enemy == nil and c.shooting_state.state == defines.shooting.not_shooting,
    "skipped enemy stepped out of range: let go")
  check(task._def.kills == 0, "skipped enemy let go: not counted as a kill (" .. task._def.kills .. ")")
  b.position = { x = 13, y = 0 }
  guard(130, task)
  check(task._def.enemy == b and c.shooting_state.state == defines.shooting.shooting_enemies,
    "skipped enemy back within range: shot again")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

do -- the warning names no position the character can't see at that moment
  _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
  _G.enemies_visible = true
  unreachable_enemies = { { x = 20, y = 0 } }
  character({})
  with_ammo(10)
  local b = biter(20, 0)
  local task = guard(1) -- scan: picked while visible
  check(task._def.enemy == b, "out-of-sight test: enemy picked")
  b.hidden = true -- out of sight before the walk fails
  guard(1, task)
  local all = events_text()
  check(has(all, "I couldn't reach the small-biter") and not has(all, "(20.0, 0.0)"),
    "unreachable enemy out of sight: named without its position (" .. all .. ")")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

-- --------------------------------------------- second review round on #87 (PR #93)
do -- the walker's failure is named by a short fixed reason, never its raw text
  local cases = {
    { why = "the pathfinder stayed busy — (20.0, 0.0) is 20 tiles away", want = "pathfinder busy" },
    { why = "the pathfinder didn't answer — (20.0, 0.0) is 20 tiles away", want = "timed out" },
    { why = "gave up after walking 30 s, at (5.0, 0.0), still 15.0 tiles from the target", want = "timed out" },
    { why = "got stuck at (5.0, 0.0), still 15.0 tiles from the target (not moving)", want = "blocked" },
    { why = "the pathfinder's path didn't lead to the goal — (20.0, 0.0)", want = "no path" },
    { why = nil, want = "no path" },
    { why = "something new (20.0, 0.0)", want = "walk failed" },
    -- the walk's bound after holds by the step-out guard (#108)
    { why = "kept stepping out of fire or acid: the walk started over 9 times since it last got closer, and none of these starts was at least 0.5 tiles closer to its goal than its closest earlier start", want = "kept stepping out of fire or acid" },
    { why = "kept stepping out of fire or acid: the walk started over 9 times, each time before it had set off toward its goal", want = "kept stepping out of fire or acid" },
  }
  for _, case in ipairs(cases) do
    _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
    _G.enemies_visible = true
    unreachable_enemies = { { x = 20, y = 0, why = case.why } }
    character({})
    with_ammo(10)
    local b = biter(20, 0)
    local task = guard(1)
    b.hidden = true -- out of sight when the walk fails: no position anywhere
    guard(1, task)
    local all = events_text()
    check(has(all, "I couldn't reach the small-biter (" .. case.want .. ")") and not has(all, "20.0"),
      "walker reason '" .. tostring(case.why) .. "': named as '" .. case.want .. "' (" .. all .. ")")
    _G.enemies_visible = false
    unreachable_enemies = {}
  end
end

do -- the upkeep path maps the approach's failure the same way
  _G.said, approached, unreachable, pushed = nil, {}, {
    { x = 14, y = 0, why = "got stuck at (9.0, 0.0), still 5.0 tiles from the target (not moving)" } }, {}
  character({ packs(5), { name = "firearm-magazine", count = 20 } })
  turret(14, 0)
  local task = guard(300)
  defend.stop(task)
  local all = events_text()
  check(has(all, "I couldn't reach the gun-turret at (14.0, 0.0) (blocked)") and not has(all, "9.0"),
    "unreachable turret: event names the mapped reason (" .. all .. ")")
  check(has(_G.said, "(blocked)") and not has(_G.said, "9.0"),
    "unreachable turret: chat names the mapped reason (" .. tostring(_G.said) .. ")")
end

do -- legacy state from the previous mod: a `true` marker keeps its waiting warning
  _G.said, approached, unreachable, pushed = nil, {}, {}, {}
  character({})
  local t = turret(14, 0, nil, 50)
  local task = { radius = 16, center = { x = 0, y = 0 } }
  defend.start(task)
  task._def.warned_unreachable = { [t.unit_number] = true }
  task._def.unreachable_pending = { { key = t.unit_number, entity = t,
    text = "I couldn't reach the gun-turret at (14.0, 0.0) (no path)" } }
  task._def.unreachable_event_until = game.tick + 600
  guard(700, task)
  check(has(events_text(), "I couldn't reach the gun-turret at (14.0, 0.0)"),
    "legacy marker: the owed warning still goes out (" .. events_text() .. ")")
end

-- --------------------------------------------- third review round on #87 (PR #93)
-- an enemy queued while the window is closed, then gone from the area before
-- any scan: the window opening (busy servicing, no scan) or the stop emits nothing
local function queue_then_leave()
  _G.said, approached, unreachable, pushed, walks = nil, {}, {}, {}, {}
  _G.enemies_visible = true
  unreachable_enemies = { { x = 19, y = 0 }, { x = 0, y = 20 } }
  character({ packs(5) })
  with_ammo(10)
  biter(19, 0) -- fails first, its event closes the window
  local b = biter(0, 20) -- fails next, waits for the window
  local task = guard(300)
  check(walks_to(0, 20) == 1 and not has(events_text(), "small-biter at (0.0, 20.0)"),
    "left-area test: the second enemy waits for the window")
  b.position = { x = 0, y = 200 } -- out of the defended area
  return task, b
end

do -- the window opens while the duty is engaged: the gone enemy is not emitted
  local task = queue_then_leave()
  -- an enemy within gun range keeps the duty engaged (no scan, no prune)
  -- when the window opens
  local near = biter(5, 0)
  task._def.enemy = near
  guard(1800, task)
  check(task._def.enemy == near, "left-area test: still engaged when the window opened")
  check(not has(events_text(), "(0.0, 20.0)") and not has(events_text(), "(0.0, 200.0)"),
    "left the area, window opens without a scan: nothing emitted (" .. events_text() .. ")")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

do -- the duty stops: the gone enemy is not emitted
  local task = queue_then_leave()
  defend.stop(task)
  check(not has(events_text(), "(0.0, 20.0)") and not has(events_text(), "(0.0, 200.0)"),
    "left the area, duty stopped: nothing emitted (" .. events_text() .. ")")
  _G.enemies_visible = false
  unreachable_enemies = {}
end

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
else
  print("all defend service tests passed")
  os.exit(0)
end
