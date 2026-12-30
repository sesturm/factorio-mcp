-- find_items (0.3.5): where an item lies — on belts, in chests, in machines
-- (input and output apart), in fuel slots, turrets, wagons and vehicles, in
-- inserter hands, in our characters' inventories and on the ground. The
-- force's own buildings are known by definition; items on the ground only on
-- explored ground. Biggest places first; adjacent belts merge into runs.
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local items = require("scripts.items")
local area = require("scripts.area")
local slices = require("scripts.slices")

local M = {}

local MAX_PLACES = 40
local BELT_GAP = 1.5

local BELT_TYPES = require("scripts.belt_types").LIST
local CHEST_TYPES = { container = true, ["logistic-container"] = true, ["linked-container"] = true, ["infinity-container"] = true }
local CRAFTER_TYPES = { ["assembling-machine"] = true, furnace = true, ["rocket-silo"] = true }
local FUELED_TYPES = { ["mining-drill"] = true, boiler = true, reactor = true, furnace = true, ["assembling-machine"] = true,
  inserter = true, locomotive = true, car = true, ["burner-generator"] = true }
local SEARCH_TYPES = {
  "container", "logistic-container", "linked-container", "infinity-container",
  "assembling-machine", "furnace", "rocket-silo", "lab", "mining-drill", "boiler", "reactor", "burner-generator",
  "inserter", "ammo-turret", "artillery-turret", "cargo-wagon", "locomotive", "car", "spider-vehicle", "roboport",
  "character",
}

local function r1(v) return math.floor(v * 10 + 0.5) / 10 end

local function inv_count(inv, spec)
  if not inv then return 0 end
  local n = 0
  pcall(function() n = inv.get_item_count(spec) end)
  return n or 0
end

local function stack_count(stack, name, quality)
  local n = 0
  pcall(function()
    if stack and stack.valid_for_read and stack.name == name then
      local q = stack.quality
      if q ~= nil and type(q) ~= "string" then q = q.name end -- LuaQualityPrototype is userdata
      q = q or "normal"
      if q == quality then n = stack.count end
    end
  end)
  return n
end

local function get_inv(e, id)
  if id == nil then return nil end
  local inv = nil
  pcall(function() inv = e.get_inventory(id) end)
  return inv
end

