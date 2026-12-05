-- service_vehicle (0.3.5): fuel a vehicle, load its ammo and repair it with
-- repair packs from the character's inventory, as a player does: within
-- reach, items moved from the own inventory. Fuel and ammo also go in from
-- the driver's seat; repairing needs the character on foot, so a driver gets
-- out, repairs and gets back in.
local companion = require("scripts.companion")
local items = require("scripts.items")
local approach = require("scripts.actions.approach")
local vision = require("scripts.vision")

local M = {}

local HEAL_PER_TICK = 3      -- as defend_area's repairs
local VEHICLE_TYPES = { "car", "spider-vehicle", "locomotive", "artillery-wagon" }
local SEARCH_RADIUS = 3

local function gone() return { status = "failed", detail = "the companion character is gone" } end

local function pack_hp()
  local hp = 150
  -- 2.x: get_durability(quality?); 1.x/older: the durability field
  local ok = pcall(function()
    local d = prototypes.item["repair-pack"].get_durability()
    if d and d > 0 then hp = d end
  end)
  if not ok then
    pcall(function()
      local d = prototypes.item["repair-pack"].durability
      if d and d > 0 then hp = d end
    end)
  end
  return hp
end

local function checked_map(map, what, kind)
  if map == nil then return nil end
  if type(map) ~= "table" then error(what .. " must be {item: count}") end
  local out = {}
  for key, n in pairs(map) do
    local name = items.parse(key)
    local proto = prototypes.item[name]
    if not proto then error("unknown item in " .. what .. ": " .. tostring(key)) end
    if kind == "fuel" and not ((proto.fuel_value or 0) > 0) then error(key .. " is not a fuel") end
    if kind == "ammo" and proto.type ~= "ammo" then error(key .. " is not ammo") end
    n = math.floor(tonumber(n) or 0)
    if n < 1 then error(what .. ": count for " .. key .. " must be at least 1") end
    out[key] = n
  end
  return out
end

function M.start(task)
  local c = companion.require_companion()
  task.fuel = checked_map(task.fuel, "fuel", "fuel")
  task.ammo = checked_map(task.ammo, "ammo", "ammo")
  if task.repair == nil then task.repair = true end
  if not task.fuel and not task.ammo and not task.repair then
    error("service_vehicle needs fuel, ammo and/or repair")
  end
  for _, map in ipairs({ task.fuel or {}, task.ammo or {} }) do
    for key, n in pairs(map) do
      local have = items.count(c, key)
      if have < n then error(string.format("I carry %d %s, not %d", have, key, n)) end
    end
  end
  if task.target ~= nil and (type(task.target) ~= "table" or type(task.target.x) ~= "number") then
    error("service_vehicle target must be {x, y}")
  end
  task._sv = { report = {} }
end

local function find_vehicle(c, target)
  local radius = SEARCH_RADIUS
  if not target then
    local v = c.vehicle
    if v and v.valid then return v end
    target = c.position
    radius = 10
  end
  local best, bd = nil, nil
  for _, e in ipairs(vision.filter_known(c.surface.find_entities_filtered({
    position = { x = target.x, y = target.y }, radius = radius,
    type = VEHICLE_TYPES, force = c.force,
  }), c.surface, c.force)) do
    local d = (e.position.x - target.x) ^ 2 + (e.position.y - target.y) ^ 2
    if not bd or d < bd then best, bd = e, d end
  end
  return best
end

-- move up to n of key from the character into inv; returns how many
local function move(c, inv, key, n)
  if not inv then return 0 end
  local name, quality = items.parse(key)
  local put = 0
  pcall(function() put = inv.insert({ name = name, quality = quality, count = n }) end)
  if put > 0 then c.remove_item({ name = name, quality = quality, count = put }) end
  return put
end

