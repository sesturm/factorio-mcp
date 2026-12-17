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
} }

-- A plain inventory: one entry per item (name -> count) is enough here.
local function inventory(accepts)
  local inv = { items = {} }
  function inv.insert(st)
    if accepts and not accepts(st.name) then return 0 end
    local n = st.count or 1
    inv.items[st.name] = (inv.items[st.name] or 0) + n
    return n
  end
  function inv.remove(st)
    local n = math.min(st.count or 1, inv.items[st.name] or 0)
    inv.items[st.name] = (inv.items[st.name] or 0) - n
    return n
  end
  function inv.get_item_count(x)
    if x == nil then
      local t = 0
      for _, n in pairs(inv.items) do t = t + n end
      return t
    end
    if type(x) == "table" then x = x.name end
    return inv.items[x] or 0
  end
  function inv.get_contents()
    local out = {}
    for name, n in pairs(inv.items) do
      if n > 0 then out[#out + 1] = { name = name, count = n, quality = "normal" } end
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
package.loaded["scripts.actions.approach"] = { ensure = function() return "ok" end }
package.loaded["scripts.vision"] = { filter_known = function(list) return list end }
package.loaded["scripts.chat"] = { say = function() end }
package.loaded["scripts.events"] = { push = function() end }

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

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
