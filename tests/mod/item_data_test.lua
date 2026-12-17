-- Offline tests for WERKZEUG-TODO 33: moving items keeps their data. An
-- armor's equipment grid, a magazine's remaining rounds and an item's quality
-- live on the LuaItemStack; insert(spec) makes a fresh item and remove(spec)
-- destroys the original. TimTrooper took his modular armor out of his corpse
-- with extract_items and equipped it — the grid (2 shields, 2 batteries, 13
-- solar panels) was empty afterwards. The stubs below behave like the game
-- there: inserting a LuaItemStack copies its data (verified live on 2.1),
-- inserting a spec creates a blank item.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

local STACK = { ["modular-armor"] = 1, ["heavy-armor"] = 1, ["firearm-magazine"] = 200, coal = 50,
  pistol = 5, ["submachine-gun"] = 5 }
local TYPE = { ["modular-armor"] = "armor", ["heavy-armor"] = "armor", ["firearm-magazine"] = "ammo",
  coal = "item", pistol = "gun", ["submachine-gun"] = "gun" }
local MAG = 10

_G.prototypes = { item = {}, quality = { normal = {}, rare = {} } }
for name, size in pairs(STACK) do prototypes.item[name] = { name = name, type = TYPE[name], stack_size = size } end
_G.defines = { inventory = { chest = 1, character_main = 1, character_guns = 2, character_ammo = 3,
  character_armor = 5, character_trash = 8, character_corpse = 1, turret_ammo = 1 } }
package.loaded["scripts.actions.walk"] = {}
package.loaded["scripts.placement"] = {}
package.loaded["scripts.vision"] = { require_known = function() end, is_known = function() return true end }

local function qn(q)
  if type(q) == "table" then q = q.name end
  return q or "normal"
end

local function copy_grid(g)
  if not g then return nil end
  local out = { equipment = {} }
  for i, e in ipairs(g.equipment) do out.equipment[i] = e end
  return out
end

-- LuaItemStack.quality is a LuaQualityPrototype object, not a string (in the
-- game it is userdata; a type(q) == "table" check missed it and no stack
-- matched on the live server). The stubs hand out objects, too.
local QUALITY = {
  normal = { name = "normal", object_name = "LuaQualityPrototype" },
  rare = { name = "rare", object_name = "LuaQualityPrototype" },
}

-- A LuaItemStack-like slot. `grid` and `ammo` are the item data.
local function new_stack(accepts)
  local st = { valid_for_read = false }
  local function fill(name, count, quality, grid, ammo)
    quality = QUALITY[qn(quality)]
    st.valid_for_read, st.name, st.count, st.quality, st.grid, st.ammo = true, name, count, quality, grid, ammo
  end
  local function snap()
    if not st.valid_for_read then return nil end
    return { st.name, st.count, st.quality, st.grid, st.ammo }
  end
  st._fill = fill
  st._snap = snap
  function st.clear()
    st.valid_for_read, st.name, st.count, st.quality, st.grid, st.ammo = false, nil, nil, nil, nil, nil
  end
  function st.swap_stack(o)
    local a, b = snap(), o._snap()
    if b and accepts and not accepts(b[1]) then return false end
    if a and o._accepts and not o._accepts(a[1]) then return false end
    if b then fill(table.unpack(b)) else st.clear() end
    if a then o._fill(table.unpack(a)) else o.clear() end
    return true
  end
  function st.transfer_stack(o)
    if not o.valid_for_read then return false end
    if accepts and not accepts(o.name) then return false end
    if not st.valid_for_read then
      fill(o.name, o.count, o.quality, o.grid, o.ammo)
      o.clear()
      return true
    end
    if st.name ~= o.name or qn(st.quality) ~= qn(o.quality) or st.grid then return false end
    local n = math.min(STACK[st.name] - st.count, o.count)
    st.count = st.count + n
    if n >= o.count then o.clear() return true end
    o.count = o.count - n
    return false
  end
  function st.set_stack(x)
    if not x then st.clear() return true end
    if accepts and not accepts(x.name) then return false end
    if type(x.clear) == "function" then fill(x.name, x.count, x.quality, copy_grid(x.grid), x.ammo)
    else fill(x.name, x.count or 1, x.quality, TYPE[x.name] == "armor" and { equipment = {} } or nil,
      TYPE[x.name] == "ammo" and MAG or nil) end
    return true
  end
  st._accepts = accepts
  return st
