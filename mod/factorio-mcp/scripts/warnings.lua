-- map_warnings: the map screen's warning icons, as one punch list — every
-- machine of the character's force on charted ground whose status is a
-- problem (analyze.lua's classification), grouped by problem with positions.
-- analyze_factory does this for a radius around the character; this sweeps
-- everything the force has charted, the way the map view shows a player.
--
-- Fairness: only entities on KNOWN ground (explored by the force's agent
-- characters or charted by the force) are reported — exactly what the map UI
-- renders. Idle-but-healthy states (an inserter waiting for items) are not
-- warnings and are skipped.
--
-- Optional params (0.3.7; without any of them the reply is unchanged):
--   x1,y1,x2,y2 | x,y,radius  only machines inside this area (distances then
--                             count from its centre instead of the character)
--   group = "<problem>"       only this group (the others as counts in
--                             `others`), its positions paged by offset/limit
--   limit                     positions per group (0 = counts only)
--   cell = <tiles>            per group, counts per map square of that size
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local analyze = require("scripts.analyze")
local area = require("scripts.area")
local slices = require("scripts.slices")

local M = {}

local MAX_ENTITIES_PER_GROUP = 60
local MAX_IDLE_ENTITIES = 20
local MAX_LIMIT = 500 -- positions per group and page on request
local MAX_CELLS = 40 -- area squares listed per group, the rest counted

-- Not warning icons (the map shows nothing for these), but the fleet's
-- "starved-but-powered" class: an inserter with nothing to pick up. Reported
-- in its own clearly-labelled section, never merged into the problem groups.
local IDLE_STATUSES = { waiting_for_source_items = true }

local function round1(v)
  return math.floor(v * 10 + 0.5) / 10
end

function M.map_warnings(params, job)
  job = slices.job(job)
  local c = job:view(companion.require_companion())
  local surface, force = c.surface, c.force

  local status_names = analyze.status_names()

  params = params or {}
  local a
  for _, k in ipairs({ "x1", "y1", "x2", "y2", "x", "y", "radius" }) do
    if params[k] ~= nil then
      a = area.parse(params, c, { default_radius = 64, max_radius = 1000, max_side = 2000, what = "map_warnings" })
      break
    end
  end
  local origin = a and a.center or c.position
  local only = params.group
  if only ~= nil then only = tostring(only) end
  local offset = math.max(0, math.floor(tonumber(params.offset) or 0))
  local limit = tonumber(params.limit)
  if limit ~= nil then limit = math.max(0, math.min(MAX_LIMIT, math.floor(limit))) end
  local cell = tonumber(params.cell)
  if cell ~= nil then
    cell = math.floor(cell)
    if cell < 8 or cell > 1024 then error("map_warnings: cell must be 8..1024 tiles") end
  end

  -- The whole surface (or the area), minus everything on uncharted ground
  -- (the mod must not learn it either). acc.idle = inserters with nothing to
  -- pick up: reported separately, last.
  local acc = job:state("acc", function() return { groups = {}, order = {}, checked = 0 } end)
  local groups, order = acc.groups, acc.order
  local function add_to(g, e, p)
    g.count = g.count + 1
    g.by_name[e.name] = (g.by_name[e.name] or 0) + 1
    g.entities[#g.entities + 1] = {
      name = e.name,
      x = round1(p.x),
      y = round1(p.y),
      _d = (p.x - origin.x) ^ 2 + (p.y - origin.y) ^ 2,
      _x = p.x, -- raw position for the squares; x, y are rounded for display
      _y = p.y,
    }
  end
  local function visit(e, p)
    if e.type ~= "character" then
      local ok, st = pcall(function() return e.status end)
      if ok and st ~= nil then
        acc.checked = acc.checked + 1
        local sname = status_names[st] or tostring(st)
        if analyze.PROBLEM_STATUSES[sname] and not analyze.WORKING[sname] then
          local g = groups[sname]
          if not g then
            g = { problem = sname, count = 0, by_name = {}, entities = {} }
            groups[sname] = g
            order[#order + 1] = g
          end
          add_to(g, e, p)
        elseif IDLE_STATUSES[sname] then
          if not acc.idle then
            acc.idle = { problem = sname, count = 0, by_name = {}, entities = {}, idle = true }
          end
          add_to(acc.idle, e, p)
        end
      end
    end
  end
  job:sweep("own", { surface = surface, filter = { force = force }, chunk_ok = vision.known_fn(surface, force),
    box = a and { a.x1, a.y1, a.x2, a.y2 }, contains = a and a.contains, visit = visit, cost = 3 })

  local total = job:once("total", 1, function()
    local n = 0
    for _, g in ipairs(order) do n = n + g.count end
    return n
  end)
  local function cells_of(g)
    local by, list = {}, {}
    for _, ent in ipairs(g.entities) do
      local cx, cy = math.floor(ent._x / cell), math.floor(ent._y / cell)
      local k = cx .. "," .. cy
      local q = by[k]
      if not q then
        q = { x1 = cx * cell, y1 = cy * cell, x2 = (cx + 1) * cell, y2 = (cy + 1) * cell, count = 0 }
        by[k] = q
        list[#list + 1] = q
      end
      q.count = q.count + 1
    end
    table.sort(list, function(p, q)
      if p.count ~= q.count then return p.count > q.count end
      if p.y1 ~= q.y1 then return p.y1 < q.y1 end
      return p.x1 < q.x1
    end)
    if #list > MAX_CELLS then
      g.cells_more = #list - MAX_CELLS
      for i = #list, MAX_CELLS + 1, -1 do list[i] = nil end
    end
    g.cells = list
  end
  local function finish(g, cap)
    table.sort(g.entities, function(p, q) return p._d < q._d end)
    if cell then cells_of(g) end
    local n = limit or cap
    local first = (only and offset or 0) + 1
    local page = {}
    for i = first, math.min(#g.entities, first + n - 1) do page[#page + 1] = g.entities[i] end
    local rest = #g.entities - (first - 1) - #page
    if rest > 0 then g.more = rest end
    if only and offset > 0 then g.offset = offset end
    for _, ent in ipairs(page) do ent._d, ent._x, ent._y = nil, nil, nil end
    g.entities = page
  end
  job:once("ranked", 10, function()
    table.sort(order, function(p, q)
      if p.count ~= q.count then return p.count > q.count end
      return p.problem < q.problem
    end)
    if acc.idle then
      order[#order + 1] = acc.idle -- always last, after the warning groups
    end
  end)

  local others
  if only then
    local kept = {}
    others = {}
    for _, g in ipairs(order) do
      if g.problem == only then kept[#kept + 1] = g else others[g.problem] = g.count end
    end
    order = kept
  end
  for k, g in ipairs(order) do
    job:once("finish" .. k, 5 + 2 * g.count, function()
      finish(g, g.idle and MAX_IDLE_ENTITIES or MAX_ENTITIES_PER_GROUP)
    end)
  end

  local out = {
    surface = surface.name,
    entities_checked = acc.checked,
    with_problems = total,
    groups = order,
  }
  if a then out.area = area.describe(a) end
  if only then
    out.group = only
    out.others = others
  end
  if limit then out.limit = limit end
  if cell then out.cell = cell end
  return out
end

return M
