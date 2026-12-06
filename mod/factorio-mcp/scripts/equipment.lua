-- Gun/ammo/armor slots: the instant "equip" method plus read helpers for
-- perceive (companion.equipment) and the fight task. Guns and armor swap the
-- old item back into the main inventory; ammo tops up the slot paired with
-- the equipped gun (gun slot i shoots from ammo slot i).
local companion = require("scripts.companion")
local items = require("scripts.items")

local M = {}

local TYPE_PHRASE = { gun = "a gun", ammo = "ammo", armor = "armor" }

-- Return leftovers to the main inventory; anything that doesn't fit spills.
local function give_back(c, main, name, count, quality)
  local inserted = main.insert({ name = name, count = count, quality = quality })
  if inserted < count then
    items.give(c, { name = name, count = count - inserted, quality = quality }) -- on the ground, never onto a belt
  end
end

-- The first main-inventory stack holding `name` (any quality), or nil.
-- Equipping swaps this very stack into the slot (swap_stack / transfer_stack)
-- instead of removing and re-creating it by name: an armor keeps its
-- equipment grid, a magazine its rounds, every item its quality
-- (WERKZEUG-TODO 33: re-created armor came out with an empty grid).
local function main_stack(main, name)
  for i = 1, #main do
    local st = main[i]
    if st.valid_for_read and st.name == name then return st end
  end
  return nil
end

local function checked_item(name, wanted_type)
  if type(name) ~= "string" then
    error("equip: " .. wanted_type .. " must be an item name string")
  end
  local proto = prototypes.item[name]
  if not proto then
    error("no item called '" .. name .. "'")
  end
  if proto.type ~= wanted_type then
    error(string.format("%s isn't %s — it can't go in the %s slot",
      name, TYPE_PHRASE[wanted_type], wanted_type))
  end
  return proto
end

-- Puts one `name` into a gun slot and returns the slot index. Prefers a slot
-- that already holds this gun, then an empty slot, then swaps the selected one.
local function equip_gun(c, main, name)
  local gun_inv = c.get_inventory(defines.inventory.character_guns)
  if not gun_inv or #gun_inv == 0 then
    error("I have no gun slots — that shouldn't happen for a character")
  end
  for i = 1, #gun_inv do
    local s = gun_inv[i]
    if s.valid_for_read and s.name == name then return i end
  end
  if main.get_item_count(name) == 0 then
    error("I don't have a " .. name .. " in my inventory — craft or pick one up first")
  end
  local target
  for i = 1, #gun_inv do
    if not gun_inv[i].valid_for_read then
      target = i
      break
    end
  end
  if not target then
    target = 1
    pcall(function()
      local idx = c.selected_gun_index
      if type(idx) == "number" and idx >= 1 and idx <= #gun_inv then target = idx end
    end)
  end
  -- the old gun (if any) lands in the main slot the new one came from
  local src = main_stack(main, name)
  local placed = false
  pcall(function() placed = src and gun_inv[target].swap_stack(src) end)
  if not placed then
    error("couldn't put the " .. name .. " into a gun slot — the slot refused it")
  end
  return target
end