end

local function new_inventory(n, accepts)
  local inv = {}
  for i = 1, n do inv[i] = new_stack(accepts) end
  function inv.insert(x)
    local is_stack = type(x.clear) == "function"
    local name, count, quality = x.name, x.count or 1, qn(x.quality)
    if accepts and not accepts(name) then return 0 end
    local left = count
    local fresh_grid = TYPE[name] == "armor" and { equipment = {} } or nil
    -- merge into stacks of the same item first (items without a grid)
    if not fresh_grid then
      for i = 1, n do
        local s = inv[i]
        if left > 0 and s.valid_for_read and s.name == name and qn(s.quality) == quality then
          local k = math.min(STACK[name] - s.count, left)
          s.count = s.count + k
          left = left - k
        end
      end
    end
    for i = 1, n do
      local s = inv[i]
      if left > 0 and not s.valid_for_read then
        local k = math.min(STACK[name], left)
        local grid = is_stack and copy_grid(x.grid) or copy_grid(fresh_grid)
        local ammo = TYPE[name] == "ammo" and ((is_stack and x.ammo) or MAG) or nil
        s._fill(name, k, x.quality, grid, ammo)
        left = left - k
      end
    end
    return count - left
  end
  function inv.remove(spec)
    local name, count, quality = spec.name, spec.count or 1, qn(spec.quality)
    local got = 0
    for i = 1, n do
      local s = inv[i]
      if got < count and s.valid_for_read and s.name == name and qn(s.quality) == quality then
        local k = math.min(s.count, count - got)
        if k >= s.count then s.clear() else s.count = s.count - k end
        got = got + k
      end
    end
    return got
  end
  function inv.get_item_count(x)
    local name, quality = x, nil
    if type(x) == "table" then name, quality = x.name, qn(x.quality) end
    local c = 0
    for i = 1, n do
      local s = inv[i]
      if s.valid_for_read and s.name == name and (quality == nil or qn(s.quality) == quality) then c = c + s.count end
    end
    return c
  end
  function inv.get_contents()
    local out = {}
    for i = 1, n do
      local s = inv[i]
      if s.valid_for_read then out[#out + 1] = { name = s.name, count = s.count, quality = qn(s.quality) } end
    end
    return out
  end
  return inv
end

local function full_grid()
  local g = { equipment = {} }
  for _ = 1, 2 do g.equipment[#g.equipment + 1] = "energy-shield-equipment" end
  for _ = 1, 2 do g.equipment[#g.equipment + 1] = "battery-equipment" end
  for _ = 1, 13 do g.equipment[#g.equipment + 1] = "solar-panel-equipment" end
  return g
end

local function container(name, type_, inv, pos)
  local e = {
    valid = true, name = name, type = type_, position = pos,
    bounding_box = { left_top = { x = pos.x - 0.5, y = pos.y - 0.5 }, right_bottom = { x = pos.x + 0.5, y = pos.y + 0.5 } },
    get_max_inventory_index = function() return 1 end,
    get_inventory = function(i) return i == 1 and inv or nil end,
    insert = inv.insert,
    remove_item = inv.remove,
    get_item_count = inv.get_item_count,
  }
  return e
end

-- the character: main inventory plus gun/ammo/armor slots
local main, guns, ammo, armor, trash
local character
local entities = {}
local function reset_character()
  main = new_inventory(10)
  guns = new_inventory(3, function(n) return TYPE[n] == "gun" end)
  ammo = new_inventory(3, function(n) return TYPE[n] == "ammo" end)
  armor = new_inventory(1, function(n) return TYPE[n] == "armor" end)
  trash = new_inventory(2)
  local invs = { [1] = main, [2] = guns, [3] = ammo, [5] = armor, [8] = trash }
  character = {
    valid = true, position = { x = 0, y = 0 }, reach_distance = 10, selected_gun_index = 1,
    surface = { find_entities_filtered = function(f)
      if f.type == "item-entity" then return {} end
      return entities
    end },
    get_main_inventory = function() return main end,
    get_inventory = function(i) return invs[i] end,
    insert = function(spec) return main.insert(spec) end,
    -- like LuaControl on a character: count and remove cover every
    -- inventory (main first, then guns, ammo, armor, trash)
    remove_item = function(spec)
      local got = 0
      for _, inv in ipairs({ main, guns, ammo, armor, trash }) do
        if got >= (spec.count or 1) then break end
        got = got + inv.remove({ name = spec.name, quality = spec.quality, count = (spec.count or 1) - got })
      end
      return got
    end,
    get_item_count = function(x)
      local n = 0
      for _, inv in ipairs({ main, guns, ammo, armor, trash }) do n = n + inv.get_item_count(x) end
      return n
    end,
  }
end
reset_character()

package.loaded["scripts.companion"] = {
  require_companion = function() return character end,
  get = function() return character end,
}

local items = require("scripts.items")
local transfer = require("scripts.actions.transfer")
local equipment = require("scripts.equipment")

local function run(kind, target, spec)
  local task = { type = kind, target = target }
  for k, v in pairs(spec) do task[k] = v end
  transfer[kind].start(task)
  return transfer[kind].tick(task)
end

local function find(inv, name)
  for i = 1, #inv do
    if inv[i].valid_for_read and inv[i].name == name then return inv[i] end
  end
end

local function grid_n(st) return st and st.grid and #st.grid.equipment or -1 end

-- extract from a corpse keeps the grid (Tim's case)
do
  reset_character()
  local cinv = new_inventory(8)
  cinv[3]._fill("modular-armor", 1, "normal", full_grid())
  cinv[1]._fill("coal", 20, "normal")
  entities = { container("character-corpse", "character-corpse", cinv, { x = 3.5, y = 0.5 }) }
  local r = run("extract", { x = 3.5, y = 0.5 }, { items = { ["modular-armor"] = 1 } })
  check(r.status == "done" and r.detail == "took 1 modular-armor from the character-corpse",
    "corpse extract: done (" .. tostring(r.detail) .. ")")
  check(grid_n(find(main, "modular-armor")) == 17, "corpse extract: the armor keeps its 17 grid pieces")
  check(cinv.get_item_count("modular-armor") == 0 and cinv.get_item_count("coal") == 20,
    "corpse extract: only the armor left the corpse")

  -- equip it: the grid comes along into the armor slot
  equipment.equip({ armor = "modular-armor" })
  check(grid_n(armor[1]) == 17, "equip: the worn armor keeps its grid")
  check(main.get_item_count("modular-armor") == 0, "equip: the armor left the main inventory")
end

-- all=true from a corpse keeps the grid too
do
  reset_character()
  local cinv = new_inventory(8)
  cinv[2]._fill("modular-armor", 1, "normal", full_grid())
  cinv[4]._fill("coal", 20, "normal")
  entities = { container("character-corpse", "character-corpse", cinv, { x = 3.5, y = 0.5 }) }
  local r = run("extract", { x = 3.5, y = 0.5 }, { all = true })
  check(r.status == "done", "corpse all=true: done (" .. tostring(r.detail) .. ")")
  check(grid_n(find(main, "modular-armor")) == 17, "corpse all=true: the armor keeps its grid")
  check(main.get_item_count("coal") == 20 and #cinv.get_contents() == 0, "corpse all=true: the corpse is empty")
end

-- chest round trip: insert (and stash, which is an insert job) then extract
do
  reset_character()
  main[4]._fill("modular-armor", 1, "normal", full_grid())
  main[5]._fill("coal", 30, "normal")
  local chest_inv = new_inventory(16)
  entities = { container("steel-chest", "container", chest_inv, { x = 2.5, y = 2.5 }) }
  local r = run("insert", { x = 2.5, y = 2.5 }, { items = { ["modular-armor"] = 1, coal = 30 } })
  check(r.status == "done", "chest insert: done (" .. tostring(r.detail) .. ")")
  check(grid_n(find(chest_inv, "modular-armor")) == 17, "chest insert: the armor keeps its grid in the chest")
  check(main.get_item_count("modular-armor") == 0 and main.get_item_count("coal") == 0,
    "chest insert: both left the character")
  r = run("extract", { x = 2.5, y = 2.5 }, { items = { ["modular-armor"] = 1 } })
  check(r.status == "done" and grid_n(find(main, "modular-armor")) == 17,
    "chest extract: the armor comes back with its grid")
end

-- a full pocket: nothing is lost or re-created, the armor stays in the corpse
do
  reset_character()
  for i = 1, #main do main[i]._fill("coal", 50, "normal") end
  local cinv = new_inventory(8)
  cinv[1]._fill("modular-armor", 1, "normal", full_grid())
  entities = { container("character-corpse", "character-corpse", cinv, { x = 3.5, y = 0.5 }) }
  local r = run("extract", { x = 3.5, y = 0.5 }, { items = { ["modular-armor"] = 1 } })
  check(r.status == "failed" and r.detail:find("my inventory is full", 1, true) ~= nil,
    "full pocket: reported (" .. tostring(r.detail) .. ")")
  check(grid_n(cinv[1]) == 17, "full pocket: the armor stays in the corpse with its grid")
end

-- partial counts from a stack still work (plain items)
do
  reset_character()
  local chest_inv = new_inventory(4)
  chest_inv[1]._fill("coal", 40, "normal")
  entities = { container("steel-chest", "container", chest_inv, { x = 2.5, y = 2.5 }) }
  local r = run("extract", { x = 2.5, y = 2.5 }, { items = { coal = 15 } })
  check(r.status == "done" and main.get_item_count("coal") == 15 and chest_inv.get_item_count("coal") == 25,
    "partial extract: 15 of 40 coal")
end

-- quality survives a move
do
  reset_character()
  main[1]._fill("modular-armor", 1, "rare", full_grid())
  local chest_inv = new_inventory(4)
  entities = { container("steel-chest", "container", chest_inv, { x = 2.5, y = 2.5 }) }
  local r = run("insert", { x = 2.5, y = 2.5 }, { items = { ["modular-armor@rare"] = 1 } })
  check(r.status == "done" and qn(chest_inv[1].quality) == "rare" and grid_n(chest_inv[1]) == 17,
    "quality insert: rare armor stays rare and keeps its grid")
end

-- swapping armor: the old armor keeps its grid too
do
  reset_character()
  local old_grid = { equipment = { "battery-equipment" } }
  armor[1]._fill("modular-armor", 1, "normal", old_grid)
  main[2]._fill("heavy-armor", 1, "normal", nil)
  equipment.equip({ armor = "heavy-armor" })
  check(armor[1].name == "heavy-armor", "armor swap: heavy armor worn")
  check(grid_n(find(main, "modular-armor")) == 1, "armor swap: the old armor keeps its grid in the main inventory")
  equipment.equip({ armor = "modular-armor" })
  check(armor[1].name == "modular-armor" and grid_n(armor[1]) == 1, "armor swap back: the grid is still there")
end

-- ammo: a partly used magazine keeps its rounds, a gun keeps its quality
do
  reset_character()
  main[1]._fill("pistol", 1, "rare")
  main[2]._fill("firearm-magazine", 5, "normal", nil, 3)
  equipment.equip({ gun = "pistol", ammo = "firearm-magazine" })
  check(guns[1].valid_for_read and guns[1].name == "pistol" and qn(guns[1].quality) == "rare",
    "gun equip: the rare pistol keeps its quality")
  check(ammo[1].valid_for_read and ammo[1].count == 5 and ammo[1].ammo == 3,
    "ammo equip: 5 magazines, the top one keeps its 3 rounds")
  check(main.get_item_count("firearm-magazine") == 0 and main.get_item_count("pistol") == 0,
    "gun/ammo equip: both left the main inventory")
end

-- #64: handing items out takes them from the main inventory only. A combat
-- character with 20 magazines in its pocket and 10 in its gun's ammo slot
-- that inserts 30 into a turret keeps its own 10 and says so.
do
  reset_character()
  main[1]._fill("firearm-magazine", 20, "normal")
  ammo[1]._fill("firearm-magazine", 10, "normal")
  local tinv = new_inventory(1, function(n) return TYPE[n] == "ammo" end)
  entities = { container("gun-turret", "ammo-turret", tinv, { x = 3.5, y = 0.5 }) }
  local r = run("insert", { x = 3.5, y = 0.5 }, { items = { ["firearm-magazine"] = 30 } })
  check(tinv.get_item_count("firearm-magazine") == 20, "equipped ammo: the turret gets the 20 from the main inventory ("
    .. tinv.get_item_count("firearm-magazine") .. ")")
  check(ammo.get_item_count("firearm-magazine") == 10, "equipped ammo: the gun's own 10 magazines stay")
  check(r.status == "done" and r.detail:find("20 of 30 firearm-magazine", 1, true)
    and r.detail:find("10 more are in my ammo slots and are not handed out", 1, true),
    "equipped ammo: the shortfall names the ammo slots (" .. tostring(r.detail) .. ")")
end

-- nothing in the main inventory: the worn armor is not handed out either
do
  reset_character()
  armor[1]._fill("modular-armor", 1, "normal", full_grid())
  local cinv = new_inventory(4)
  entities = { container("iron-chest", "container", cinv, { x = 2.5, y = 2.5 }) }
  local r = run("insert", { x = 2.5, y = 2.5 }, { items = { ["modular-armor"] = 1 } })
  check(r.status == "failed" and armor[1].valid_for_read and cinv.get_item_count("modular-armor") == 0,
    "worn armor: not handed out (" .. tostring(r.detail) .. ")")
  check(r.detail:find("1 more is in my armor slot and is not handed out", 1, true) ~= nil,
    "worn armor: the failure says where it is")
end

-- trash slots are not handed out (stash/insert of coal with coal in the trash)
do
  reset_character()
  main[1]._fill("coal", 5, "normal")
  trash[1]._fill("coal", 7, "normal")
  local cinv = new_inventory(4)
  entities = { container("iron-chest", "container", cinv, { x = 2.5, y = 2.5 }) }
  local r = run("insert", { x = 2.5, y = 2.5 }, { items = { coal = 12 } })
  check(cinv.get_item_count("coal") == 5 and trash.get_item_count("coal") == 7,
    "trash: only the main inventory's 5 coal go in (" .. tostring(r.detail) .. ")")
  check(r.detail:find("I only had 5; 7 more are in my trash slots", 1, true) ~= nil, "trash: the shortfall says why")
end

-- items.move on its own: stops when the destination is full, takes nothing extra
do
  local src = new_inventory(3)
  src[1]._fill("coal", 50, "normal")
  src[2]._fill("coal", 50, "normal")
  local dst = new_inventory(1)
  local n = items.move(src, dst, "coal", 100)
  check(n == 50 and src.get_item_count("coal") == 50, "items.move: moves only what fits")
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
