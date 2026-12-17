-- service_vehicle (0.3.5): fuel a vehicle, load its ammo and repair it with
-- repair packs from the character's inventory, as a player does: within
-- reach, items moved from the own inventory. Fuel and ammo also go in from
-- the driver's seat; repairing needs the character on foot, so a driver gets
-- out, repairs and gets back in.
local companion = require("scripts.companion")
local items = require("scripts.items")
local approach = require("scripts.actions.approach")
local vision = require("scripts.vision")
local repair = require("scripts.repair")

local M = {}

local VEHICLE_TYPES = { "car", "spider-vehicle", "locomotive", "artillery-wagon" }
local SEARCH_RADIUS = 3

local function gone() return { status = "failed", detail = "the companion character is gone" } end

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
      -- handed out from the main inventory only (#64)
      local have, unread = items.count_main(c, key)
      if not have then error(string.format("can't check the %s I carry: %s", key, unread)) end
      if have < n then
        local kept = items.kept_note(c, key)
        error(string.format("I carry %d %s%s, not %d%s", have, key, kept and " in my main inventory" or "", n,
          kept and ("; " .. kept) or ""))
      end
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

-- move up to n of key from the character's main inventory into inv; returns
-- how many
local function move(c, inv, key, n)
  if not inv then return 0 end
  local put = 0
  -- stack by stack: a magazine keeps its remaining rounds
  pcall(function() put = items.move_from_character(c, inv, key, n) end)
  return put
end

-- why fewer than n went in: the carried amount (and what stays equipped),
-- or no room in the vehicle; both when both apply
local function short_note(c, key, put, n, have, no_room)
  if put >= n then return "" end
  local why = {}
  if put < math.min(n, have) then why[#why + 1] = no_room end
  local short = items.shortfall_note(c, key, have, n)
  if short then why[#why + 1] = short end
  return " (" .. table.concat(why, "; ") .. ")"
end

local function load_items(c, car, task, sv)
  local parts = {}
  for key, n in pairs(task.fuel or {}) do
    local inv = nil
    pcall(function() inv = car.get_fuel_inventory() end)
    if not inv then sv.loaded = table.concat(parts, ", "); return "the " .. car.name .. " burns no fuel" end
    local have, unread = items.count_main(c, key)
    if not have then
      sv.loaded = table.concat(parts, ", ")
      return string.format("can't hand out %s: %s", key, unread)
    end
    local put = move(c, inv, key, math.min(n, have))
    sv.moved = (sv.moved or 0) + put
    parts[#parts + 1] = string.format("fuel %d %s%s", put, key, short_note(c, key, put, n, have, "no room for more"))
  end
  for key, n in pairs(task.ammo or {}) do
    local inv = nil
    pcall(function() inv = car.get_inventory(defines.inventory.car_ammo) end)
    if not inv then pcall(function() inv = car.get_inventory(defines.inventory.spider_ammo) end) end
    if not inv then sv.loaded = table.concat(parts, ", "); return "the " .. car.name .. " has no ammo slots" end
    local have, unread = items.count_main(c, key)
    if not have then
      sv.loaded = table.concat(parts, ", ")
      return string.format("can't hand out %s: %s", key, unread)
    end
    local put = move(c, inv, key, math.min(n, have))
    sv.moved = (sv.moved or 0) + put
    parts[#parts + 1] = string.format("ammo %d %s%s", put, key, short_note(c, key, put, n, have, "no fitting slot/room"))
  end
  sv.loaded = table.concat(parts, ", ")
  return nil
end
M.load_items = load_items

local function health(car)
  local hp, max = nil, nil
  pcall(function() hp, max = car.health, car.max_health end)
  return hp, max
end

-- What this job has already done (fuel/ammo moved, HP repaired), for a
-- refusal after earlier ticks; "" when nothing yet.
local function progress(sv)
  local parts = {}
  if sv.loaded and sv.loaded ~= "" then parts[#parts + 1] = sv.loaded end
  if (sv.healed or 0) > 0 then
    parts[#parts + 1] = string.format("repaired %d HP with %s", math.floor(sv.healed + 0.5),
      repair.packs_text(sv.used or 0, sv.pack_durability))
  end
  return table.concat(parts, ", ")
end

local function refused(sv, detail)
  local done = sv and progress(sv) or ""
  if done ~= "" then detail = detail .. "; done before that: " .. done end
  return { status = "failed", detail = detail }
end

function M.tick(task)
  local c = companion.get()
  local sv = task._sv
  if not c then return refused(sv, gone().detail) end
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
  if not car.valid then return refused(sv, "the vehicle is gone") end
  -- moved to another surface since it was picked: its coordinates mean nothing here
  if not repair.same_surface(c, car) then
    return refused(sv, "the " .. tostring(car.name) .. " is on another surface now")
  end

  -- fuel and ammo: from the seat, or within reach
  if not sv.loaded_done and (task.fuel or task.ammo) then
    if c.vehicle ~= car then
      local reached = approach.ensure(task, c, car.position, c.reach_distance)
      if type(reached) == "table" then return refused(sv, reached.detail or "couldn't get in range") end
      if reached ~= "ok" then return nil end
    end
    local err = load_items(c, car, task, sv)
    if err then return refused(sv, err) end
    sv.loaded_done = true
  end

  -- repair on foot
  if task.repair then
    local hp, max = health(car)
    if hp and max and not repair.is_full(hp, max) then
      if repair.pack_count(c) == 0 then
        if not sv.start_hp then sv.no_packs = true else sv.ran_out = true end
      else
        if c.vehicle == car then
          c.driving = false
          sv.left_seat = true
        end
        local reached = approach.ensure(task, c, car.position, c.reach_distance)
        if type(reached) == "table" then return refused(sv, reached.detail or "couldn't get in range") end
        if reached ~= "ok" then return nil end
        sv.start_hp = sv.start_hp or hp
        -- shared mechanics (scripts/repair.lua): rechecks the vehicle now,
        -- drains the pack's durability; a started pack stays in the inventory
        local heal, res, why = repair.heal_tick(c, car, c.force)
        if heal then
          sv.healed = (sv.healed or 0) + heal
          sv.used = (sv.used or 0) + res
          sv.pack_durability = sv.pack_durability or repair.pack_durability()
          local now = health(car)
          if now and not repair.is_full(now, max) then return nil end
        elseif res == "unreadable" then
          sv.unreadable = true
        elseif res == "cant" then
          sv.cant = why or "it can't be repaired"
        end
        -- no_packs: ran out mid-repair, reported below
        if res == "no_packs" then sv.ran_out = true end
      end
    end
  end
  if sv.left_seat and sv.was_driver then
    pcall(function() car.set_driver(c) end)
  end

  local hp, max = health(car)
  local parts = {}
  if sv.loaded and sv.loaded ~= "" then parts[#parts + 1] = sv.loaded end
  -- repair asked for but the vehicle isn't (known to be) at full health
  local incomplete = false
  if task.repair and not (hp and max) then
    incomplete = true
    parts[#parts + 1] = "NOT repaired: its health can't be read"
  elseif sv.start_hp then
    parts[#parts + 1] = string.format("repaired %d HP with %s", math.floor(hp - sv.start_hp + 0.5),
      repair.packs_text(sv.used or 0, sv.pack_durability))
    if not repair.is_full(hp, max) then
      incomplete = true
      parts[#parts + 1] = "NOT at full health: " .. (sv.unreadable and "the repair pack's durability can't be read"
        or sv.cant or sv.ran_out and "out of repair packs" or "repair stopped")
    end
  elseif task.repair and not sv.no_packs then
    parts[#parts + 1] = "no repair needed"
  end
  if sv.no_packs then
    incomplete = true
    parts[#parts + 1] = "NOT repaired: I carry no repair packs"
  end
  local detail = string.format("%s at (%.1f, %.1f): %s; health %d/%d%s", car.name, car.position.x, car.position.y,
    table.concat(parts, "; "), math.floor((hp or 0) + 0.5), math.floor((max or 0) + 0.5),
    (sv.left_seat and sv.was_driver) and (c.vehicle == car and "; back at the wheel" or "; could not get back in") or "")
  -- an incomplete repair fails (stops chained jobs) unless fuel or ammo really
  -- went in (more than 0 items): then the job is done and the report says
  -- what is missing
  local delivered = (sv.moved or 0) > 0
  return { status = incomplete and not delivered and "failed" or "done", detail = detail }
end

return M
