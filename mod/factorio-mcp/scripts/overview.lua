-- Whole-map views of the force's own factory, for planning (0.3.2).
-- No walking, no fog checks: these only read the force's own buildings, which
-- the force knows by definition.
--
--   rpc factory_overview {gap}          machine groups (blocks), mining sites,
--       chest-fed machines (islands), dead drills, unpowered buildings, power.
--   rpc area_report {x1,y1,x2,y2}       one area's balance: machines by recipe,
--       full-speed output/input per minute, how many actually work, belts
--       crossing the border and what they carry, chest-fed machines.
local companion = require("scripts.companion")
local slices = require("scripts.slices")

local M = {}

local CRAFTERS = { "assembling-machine", "furnace", "lab", "rocket-silo" }
local STATUS = nil
local function status_name(e)
  if not STATUS then
    STATUS = {}
    for k, v in pairs(defines.entity_status) do STATUS[v] = k end
  end
  local s = nil
  pcall(function() s = e.status end)
  return s and (STATUS[s] or tostring(s)) or "unknown"
end

local function recipe_of(e)
  local r = nil
  pcall(function() r = e.get_recipe() end)
  if not r and e.type == "furnace" then
    pcall(function()
      local pr = e.previous_recipe
      if pr then
        local n = pr.name
        if type(n) ~= "string" then n = n.name end
        r = prototypes.recipe[n]
      end
    end)
  end
  return r
end

local function r1(v) return math.floor(v * 10 + 0.5) / 10 end