local function load_items(c, car, task, sv)
  local parts = {}
  for key, n in pairs(task.fuel or {}) do
    local inv = nil
    pcall(function() inv = car.get_fuel_inventory() end)
    if not inv then return "the " .. car.name .. " burns no fuel" end
    local put = move(c, inv, key, math.min(n, items.count(c, key)))
    parts[#parts + 1] = string.format("fuel %d %s%s", put, key, put < n and " (no room for more)" or "")
  end
  for key, n in pairs(task.ammo or {}) do
    local inv = nil
    pcall(function() inv = car.get_inventory(defines.inventory.car_ammo) end)
    if not inv then pcall(function() inv = car.get_inventory(defines.inventory.spider_ammo) end) end
    if not inv then return "the " .. car.name .. " has no ammo slots" end
    local put = move(c, inv, key, math.min(n, items.count(c, key)))
    parts[#parts + 1] = string.format("ammo %d %s%s", put, key, put < n and " (no fitting slot/room)" or "")
  end
  sv.loaded = table.concat(parts, ", ")
  return nil
end

local function health(car)
  local hp, max = nil, nil
  pcall(function() hp, max = car.health, car.max_health end)
  return hp, max
end

function M.tick(task)
  local c = companion.get()
  if not c then return gone() end
  local sv = task._sv
  if not sv.car then
    local car = find_vehicle(c, task.target)
    if not car then
      return { status = "failed", detail = task.target and string.format("no vehicle of ours at (%.1f, %.1f)",
        task.target.x, task.target.y) or "I'm not in a vehicle and none of ours is within 10 tiles" }
    end
    sv.car = car
    sv.was_driver = (c.vehicle == car)
  end
  local car = sv.car
  if not car.valid then return { status = "failed", detail = "the vehicle is gone" } end

  -- fuel and ammo: from the seat, or within reach
  if not sv.loaded_done and (task.fuel or task.ammo) then
    if c.vehicle ~= car then
      local reached = approach.ensure(task, c, car.position, c.reach_distance)
      if type(reached) == "table" then return reached end
      if reached ~= "ok" then return nil end
    end
    local err = load_items(c, car, task, sv)
    if err then return { status = "failed", detail = err } end
    sv.loaded_done = true
  end

  -- repair on foot
  if task.repair then
    local hp, max = health(car)
    if hp and max and hp < max then
      if items.count(c, "repair-pack") == 0 and (sv.heal_debt or 0) == 0 then
        sv.no_packs = true
      else
        if c.vehicle == car then
          c.driving = false
          sv.left_seat = true
        end
        local reached = approach.ensure(task, c, car.position, c.reach_distance)
        if type(reached) == "table" then return reached end
        if reached ~= "ok" then return nil end
        sv.start_hp = sv.start_hp or hp
        local heal = math.min(HEAL_PER_TICK, max - hp)
        car.health = hp + heal
        sv.heal_debt = (sv.heal_debt or 0) + heal
        local per = pack_hp()
        while sv.heal_debt >= per do
          sv.heal_debt = sv.heal_debt - per
          c.remove_item({ name = "repair-pack", count = 1 })
          sv.packs = (sv.packs or 0) + 1
        end
        if car.health < max then return nil end
      end
    end
  end
  -- a started pack is used up
  if (sv.heal_debt or 0) > 0 and items.count(c, "repair-pack") > 0 then
    c.remove_item({ name = "repair-pack", count = 1 })
    sv.packs = (sv.packs or 0) + 1
    sv.heal_debt = 0
  end
  if sv.left_seat and sv.was_driver then
    pcall(function() car.set_driver(c) end)
  end

  local hp, max = health(car)
  local parts = {}
  if sv.loaded and sv.loaded ~= "" then parts[#parts + 1] = sv.loaded end
  if sv.start_hp then
    parts[#parts + 1] = string.format("repaired %d HP with %d repair pack(s)", math.floor(hp - sv.start_hp + 0.5), sv.packs or 0)
  elseif task.repair and not sv.no_packs then
    parts[#parts + 1] = "no repair needed"
  end
  if sv.no_packs then parts[#parts + 1] = "NOT repaired: I carry no repair packs" end
  local detail = string.format("%s at (%.1f, %.1f): %s; health %d/%d%s", car.name, car.position.x, car.position.y,
    table.concat(parts, "; "), math.floor((hp or 0) + 0.5), math.floor((max or 0) + 0.5),
    (sv.left_seat and sv.was_driver) and (c.vehicle == car and "; back at the wheel" or "; could not get back in") or "")
  return { status = sv.no_packs and task.repair and not task.fuel and not task.ammo and "failed" or "done", detail = detail }
end

return M
