-- Offline tests for #64: items a character hands out come from its main
-- inventory only. LuaControl.get_item_count/remove_item on a character cover
-- every inventory (verified live on 2.1: the count includes the gun's ammo
-- slot, and remove_item empties the main inventory first, then the ammo
-- slot), so a whole-character count let keep_fueled hand out the trash
-- slots' coal and build_plan load a placed turret from the character's own
-- gun. The character stub below counts and removes the same way.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end
local function has(s, sub) return type(s) == "string" and string.find(s, sub, 1, true) ~= nil end

_G.storage = {}
_G.game = { tick = 0 }
_G.defines = { inventory = { character_main = 1, character_guns = 2, character_ammo = 3, character_armor = 5,
  character_trash = 8 } }
_G.prototypes = { item = {
  coal = { name = "coal", type = "item", fuel_value = 4e6, fuel_category = "chemical" },
  ["firearm-magazine"] = { name = "firearm-magazine", type = "ammo" },
  ["gun-turret"] = { name = "gun-turret", type = "item" },
}, quality = { normal = {} } }

-- A slot inventory (items.move walks it stack by stack). `accepts` filters
-- by item name, `cap` limits how many it takes in total (a full destination).
local function inventory(accepts, cap)
  local slots = {}
  local inv = {}
  setmetatable(inv, { __index = function(_, k) if type(k) == "number" then return slots[k] end end,
    __len = function() return #slots end })
  local function total()
    local t = 0
    for _, s in ipairs(slots) do if s.valid_for_read then t = t + s.count end end
    return t
  end
  function inv.insert(st)
    if accepts and not accepts(st.name) then return 0 end
    local n = st.count or 1
    if cap then n = math.max(0, math.min(n, cap - total())) end
    if n == 0 then return 0 end
    for _, s in ipairs(slots) do
      if s.valid_for_read and s.name == st.name then s.count = s.count + n; return n end
    end
    local s = { valid_for_read = true, name = st.name, count = n, quality = "normal" }
    s.clear = function() s.valid_for_read, s.name, s.count = false, nil, nil end
    slots[#slots + 1] = s
    return n
  end
  function inv.remove(st)
    local left = st.count or 1
    for _, s in ipairs(slots) do
      if left > 0 and s.valid_for_read and s.name == st.name then
        local take = math.min(left, s.count)
        s.count = s.count - take
        left = left - take
        if s.count == 0 then s.clear() end
      end
    end
    return (st.count or 1) - left
  end
  function inv.get_item_count(x)
    if x == nil then return total() end
    if type(x) == "table" then x = x.name end
    local t = 0
    for _, s in ipairs(slots) do if s.valid_for_read and s.name == x then t = t + s.count end end
    return t
  end
  function inv.get_contents()
    local out = {}
    for _, s in ipairs(slots) do
      if s.valid_for_read then out[#out + 1] = { name = s.name, count = s.count, quality = "normal" } end
    end
    return out
  end
  return inv
end

local main, ammo, trash, c
local function character()
  main = inventory()
  ammo = inventory(function(n) return n == "firearm-magazine" end)
  trash = inventory()
  local order = { main, ammo, trash }
  local by_index = { [1] = main, [3] = ammo, [8] = trash }
  c = { valid = true, name = "character", type = "character", force = {}, position = { x = 0, y = 0 },
    reach_distance = 10, surface = {} }
  c.get_main_inventory = function() return main end
  c.get_inventory = function(i) return by_index[i] end
  c.get_item_count = function(x)
    local t = 0
    for _, inv in ipairs(order) do t = t + inv.get_item_count(x) end
    return t
  end
  c.remove_item = function(st)
    local got = 0
    for _, inv in ipairs(order) do
      if got >= (st.count or 1) then break end
      got = got + inv.remove({ name = st.name, count = (st.count or 1) - got })
    end
    return got
  end
end

package.loaded["scripts.companion"] = {
  require_companion = function() return c end,
  get = function() return c end,
}
local target_entity -- what insert_items finds at its target
package.loaded["scripts.actions.approach"] = {
  ensure = function() return "ok" end,
  find_entity_near = function() return target_entity end,
}
package.loaded["scripts.vision"] = { filter_known = function(list) return list end }
package.loaded["scripts.chat"] = { say = function() end }
local pushed = {}
package.loaded["scripts.events"] = { push = function(kind, text) pushed[#pushed + 1] = text end }

-- keep_fueled: tops up from the main inventory only, never from the trash
do
  character()
  main.insert({ name = "coal", count = 2 })
  trash.insert({ name = "coal", count = 7 })
  local fuel = inventory()
  local drill = { valid = true, name = "burner-mining-drill", type = "mining-drill", position = { x = 2, y = 0 },
    burner = { inventory = fuel, fuel_categories = { chemical = true } } }
  c.surface.find_entities_filtered = function() return { drill } end
  local refuel = require("scripts.actions.refuel")
  local task = { radius = 10 }
  refuel.start(task)
  refuel.tick(task) -- scan: the drill is empty
  refuel.tick(task) -- serve it
  check(fuel.get_item_count("coal") == 2 and trash.get_item_count("coal") == 7,
    "keep_fueled: 2 coal from the main inventory, the trash keeps its 7 (fuelled "
    .. fuel.get_item_count("coal") .. ", trash " .. trash.get_item_count("coal") .. ")")
end

-- build_plan: items for a placed turret come from the main inventory only
do
  character()
  main.insert({ name = "firearm-magazine", count = 20 })
  ammo.insert({ name = "firearm-magazine", count = 10 })
  local tinv = inventory()
  local turret = { valid = true, name = "gun-turret", insert = tinv.insert }
  local build_plan = require("scripts.actions.build_plan")
  local problems = build_plan.insert_items(c, turret, { { name = "firearm-magazine", count = 30 } })
  check(tinv.get_item_count("firearm-magazine") == 20 and ammo.get_item_count("firearm-magazine") == 10,
    "build_plan: the turret gets the 20 from the main inventory, the gun keeps its 10 (turret "
    .. tinv.get_item_count("firearm-magazine") .. ")")
  check(#problems == 1 and has(problems[1], "only inserted 20 of 30 firearm-magazine")
    and has(problems[1], "10 more are in my ammo slots and are not handed out"),
    "build_plan: the shortfall says why (" .. tostring(problems[1]) .. ")")

  -- none in the main inventory: nothing taken, and it says where they are
  character()
  ammo.insert({ name = "firearm-magazine", count = 10 })
  tinv = inventory()
  turret.insert = tinv.insert
  problems = build_plan.insert_items(c, turret, { { name = "firearm-magazine", count = 5 } })
  check(tinv.get_item_count("firearm-magazine") == 0 and ammo.get_item_count("firearm-magazine") == 10
    and #problems == 1 and has(problems[1], "I have no firearm-magazine in my main inventory")
    and has(problems[1], "10 more are in my ammo slots"),
    "build_plan: the gun's magazines are not handed out (" .. tostring(problems[1]) .. ")")
end

-- Both limits at once (CodeRabbit on #92): 20 in the main inventory, 10 in
-- the ammo slots, 30 asked for, the destination takes 5. The reply names the
-- full destination and the main-inventory shortfall with the kept items.
local function armed(main_n, ammo_n)
  character()
  if main_n > 0 then main.insert({ name = "firearm-magazine", count = main_n }) end
  if ammo_n > 0 then ammo.insert({ name = "firearm-magazine", count = ammo_n }) end
end
local function turret_taking(cap)
  local tinv = inventory(nil, cap)
  return { valid = true, name = "gun-turret", type = "ammo-turret", position = { x = 1, y = 0 }, insert = tinv.insert,
    _inv = tinv }, tinv
end

local transfer = require("scripts.actions.transfer")
local function insert_job(n)
  local task = { target = { x = 1, y = 0 }, items = { ["firearm-magazine"] = n } }
  transfer.insert.start(task)
  return transfer.insert.tick(task)
end

do
  armed(20, 10)
  local tinv
  target_entity, tinv = turret_taking(5)
  local r = insert_job(30)
  check(r.status == "done" and tinv.get_item_count("firearm-magazine") == 5
    and has(r.detail, "5 of 30 firearm-magazine") and has(r.detail, "the gun-turret wouldn't take more")
    and has(r.detail, "I only had 20") and has(r.detail, "10 more are in my ammo slots"),
    "insert_items: a full destination and the shortfall are both named (" .. tostring(r.detail) .. ")")

  armed(20, 10)
  target_entity, tinv = turret_taking(0)
  r = insert_job(30)
  check(r.status == "failed" and has(r.detail, "the gun-turret wouldn't accept firearm-magazine")
    and has(r.detail, "I only had 20") and has(r.detail, "10 more are in my ammo slots")
    and ammo.get_item_count("firearm-magazine") == 10 and main.get_item_count("firearm-magazine") == 20,
    "insert_items: nothing accepted still names the shortfall (" .. tostring(r.detail) .. ")")

  -- an entity without a readable name: no "the  wouldn't"
  armed(20, 0)
  target_entity, tinv = turret_taking(5)
  target_entity.name = ""
  r = insert_job(30)
  check(not has(r.detail, "the  ") and has(r.detail, "wouldn't take more"),
    "insert_items: an empty entity name leaves no gap (" .. tostring(r.detail) .. ")")
end

do
  local build_plan = require("scripts.actions.build_plan")
  armed(20, 10)
  local turret, tinv = turret_taking(5)
  local problems = build_plan.insert_items(c, turret, { { name = "firearm-magazine", count = 30 } })
  check(#problems == 1 and has(problems[1], "the gun-turret only took 5 of 30 firearm-magazine")
    and has(problems[1], "I only had 20") and has(problems[1], "10 more are in my ammo slots"),
    "build_plan: 'only took' names the shortfall too (" .. tostring(problems[1]) .. ")")

  armed(20, 10)
  turret, tinv = turret_taking(0)
  problems = build_plan.insert_items(c, turret, { { name = "firearm-magazine", count = 30 } })
  check(#problems == 1 and has(problems[1], "the gun-turret wouldn't accept firearm-magazine")
    and has(problems[1], "I only had 20") and has(problems[1], "10 more are in my ammo slots"),
    "build_plan: 'wouldn't accept' names the shortfall too (" .. tostring(problems[1]) .. ")")
end

local service = require("scripts.actions.vehicle_service")
local function car_with_room(fuel_cap, ammo_cap)
  local fuel = inventory(nil, fuel_cap)
  local cammo = inventory(nil, ammo_cap)
  return { valid = true, name = "car", get_fuel_inventory = function() return fuel end,
    get_inventory = function() return cammo end, _fuel = fuel, _ammo = cammo }
end

do
  armed(20, 10)
  local car = car_with_room(nil, 5)
  local sv = {}
  local err = service.load_items(c, car, { ammo = { ["firearm-magazine"] = 30 } }, sv)
  check(err == nil and car._ammo.get_item_count("firearm-magazine") == 5
    and has(sv.loaded, "ammo 5 firearm-magazine (no fitting slot/room; I only had 20; 10 more are in my ammo slots"),
    "service_vehicle: no room and the shortfall are both named (" .. tostring(sv.loaded) .. ")")
end

-- An unreadable main inventory is not an empty one (CODING_STANDARDS 2):
-- count_main says so, and every hand-out refuses or holds with that reason.
local items = require("scripts.items")
local function unreadable()
  main.get_item_count = function() error("inventory not readable") end
end

do
  character()
  check(items.count_main(c, "coal") == 0, "count_main: an empty main inventory counts 0")
  unreadable()
  local n, why = items.count_main(c, "coal")
  check(n == nil and has(why, "can't read my main inventory"),
    "count_main: a count that raises gives nil and the reason (" .. tostring(n) .. ", " .. tostring(why) .. ")")
  c.get_main_inventory = function() error("no character") end
  n, why = items.count_main(c, "coal")
  check(n == nil and has(why, "can't read my main inventory"), "count_main: no main inventory gives nil and the reason")
end

do
  armed(20, 10)
  unreadable()
  local turret, tinv = turret_taking(nil)
  local build_plan = require("scripts.actions.build_plan")
  local problems = build_plan.insert_items(c, turret, { { name = "firearm-magazine", count = 5 } })
  check(tinv.get_item_count("firearm-magazine") == 0 and #problems == 1
    and has(problems[1], "can't read my main inventory") and not has(problems[1], "I have no"),
    "build_plan: an unreadable count inserts nothing and says why (" .. tostring(problems[1]) .. ")")

  armed(20, 10)
  unreadable()
  target_entity, tinv = turret_taking(nil)
  local r = insert_job(5)
  check(r.status == "failed" and has(r.detail, "can't read my main inventory") and not has(r.detail, "I have no")
    and tinv.get_item_count("firearm-magazine") == 0,
    "insert_items: an unreadable count refuses with the reason (" .. tostring(r.detail) .. ")")

  armed(20, 10)
  unreadable()
  local ok, err = pcall(service.start, { ammo = { ["firearm-magazine"] = 5 } })
  check(not ok and has(tostring(err), "can't read my main inventory") and not has(tostring(err), "I carry 0"),
    "service_vehicle: start refuses an unreadable count (" .. tostring(err) .. ")")

  armed(20, 10)
  unreadable()
  local car = car_with_room(nil, nil)
  local sv = {}
  err = service.load_items(c, car, { ammo = { ["firearm-magazine"] = 5 } }, sv)
  check(has(err, "can't read my main inventory") and car._ammo.get_item_count("firearm-magazine") == 0,
    "service_vehicle: loading ammo refuses an unreadable count (" .. tostring(err) .. ")")
  character()
  main.insert({ name = "coal", count = 5 })
  unreadable()
  sv = {}
  err = service.load_items(c, car, { fuel = { coal = 5 } }, sv)
  check(has(err, "can't read my main inventory") and car._fuel.get_item_count("coal") == 0,
    "service_vehicle: loading fuel refuses an unreadable count (" .. tostring(err) .. ")")
end

do
  character()
  main.insert({ name = "coal", count = 2 })
  unreadable()
  local fuel = inventory()
  local drill = { valid = true, name = "burner-mining-drill", type = "mining-drill", position = { x = 2, y = 0 },
    burner = { inventory = fuel, fuel_categories = { chemical = true } } }
  c.surface.find_entities_filtered = function() return { drill } end
  local refuel = require("scripts.actions.refuel")
  local task = { radius = 10 }
  pushed = {}
  refuel.start(task)
  local r1 = refuel.tick(task)
  local r2 = refuel.tick(task)
  local warned = false
  for _, t in ipairs(pushed) do if has(t, "can't read my main inventory") then warned = true end end
  check(r1 == nil and r2 == nil and fuel.get_item_count("coal") == 0 and warned,
    "keep_fueled: an unreadable count holds and says why (" .. tostring(pushed[1]) .. ")")
end

-- keep_fueled: listing the main inventory to pick a fuel can fail too; that
-- holds and warns once like a failed count, it does not end the duty
do
  character()
  main.insert({ name = "coal", count = 2 })
  main.get_contents = function() error("inventory not readable") end
  local fuel = inventory()
  local drill = { valid = true, name = "burner-mining-drill", type = "mining-drill", position = { x = 2, y = 0 },
    burner = { inventory = fuel, fuel_categories = { chemical = true } } }
  c.surface.find_entities_filtered = function() return { drill } end
  local refuel = require("scripts.actions.refuel")
  local task = { radius = 10 }
  pushed = {}
  refuel.start(task)
  local results, errors = {}, {}
  for i = 1, 4 do
    game.tick = game.tick + 1000
    local ok, r = pcall(refuel.tick, task)
    if not ok then errors[#errors + 1] = tostring(r) end
    results[#results + 1] = r
  end
  local warned = 0
  for _, t in ipairs(pushed) do if has(t, "can't read my main inventory") then warned = warned + 1 end end
  local still_running = #errors == 0
  for _, r in ipairs(results) do if r ~= nil then still_running = false end end
  check(still_running and warned == 1 and fuel.get_item_count("coal") == 0,
    "keep_fueled: an unreadable inventory listing holds and warns once (errors " .. tostring(errors[1])
    .. ", warnings " .. warned .. ")")
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