local function clusters(list, gap)
  local floor, abs = math.floor, math.abs
  local n = #list
  local parent = {}
  for i = 1, n do parent[i] = i end
  local function find(i)
    while parent[i] ~= i do parent[i] = parent[parent[i]]; i = parent[i] end
    return i
  end
  -- grid bucketing keeps this near-linear
  local cell = {}
  for i, m in ipairs(list) do
    local k = floor(m.x / gap) * 65536 + floor(m.y / gap)
    cell[k] = cell[k] or {}
    table.insert(cell[k], i)
  end
  for i, m in ipairs(list) do
    local cx, cy = floor(m.x / gap), floor(m.y / gap)
    for dx = -1, 1 do
      for dy = -1, 1 do
        for _, j in ipairs(cell[(cx + dx) * 65536 + cy + dy] or {}) do
          if j > i then
            local o = list[j]
            if abs(m.x - o.x) <= gap and abs(m.y - o.y) <= gap then parent[find(i)] = find(j) end
          end
        end
      end
    end
  end
  local groups = {}
  for i = 1, n do
    local r = find(i)
    groups[r] = groups[r] or {}
    table.insert(groups[r], list[i])
  end
  local out = {}
  for _, g in pairs(groups) do
    local x1, y1, x2, y2 = math.huge, math.huge, -math.huge, -math.huge
    local what, st = {}, {}
    for _, m in ipairs(g) do
      x1, y1 = math.min(x1, m.x), math.min(y1, m.y)
      x2, y2 = math.max(x2, m.x), math.max(y2, m.y)
      what[m.what] = (what[m.what] or 0) + 1
      st[m.status] = (st[m.status] or 0) + 1
    end
    out[#out + 1] = { x1 = r1(x1), y1 = r1(y1), x2 = r1(x2), y2 = r1(y2), count = #g, what = what, status = st }
  end
  table.sort(out, function(a, b) if a.y1 ~= b.y1 then return a.y1 < b.y1 end return a.x1 < b.x1 end)
  return out
end

-- One inserter: a machine it feeds out of a chest, added to `out`.
local function chest_fed(out, i)
    local pt, dt = nil, nil
    pcall(function() pt, dt = i.pickup_target, i.drop_target end)
    if pt and dt and (pt.type == "container" or pt.type == "logistic-container")
      and (dt.type == "assembling-machine" or dt.type == "furnace" or dt.type == "lab") then
      local r = recipe_of(dt)
      out[#out + 1] = { name = dt.name, x = dt.position.x, y = dt.position.y, recipe = r and r.name,
        chest = pt.name, cx = pt.position.x, cy = pt.position.y }
    end
end

local CRAFTER_SET = {}
for _, t in ipairs(CRAFTERS) do CRAFTER_SET[t] = true end
local GENERATORS = { generator = true, reactor = true, boiler = true, ["solar-panel"] = true, accumulator = true,
  ["burner-generator"] = true }

function M.factory_overview(params, job)
  job = slices.job(job)
  local c = job:view(companion.require_companion())
  local surface, force = c.surface, c.force
  local gap = math.max(2, math.min(tonumber(params.gap) or 7, 30))

  local acc = job:state("acc", function()
    return { crafters = {}, drills = {}, dead = {}, unpowered = {}, no_power = 0, gens = {}, chest_fed = {} }
  end)
  local NO_POWER = defines.entity_status.no_power
  job:sweep("own", { surface = surface, filter = { force = force }, cost = 4, visit = function(e, p)
    local t = e.type
    if CRAFTER_SET[t] then
      job:spend(6)
      local r = recipe_of(e)
      acc.crafters[#acc.crafters + 1] = { x = p.x, y = p.y, what = r and r.name or e.name, status = status_name(e) }
    elseif t == "mining-drill" then
      job:spend(6)
      local res = nil
      pcall(function() if e.mining_target then res = e.mining_target.name end end)
      local st = status_name(e)
      acc.drills[#acc.drills + 1] = { x = p.x, y = p.y, what = res or "nothing", status = st }
      if st == "no_minable_resources" then acc.dead[#acc.dead + 1] = { name = e.name, x = p.x, y = p.y } end
    elseif t == "inserter" then
      job:spend(6)
      chest_fed(acc.chest_fed, e)
    elseif GENERATORS[t] then
      acc.gens[e.name] = (acc.gens[e.name] or 0) + 1
    end
    local st = nil
    pcall(function() st = e.status end)
    if st == NO_POWER then
      acc.no_power = acc.no_power + 1
      if #acc.unpowered < 15 then acc.unpowered[#acc.unpowered + 1] = { name = e.name, x = p.x, y = p.y } end
    end
  end })
  local blocks = job:once("blocks", 3 * #acc.crafters, function() return clusters(acc.crafters, gap) end)
  local mining = job:once("mining", 4 * #acc.drills, function() return clusters(acc.drills, 12) end)
  return {
    gap = gap,
    blocks = blocks,
    mining = mining,
    chest_fed = acc.chest_fed,
    dead_drills = acc.dead,
    no_power = acc.no_power, unpowered = acc.unpowered,
    generators = acc.gens,
  }
end

local function per_min(e, r)
  local speed = 1
  pcall(function() speed = e.crafting_speed end)
  local energy = r.energy or 1
  if energy <= 0 then energy = 1 end
  return speed * 60 / energy -- crafts per minute
end

local function amount(p)
  local a = p.amount
  if not a then a = ((p.amount_min or 0) + (p.amount_max or 0)) / 2 end
  return a * (p.probability or 1)
end

function M.area_report(params, job)
  job = slices.job(job)
  local c = job:view(companion.require_companion())
  local surface, force = c.surface, c.force
  local x1, y1, x2, y2 = tonumber(params.x1), tonumber(params.y1), tonumber(params.x2), tonumber(params.y2)
  if not (x1 and y1 and x2 and y2) then error("area_report needs x1, y1, x2, y2") end
  if x1 > x2 then x1, x2 = x2, x1 end
  if y1 > y2 then y1, y2 = y2, y1 end
  if (x2 - x1) > 300 or (y2 - y1) > 300 then error("area too large (max 300 x 300 tiles)") end
  local area = { { x1, y1 }, { x2, y2 } }

  local acc = job:state("acc", function() return { by = {}, flows = {}, crossings = {}, chest_fed = {} } end)
  local by, flows = acc.by, acc.flows
  local box = { x1, y1, x2, y2 }
  local function flow(name, v)
    flows[name] = flows[name] or { made = 0, used = 0 }
    if v > 0 then flows[name].made = flows[name].made + v else flows[name].used = flows[name].used - v end
  end
  job:sweep("crafters", { surface = surface, box = box, cost = 25,
    filter = { force = force, type = { "assembling-machine", "furnace", "rocket-silo" } }, visit = function(e)
    local r = recipe_of(e)
    local key = (r and r.name or "no recipe") .. " @ " .. e.name
    local g = by[key]
    if not g then g = { recipe = r and r.name, machine = e.name, count = 0, status = {}, crafts = 0 }; by[key] = g end
    g.count = g.count + 1
    local st = status_name(e)
    g.status[st] = (g.status[st] or 0) + 1
    if r then
      local cpm = per_min(e, r)
      g.crafts = g.crafts + cpm
      for _, p in pairs(r.products) do flow(p.name, cpm * amount(p)) end
      for _, i in pairs(r.ingredients) do flow(i.name, -cpm * i.amount) end
    end
  end })
  job:sweep("drills", { surface = surface, box = box, cost = 25, filter = { force = force, type = "mining-drill" },
    visit = function(e)
    local res, mpm = nil, 0
    pcall(function()
      if e.mining_target then
        res = e.mining_target.name
        local mt = e.mining_target.prototype.mineable_properties.mining_time or 1
        mpm = e.prototype.mining_speed * 60 / mt
      end
    end)
    local key = (res or "nothing") .. " @ " .. e.name
    local g = by[key]
    if not g then g = { recipe = "mining " .. (res or "nothing"), machine = e.name, count = 0, status = {}, crafts = 0 }; by[key] = g end
    g.count = g.count + 1
    local st = status_name(e)
    g.status[st] = (g.status[st] or 0) + 1
    if res then
      g.crafts = g.crafts + mpm
      pcall(function()
        for _, p in pairs(e.mining_target.prototype.mineable_properties.products) do flow(p.name, mpm * amount(p)) end
      end)
    end
  end })
  -- counting is cheap: the game does it without handing anything to Lua
  local count_us = 100 + (x2 - x1) * (y2 - y1) / 30
  local labs = job:once("labs", count_us, function()
    return surface.count_entities_filtered({ force = force, area = area, type = "lab" })
  end)
  local ghosts = job:once("ghosts", count_us, function()
    return surface.count_entities_filtered({ force = force, area = area, type = "entity-ghost" })
  end)
  local to_remove = job:once("to_remove", count_us, function()
    local n = 0
    pcall(function() n = surface.count_entities_filtered({ area = area, to_be_deconstructed = true }) end)
    return n
  end)

  -- belts crossing the border: a belt inside whose front tile is outside
  -- (leaves) or whose back tile is outside and holds a belt facing in (enters)
  local DX = { [0] = 0, [4] = 1, [8] = 0, [12] = -1 }
  local DY = { [0] = -1, [4] = 0, [8] = 1, [12] = 0 }
  local function inside(x, y) return x >= x1 and x <= x2 and y >= y1 and y <= y2 end
  local crossings = acc.crossings
  job:sweep("belts", { surface = surface, box = box, cost = 4,
    filter = { force = force, type = { "transport-belt", "underground-belt" } }, visit = function(b, p)
    local d = b.direction
    local px, py = p.x, p.y
    local fx, fy = px + (DX[d] or 0), py + (DY[d] or 0)
    local bx, by_ = px - (DX[d] or 0), py - (DY[d] or 0)
    local kind = nil
    if not inside(fx, fy) then kind = "leaves" elseif not inside(bx, by_) then kind = "enters" end
    if b.type == "underground-belt" then
      pcall(function()
        local o = b.underground_belt_neighbour or b.neighbours
        if o and not inside(o.position.x, o.position.y) then
          kind = (b.belt_to_ground_type == "input") and "leaves (underground)" or "enters (underground)"
        elseif o then kind = nil end
      end)
    end
    if kind then
      local items = {}
      pcall(function()
        for li = 1, 2 do
          for _, it in ipairs(b.get_transport_line(li).get_contents()) do items[it.name] = (items[it.name] or 0) + it.count end
        end
      end)
      if kind:find("enters") then
        -- only if something actually feeds it from outside (a belt behind)
        local feeder = surface.find_entities_filtered({ position = { bx, by_ }, radius = 0.3, type = { "transport-belt", "underground-belt", "splitter" } })[1]
        if not feeder and b.type ~= "underground-belt" then kind = nil end
      end
      if kind then
        crossings[#crossings + 1] = { kind = kind, x = px, y = py, dir = d, items = items }
      end
    end
  end })
  job:sweep("inserters", { surface = surface, box = box, cost = 8, filter = { force = force, type = "inserter" },
    visit = function(e) chest_fed(acc.chest_fed, e) end })

  local groups = {}
  for _, g in pairs(by) do groups[#groups + 1] = g end
  table.sort(groups, function(a, b) return a.count > b.count end)
  local fl = {}
  for name, f in pairs(flows) do fl[#fl + 1] = { item = name, made = f.made, used = f.used } end
  table.sort(fl, function(a, b) return math.abs(a.made - a.used) > math.abs(b.made - b.used) end)
  return { x1 = x1, y1 = y1, x2 = x2, y2 = y2, groups = groups, flows = fl, labs = labs, ghosts = ghosts, to_remove = to_remove,
    crossings = crossings, chest_fed = acc.chest_fed }
end

return M
