-- enemy_overview (0.3.5): enemy nests grouped by place, with what they are
-- made of — spawners by type, worms by prototype (their real size and range),
-- units around them by type — plus evolution, peaceful mode, expansion and
-- the ranges of the worms against our turrets and the tank cannon.
--
-- Fog of war as for a player (scripts/vision.lua): spawners and worms show
-- wherever the chunk is known (they are on the map), moving units only where
-- the force sees them (a character's view or a radar-visible chunk).
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local area = require("scripts.area")
local slices = require("scripts.slices")

local M = {}

local NEST_GAP = 20        -- spawners/worms closer than this form one nest
local UNIT_REACH = 40      -- units this close to a nest's buildings belong to it
local ROAM_GAP = 16
local MAX_NESTS = 40
local NEAREST_RADIUS = 150

local function r1(v) return math.floor(v * 10 + 0.5) / 10 end

-- Max health of an enemy prototype, read live (the real strength; sizes are
-- prototypes, not guesses from names). 0 when unreadable.
function M.max_health(name)
  local hp = 0
  pcall(function()
    local p = prototypes.entity[name]
    if p then hp = p.get_max_health() end
  end)
  if hp == 0 then pcall(function() hp = prototypes.entity[name].max_health or 0 end) end
  return hp
end

function M.range(name, kind)
  local r = nil
  pcall(function()
    local p = (kind == "item") and prototypes.item[name] or prototypes.entity[name]
    if p and p.attack_parameters then r = p.attack_parameters.range end
  end)
  return r
end

local KIND_ORDER = { ["unit-spawner"] = 1, turret = 2, unit = 3 }

-- {name -> count} (+ the type of each name) -> array sorted spawners, worms,
-- units; strongest (max health) first within each kind.
function M.ranked(counts, types)
  local out = {}
  for name, n in pairs(counts) do
    out[#out + 1] = { name = name, count = n, type = types and types[name] or nil, max_health = M.max_health(name) }
  end
  table.sort(out, function(a, b)
    local ka, kb = KIND_ORDER[a.type] or 9, KIND_ORDER[b.type] or 9
    if ka ~= kb then return ka < kb end
    if a.max_health ~= b.max_health then return a.max_health > b.max_health end
    if a.count ~= b.count then return a.count > b.count end
    return a.name < b.name
  end)
  return out
end

local function counts_of(list)
  local t = {}
  for _, e in ipairs(list) do t[e.name] = (t[e.name] or 0) + 1 end
  return t
end

local WEAPONS = {
  { name = "gun-turret", kind = "entity" },
  { name = "laser-turret", kind = "entity" },
  { name = "flamethrower-turret", kind = "entity" },
  { name = "tank-cannon", kind = "item" },
  { name = "artillery-turret", kind = "entity" },
}

function M.enemy_overview(params, job)
  job = slices.job(job)
  local c = job:view(companion.require_companion())
  local surface, force = c.surface, c.force
  local a = area.parse(params, c, { default_radius = 320, max_radius = 1000, max_side = 2000, what = "enemy_overview" })
  local enemy = game.forces.enemy

  local out = { area = area.describe(a), you = { x = r1(c.position.x), y = r1(c.position.y) } }
  pcall(function() out.evolution = r1(enemy.get_evolution_factor(surface) * 1000) / 1000 end)
  if out.evolution == nil then pcall(function() out.evolution = enemy.evolution_factor end) end
  pcall(function() out.peaceful = surface.peaceful_mode end)
  if out.peaceful == nil then pcall(function() out.peaceful = game.peaceful_mode end) end
  pcall(function() out.expansion = game.map_settings.enemy_expansion.enabled end)

  -- plain records, not entities: a biter may die while the query is under way
  local acc = job:state("acc", function() return { static = {}, units = {} } end)
  local static, units = acc.static, acc.units
  local box, known, seen_by = { a.x1, a.y1, a.x2, a.y2 }, vision.known_fn(surface, force), {}
  local function rec(e, p) return { name = e.name, type = e.type, position = { x = p.x, y = p.y } } end
  job:sweep("static", { surface = surface, box = box, contains = a.contains, chunk_ok = known, cost = 8,
    filter = { force = enemy, type = { "unit-spawner", "turret" } },
    visit = function(e, p) static[#static + 1] = rec(e, p) end })
  job:sweep("units", { surface = surface, box = box, contains = a.contains, chunk_ok = known, cost = 6,
    filter = { force = enemy, type = "unit" }, visit = function(e, p)
      if vision.is_visible(surface, force, p, seen_by) then units[#units + 1] = rec(e, p) end
    end })

  -- nests: clusters of spawners and worms
  local nests = job:once("nests", 200 + 15 * #static, function()
  local pts = {}
  for i, e in ipairs(static) do pts[i] = { x = e.position.x, y = e.position.y } end
  local nests = {}
  for _, g in ipairs(area.cluster(pts, NEST_GAP)) do
    local members = {}
    local sx, sy = 0, 0
    local x1, y1, x2, y2 = math.huge, math.huge, -math.huge, -math.huge
    for _, i in ipairs(g) do
      local e = static[i]
      members[#members + 1] = e
      sx, sy = sx + e.position.x, sy + e.position.y
      x1, y1 = math.min(x1, e.position.x), math.min(y1, e.position.y)
      x2, y2 = math.max(x2, e.position.x), math.max(y2, e.position.y)
    end
    local center = { x = sx / #g, y = sy / #g }
    nests[#nests + 1] = { members = members, center = center, box = { x1 = x1, y1 = y1, x2 = x2, y2 = y2 }, units = {} }
  end
  return nests
  end)

  -- units: to the nearest nest within reach of its buildings, else roaming
  local roaming = job:state("roaming")
  job:each("assign", 2 + 0.3 * #nests, function() return units end, function(u)
    local best, bd = nil, nil
    for _, n in ipairs(nests) do
      local b = n.box
      local dx = math.max(b.x1 - u.position.x, 0, u.position.x - b.x2)
      local dy = math.max(b.y1 - u.position.y, 0, u.position.y - b.y2)
      local d = math.sqrt(dx * dx + dy * dy)
      if d <= UNIT_REACH and (not bd or d < bd) then best, bd = n, d end
    end
    if best then best.units[#best.units + 1] = u else roaming[#roaming + 1] = u end
  end)

  local spawn = { x = 0, y = 0 }
  pcall(function() local p = force.get_spawn_position(surface); if p then spawn = { x = p.x, y = p.y } end end)

  local worm_ranges, result = job:state("worm_ranges"), job:state("result")
  job:each("describe", 100, function() return nests end, function(n)
    local sp, wm, types = {}, {}, {}
    for _, e in ipairs(n.members) do
      types[e.name] = e.type
      if e.type == "unit-spawner" then sp[e.name] = (sp[e.name] or 0) + 1 else wm[e.name] = (wm[e.name] or 0) + 1 end
    end
    local worms = M.ranked(wm, types)
    local max_range = 0
    for _, w in ipairs(worms) do
      w.range = M.range(w.name, "entity")
      if w.range then
        worm_ranges[w.name] = w.range
        if w.range > max_range then max_range = w.range end
      end
    end
    local ut = {}
    for _, u in ipairs(n.units) do ut[u.name] = "unit" end
    -- units are visible when the nest's own chunk is in view
    local seen = false
    pcall(function()
      seen = #vision.filter_visible({ { valid = true, position = n.center } }, surface, force) > 0
    end)
    local nest = {
      center = { x = r1(n.center.x), y = r1(n.center.y) },
      bbox = { x1 = r1(n.box.x1), y1 = r1(n.box.y1), x2 = r1(n.box.x2), y2 = r1(n.box.y2) },
      spawners = M.ranked(sp, types),
      worms = worms,
      units = M.ranked(counts_of(n.units), ut),
      unit_count = #n.units,
      units_visible = seen or #n.units > 0,
      worm_range_max = max_range > 0 and max_range or nil,
      distance_character = math.floor(area.distance(n.center, c.position) + 0.5),
      distance_spawn = math.floor(area.distance(n.center, spawn) + 0.5),
    }
    local best, bd = slices.nearest(job, surface, n.center, NEAREST_RADIUS, { force = force },
      function(e) return e.type ~= "character" end)
    if best then nest.nearest_own = { name = best.name, x = r1(best.position.x), y = r1(best.position.y), distance = math.floor(bd + 0.5) } end
    result[#result + 1] = nest
  end)
  -- nothing below pauses any more
  table.sort(result, function(p, q) return p.distance_character < q.distance_character end)
  local shown = {}
  for i = 1, math.min(#result, MAX_NESTS) do shown[i] = result[i] end
  out.nests = shown
  out.more_nests = math.max(0, #result - #shown)

  -- roaming units (attack or expansion groups away from any nest)
  local rpts = {}
  for i, u in ipairs(roaming) do rpts[i] = { x = u.position.x, y = u.position.y } end
  local groups = {}
  for _, g in ipairs(area.cluster(rpts, ROAM_GAP)) do
    local list, sx, sy = {}, 0, 0
    local ut = {}
    for _, i in ipairs(g) do
      local u = roaming[i]
      list[#list + 1] = u
      ut[u.name] = "unit"
      sx, sy = sx + u.position.x, sy + u.position.y
    end
    local center = { x = sx / #g, y = sy / #g }
    groups[#groups + 1] = {
      center = { x = r1(center.x), y = r1(center.y) }, count = #g,
      units = M.ranked(counts_of(list), ut),
      distance_character = math.floor(area.distance(center, c.position) + 0.5),
    }
  end
  table.sort(groups, function(p, q) return p.distance_character < q.distance_character end)
  while #groups > 20 do table.remove(groups) end
  out.roaming = groups

  out.worm_ranges = worm_ranges
  local weapons = {}
  for _, w in ipairs(WEAPONS) do
    local r = M.range(w.name, w.kind)
    if r then weapons[#weapons + 1] = { name = w.name, range = r } end
  end
  out.weapons = weapons
  return out
end

return M