-- {kind, count} hits of one entity
local function hits_of(e, spec, name, quality)
  local out = {}
  local function add(kind, n) if n and n > 0 then out[#out + 1] = { kind = kind, count = n } end end
  local I = defines.inventory
  local t = e.type
  if CHEST_TYPES[t] then
    add("chest", inv_count(get_inv(e, I.chest), spec))
  elseif CRAFTER_TYPES[t] then
    add("machine_input", inv_count(get_inv(e, I.crafter_input or I.assembling_machine_input or I.furnace_source), spec))
    add("machine_output", inv_count(get_inv(e, I.crafter_output or I.assembling_machine_output or I.furnace_result), spec))
  elseif t == "lab" then
    add("machine_input", inv_count(get_inv(e, I.lab_input), spec))
  elseif t == "cargo-wagon" then
    add("wagon", inv_count(get_inv(e, I.cargo_wagon), spec))
  elseif t == "car" then
    add("vehicle", inv_count(get_inv(e, I.car_trunk), spec))
  elseif t == "spider-vehicle" then
    add("vehicle", inv_count(get_inv(e, I.spider_trunk), spec))
  elseif t == "ammo-turret" then
    add("turret", inv_count(get_inv(e, I.turret_ammo), spec))
  elseif t == "artillery-turret" then
    add("turret", inv_count(get_inv(e, I.artillery_turret_ammo), spec))
  elseif t == "roboport" then
    add("roboport", inv_count(get_inv(e, I.roboport_robot), spec) + inv_count(get_inv(e, I.roboport_material), spec))
  elseif t == "character" then
    add("character", inv_count(get_inv(e, I.character_main), spec) + inv_count(get_inv(e, I.character_trash), spec))
  end
  if t == "inserter" then
    local held = nil
    pcall(function() held = e.held_stack end)
    add("inserter", stack_count(held, name, quality))
  end
  if FUELED_TYPES[t] then
    local fuel = nil
    pcall(function() fuel = e.get_fuel_inventory() end)
    add("fuel", inv_count(fuel, spec))
  end
  return out
end

-- The first of these filters the game accepts: one unknown entity type makes
-- it refuse the whole list, then the types are asked for one by one.
local function usable_types(surface, types)
  if pcall(surface.count_entities_filtered, { type = types, limit = 1, area = { { 0, 0 }, { 1, 1 } } }) then return types end
  local out = {}
  for _, t in ipairs(types) do
    if pcall(surface.count_entities_filtered, { type = t, limit = 1, area = { { 0, 0 }, { 1, 1 } } }) then
      out[#out + 1] = t
    end
  end
  return out
end

function M.find_items(params, job)
  job = slices.job(job)
  local c = job:view(companion.require_companion())
  local surface, force = c.surface, c.force
  local key = params.name
  if type(key) ~= "string" or key == "" then error('find_items needs an item name, e.g. {"name": "iron-plate"}') end
  local name, quality = items.parse(key)
  local known_item = false
  pcall(function() known_item = prototypes.item[name] ~= nil end)
  if not known_item then error("unknown item: " .. name) end
  local spec = (quality == "normal") and name or { name = name, quality = quality }

  local a = nil
  if params.x1 or params.x or params.radius then
    a = area.parse(params, c, { default_radius = 64, max_radius = 1000, max_side = 2000, what = "find_items" })
  end
  local box = a and { a.x1, a.y1, a.x2, a.y2 } or nil
  local inside = a and a.contains or nil

  local acc = job:state("acc", function() return { places = {}, by_kind = {}, total = 0, searched = 0, belts = {} } end)
  local places, by_kind = acc.places, acc.by_kind
  local function record(kind, e, n, extra)
    acc.total = acc.total + n
    by_kind[kind] = (by_kind[kind] or 0) + n
    local p = { kind = kind, name = e.name, x = r1(e.position.x), y = r1(e.position.y), count = n }
    if extra then for k, v in pairs(extra) do p[k] = v end end
    places[#places + 1] = p
  end

  local types = job:once("types", 50, function()
    return { holders = usable_types(surface, SEARCH_TYPES), belts = usable_types(surface, BELT_TYPES) }
  end)
  job:sweep("holders", { surface = surface, box = box, contains = inside, cost = 25,
    filter = { force = force, type = types.holders }, visit = function(e)
      acc.searched = acc.searched + 1
      for _, h in ipairs(hits_of(e, spec, name, quality)) do
        local extra = nil
        if h.kind == "character" then
          local cn = nil
          pcall(function() cn = companion.name_of(e) end)
          if not cn then pcall(function() cn = e.player and e.player.name end) end
          extra = { owner = cn }
        end
        record(h.kind, e, h.count, extra)
      end
    end })

  -- belts: count per tile, then merge adjacent tiles into runs
  local belt_hits = acc.belts
  job:sweep("belts", { surface = surface, box = box, contains = inside, cost = 9,
    filter = { force = force, type = types.belts }, visit = function(b, p)
      acc.searched = acc.searched + 1
      local n = 0
      pcall(function()
        for i = 1, b.get_max_transport_line_index() do
          n = n + (b.get_transport_line(i).get_item_count(spec) or 0)
        end
      end)
      if n > 0 then belt_hits[#belt_hits + 1] = { x = p.x, y = p.y, n = n, name = b.name } end
    end })
  area.cluster_sliced(job, "belt_runs", belt_hits, BELT_GAP, function(g)
    local n, sx, sy = 0, 0, 0
    local x1, y1, x2, y2 = math.huge, math.huge, -math.huge, -math.huge
    local best = nil
    for _, i in ipairs(g) do
      local h = belt_hits[i]
      n = n + h.n
      x1, y1 = math.min(x1, h.x), math.min(y1, h.y)
      x2, y2 = math.max(x2, h.x), math.max(y2, h.y)
      if not best or h.n > best.n then best = h end
    end
    acc.total = acc.total + n
    by_kind.belt = (by_kind.belt or 0) + n
    places[#places + 1] = { kind = "belt", name = best.name, x = r1(best.x), y = r1(best.y), count = n, tiles = #g,
      bbox = { x1 = r1(x1), y1 = r1(y1), x2 = r1(x2), y2 = r1(y2) } }
  end)

  -- on the ground: explored ground only
  job:sweep("ground", { surface = surface, box = box, contains = inside, cost = 4, filter = { type = "item-entity" },
    chunk_ok = vision.known_fn(surface, force), visit = function(e)
      local n = stack_count(e.stack, name, quality)
      if n > 0 then record("ground", e, n) end
    end })

  job:once("ranked", 20 + 2 * #places, function() table.sort(places, function(p, q)
    if p.count ~= q.count then return p.count > q.count end
    return p.kind < q.kind
  end) end)
  local shown = {}
  for i = 1, math.min(#places, MAX_PLACES) do shown[i] = places[i] end
  return {
    item = key, total = acc.total, by_kind = by_kind, places = shown, place_count = #places,
    more = math.max(0, #places - #shown), searched = acc.searched, area = a and area.describe(a) or nil,
  }
end

return M