-- Loads as much `name` as fits (up to one stack) into the ammo slot paired
-- with `gun_slot` (or the selected gun's slot). Different ammo already in the
-- slot is swapped back to the main inventory.
local function equip_ammo(c, main, name, stack_size, gun_slot)
  local ammo_inv = c.get_inventory(defines.inventory.character_ammo)
  if not ammo_inv or #ammo_inv == 0 then
    error("I have no ammo slots — that shouldn't happen for a character")
  end
  local slot = gun_slot
  if not slot then
    pcall(function()
      local idx = c.selected_gun_index
      if type(idx) == "number" then slot = idx end
    end)
  end
  if type(slot) ~= "number" or slot < 1 or slot > #ammo_inv then slot = 1 end

  local stack = ammo_inv[slot]
  local current = (stack.valid_for_read and stack.name == name) and stack.count or 0
  local have = main.get_item_count(name)
  if have == 0 then
    if current > 0 then return end -- nothing to add, but it's already loaded
    error("I don't have any " .. name .. " in my inventory — craft some first")
  end

  if current >= stack_size then return end -- already holding a full stack of this ammo
  local refused = "the " .. name .. " wouldn't go into the ammo slot — is it the right ammo for your gun?"
  if stack.valid_for_read and stack.name ~= name then
    -- different ammo loaded: swap it out (it lands in the main slot the new
    -- magazines came from)
    local src = main_stack(main, name)
    local ok = false
    pcall(function() ok = src and stack.swap_stack(src) end)
    if not ok then error(refused) end
  end
  -- top up from the main inventory, stack by stack (rounds and quality kept)
  local loaded_any = stack.valid_for_read and stack.name == name and stack.count > current
  for _ = 1, #main do
    if stack.valid_for_read and stack.count >= stack_size then break end
    local src = main_stack(main, name)
    if not src then break end
    local before = stack.valid_for_read and stack.count or 0
    pcall(function() stack.transfer_stack(src) end)
    local after = stack.valid_for_read and stack.count or 0
    if after <= before then break end
    loaded_any = true
  end
  if not loaded_any then error(refused) end
end

local function equip_armor(c, main, name)
  local armor_inv = c.get_inventory(defines.inventory.character_armor)
  if not armor_inv or #armor_inv == 0 then
    error("I have no armor slot — that shouldn't happen for a character")
  end
  local stack = armor_inv[1]
  if stack.valid_for_read and stack.name == name then return end -- already wearing it
  if main.get_item_count(name) == 0 then
    error("I don't have a " .. name .. " in my inventory — craft or pick one up first")
  end
  -- Swap, don't re-create: the armor keeps its equipment grid, and the old
  -- armor (with its own grid) lands in the main slot the new one came from.
  -- Swapping armor can shrink the main inventory; the game spills overflow.
  local src = main_stack(main, name)
  local placed = false
  pcall(function() placed = src and stack.swap_stack(src) end)
  if not placed then
    error("couldn't put the " .. name .. " into the armor slot — the slot refused it")
  end
end


-- ------------------------------------------------------- armor grid (0.3.5)

local function armor_grid(c)
  local grid = nil
  pcall(function()
    local inv = c.get_inventory(defines.inventory.character_armor)
    local s = inv and inv[1]
    if s and s.valid_for_read then grid = s.grid end
  end)
  return grid
end

-- Put equipment items (shields, batteries, solar panels, personal laser
-- defense, exoskeletons, roboports...) from the main inventory into the worn
-- armor's grid; the grid picks the first free spot, as shift-click does.
-- Returns {key -> placed} and a list of notes for what didn't fit.
local function put_equipment(c, main, map)
  local grid = armor_grid(c)
  if not grid then
    error("I wear no armor with an equipment grid — equip modular or power armor first")
  end
  local placed, notes = {}, {}
  local keys = {}
  for key in pairs(map) do keys[#keys + 1] = key end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local want = math.floor(tonumber(map[key]) or 0)
    local name, quality = items.parse(key)
    local proto = prototypes.item[name]
    if not proto then error("no item called '" .. key .. "'") end
    local eq = proto.place_as_equipment_result
    if not eq then error(key .. " is not armor equipment — it can't go in the grid") end
    local n = 0
    for _ = 1, want do
      if items.count(main, key) == 0 then
        notes[#notes + 1] = string.format("%s: only %d carried", key, n)
        break
      end
      local ok, put = pcall(function() return grid.put({ name = eq.name, quality = quality }) end)
      if not (ok and put) then
        notes[#notes + 1] = string.format("%s: no free room in the grid after %d", key, n)
        break
      end
      main.remove({ name = name, quality = quality, count = 1 })
      n = n + 1
    end
    placed[key] = n
  end
  return placed, notes
end

-- Take every equipment piece out of the grid into the main inventory.
local function take_equipment(c, main)
  local grid = armor_grid(c)
  if not grid then return {} end
  local moved = {}
  local list = {}
  pcall(function() list = grid.take_all() or {} end)
  for k, v in pairs(list) do
    local name, quality, count
    if type(v) == "table" then name, quality, count = v.name, v.quality, v.count
    else name, count = k, v end
    if name and count and count > 0 then
      give_back(c, main, name, count, quality)
      moved[#moved + 1] = string.format("%d %s", count, items.key(name, quality))
    end
  end
  return moved
end

-- The grid's contents and state for the summary.
function M.grid_summary(c)
  local grid = armor_grid(c)
  if not grid then return nil end
  local out = { equipment = {}, width = grid.width, height = grid.height }
  pcall(function()
    for _, it in ipairs(grid.get_contents()) do
      local k = items.key(it.name, it.quality)
      out.equipment[k] = (out.equipment[k] or 0) + it.count
    end
  end)
  pcall(function()
    out.shield = math.floor(grid.shield + 0.5)
    out.max_shield = math.floor(grid.max_shield + 0.5)
  end)
  pcall(function()
    out.battery_mj = math.floor(grid.available_in_batteries / 1e6 * 10 + 0.5) / 10
    out.battery_capacity_mj = math.floor(grid.battery_capacity / 1e6 * 10 + 0.5) / 10
  end)
  pcall(function() out.solar_kw = math.floor(grid.get_generator_energy() * 60 / 1000 + 0.5) end)
  return out
end

-- ------------------------------------------------------------ read helpers

-- Currently usable gun: name, slot index — or nil when no gun is equipped.
-- Prefers the selected slot, falls back to the first slot holding a gun.
-- pcall-guarded so callers can trust it in any character state.
function M.current_gun(c)
  local name, slot
  pcall(function()
    local gun_inv = c.get_inventory(defines.inventory.character_guns)
    if not gun_inv then return end
    local idx = c.selected_gun_index
    if type(idx) == "number" and idx >= 1 and idx <= #gun_inv then
      local s = gun_inv[idx]
      if s.valid_for_read then
        name, slot = s.name, idx
        return
      end
    end
    for i = 1, #gun_inv do
      local s = gun_inv[i]
      if s.valid_for_read then
        name, slot = s.name, i
        return
      end
    end
  end)
  return name, slot
end

-- Ammo loaded for gun slot `slot` (guns shoot from the same-index ammo slot).
-- Returns name, count — or nil, 0 when the slot is empty.
function M.slot_ammo(c, slot)
  local name, count = nil, 0
  pcall(function()
    local ammo_inv = c.get_inventory(defines.inventory.character_ammo)
    if not ammo_inv or type(slot) ~= "number" or slot < 1 or slot > #ammo_inv then return end
    local s = ammo_inv[slot]
    if s.valid_for_read then
      name, count = s.name, s.count
    end
  end)
  return name, count
end

-- Equipment snapshot for perceive's companion block:
-- { gun = <all gun slots joined: "pistol + submachine-gun"|nil>,
--    ammo = {name: count}, armor = <name|nil> }.
-- Nil-safe and pcall-guarded — never raises.
function M.summary(c)
  local out = { ammo = {} }
  if not (c and c.valid) then return out end
  -- EVERY gun slot, not just the selected one: the engine auto-fills an
  -- empty gun slot from a crafted gun (the same engine behavior that
  -- lands crafted ammo in the ammo slot), and a gun in a second slot was
  -- invisible to every read until an explicit equip "resolved" it.
  pcall(function()
    local guns = {}
    local gun_inv = c.get_inventory(defines.inventory.character_guns)
    if gun_inv then
      for i = 1, #gun_inv do
        local s = gun_inv[i]
        if s.valid_for_read then guns[#guns + 1] = s.name end
      end
    end
    if #guns > 0 then out.gun = table.concat(guns, " + ") end
  end)
  pcall(function()
    local ammo_inv = c.get_inventory(defines.inventory.character_ammo)
    if ammo_inv then
      for i = 1, #ammo_inv do
        local s = ammo_inv[i]
        if s.valid_for_read then
          out.ammo[s.name] = (out.ammo[s.name] or 0) + s.count
        end
      end
    end
    local armor_inv = c.get_inventory(defines.inventory.character_armor)
    if armor_inv and #armor_inv >= 1 and armor_inv[1].valid_for_read then
      out.armor = armor_inv[1].name
    end
  end)
  out.grid = M.grid_summary(c)
  return out
end

-- --------------------------------------------------------------- rpc: equip

-- Move everything out of the given equipment slots ("gun", "ammo", "armor")
-- back into the main inventory. Returns what was moved.
local SLOT_INV = { gun = "character_guns", ammo = "character_ammo", armor = "character_armor" }
local function unequip(c, kinds)
  local main = c.get_main_inventory()
  local moved = {}
  -- the grid first: taking the armor off would carry its equipment along
  for _, kind in ipairs(kinds) do
    if kind == "armor_equipment" then
      for _, m in ipairs(take_equipment(c, main)) do moved[#moved + 1] = m end
    end
  end
  for _, kind in ipairs(kinds) do
    if kind ~= "armor_equipment" then
      local def = SLOT_INV[kind]
      if not def then error("unequip takes gun, ammo, armor and/or armor_equipment, not '" .. tostring(kind) .. "'") end
      local inv = c.get_inventory(defines.inventory[def])
      if inv then
        for i = 1, #inv do
          local st = inv[i]
          if st and st.valid_for_read then
            local name, count = st.name, st.count
            local put = main.insert(st)
            if put > 0 then
              st.count = count - put
              moved[#moved + 1] = string.format("%d %s", put, name)
            end
          end
        end
      end
    end
  end
  return moved
end

function M.equip(params)
  local c = companion.require_companion()
  if type(params.unequip) == "table" and #params.unequip > 0 then
    local moved = unequip(c, params.unequip)
    if params.gun == nil and params.ammo == nil and params.armor == nil and params.armor_equipment == nil then
      local out = M.summary(c)
      out.unequipped = moved
      return out
    end
  end
  if params.gun == nil and params.ammo == nil and params.armor == nil and params.armor_equipment == nil then
    error("equip needs at least one of gun, ammo, armor, armor_equipment — item names from my inventory,"
      .. " e.g. gun=\"pistol\", ammo=\"firearm-magazine\"")
  end
  local main = c.get_main_inventory()

  local gun_slot
  if params.gun ~= nil then
    checked_item(params.gun, "gun")
    gun_slot = equip_gun(c, main, params.gun)
    pcall(function() c.selected_gun_index = gun_slot end)
  end
  if params.ammo ~= nil then
    local proto = checked_item(params.ammo, "ammo")
    equip_ammo(c, main, params.ammo, proto.stack_size or 1, gun_slot)
  end
  if params.armor ~= nil then
    checked_item(params.armor, "armor")
    equip_armor(c, main, params.armor)
  end
  local placed, notes
  if params.armor_equipment ~= nil then
    if type(params.armor_equipment) ~= "table" then error("armor_equipment must be {item: count}") end
    placed, notes = put_equipment(c, main, params.armor_equipment)
  end
  -- Selecting a gun slot can fail while its ammo slot is empty — retry now
  -- that ammo may have been loaded.
  if gun_slot then
    pcall(function() c.selected_gun_index = gun_slot end)
  end
  local out = M.summary(c)
  if placed then out.placed_equipment = placed end
  if notes and #notes > 0 then out.equipment_notes = notes end
  return out
end

return M
