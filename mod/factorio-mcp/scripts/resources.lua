-- resource_report (0.3.5): resource fields in an area, grouped by resource
-- and connected field. Only explored ground counts (fog of war, see
-- scripts/vision.lua). Per field: tiles, amount, centre, bounding box, our
-- drills on it, distance to the character; fluids (crude oil) as wells with
-- their yield.
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local area = require("scripts.area")

local M = {}

local ORE_GAP = 3      -- tiles of ore closer than this belong to one field
local FLUID_GAP = 40   -- oil wells closer than this belong to one field
local MAX_FIELDS = 60

local function r1(v) return math.floor(v * 10 + 0.5) / 10 end

function M.resource_report(params)
  local c = companion.require_companion()
  local surface, force = c.surface, c.force
  local a = area.parse(params, c, { default_radius = 64, max_radius = 500, max_side = 1000, what = "resource_report" })
  local want = type(params.name) == "string" and params.name ~= "" and params.name or nil

  local chunks = vision.known_chunks(surface, force, a.x1, a.y1, a.x2, a.y2)
  local total_chunks = (math.floor(a.x2 / 32) - math.floor(a.x1 / 32) + 1) * (math.floor(a.y2 / 32) - math.floor(a.y1 / 32) + 1)

  -- every resource entity once: a chunk owns the entities whose centre lies in it
  local by_name, protos = {}, {}
  for _, ch in ipairs(chunks) do
    local cx, cy = ch[1], ch[2]
    local bx1, by1 = math.max(cx * 32, a.x1), math.max(cy * 32, a.y1)
    local bx2, by2 = math.min(cx * 32 + 32, a.x2), math.min(cy * 32 + 32, a.y2)
    local filter = { area = { { bx1, by1 }, { bx2, by2 } }, type = "resource" }
    if want then filter.name = want end
    for _, e in ipairs(surface.find_entities_filtered(filter)) do
      local p = e.position
      if e.valid and math.floor(p.x / 32) == cx and math.floor(p.y / 32) == cy and a.contains(p) then
        local list = by_name[e.name]
        if not list then list = {}; by_name[e.name] = list; protos[e.name] = e.prototype end
        list[#list + 1] = { x = p.x, y = p.y, amount = e.amount or 0, e = e }
      end
    end
  end

  local fields, totals = {}, {}
  for name, list in pairs(by_name) do
    local proto = protos[name]
    local fluid = false
    pcall(function() fluid = proto.infinite_resource == true end)
    local groups = area.cluster(list, fluid and FLUID_GAP or ORE_GAP)
    for _, g in ipairs(groups) do
      local amount, sx, sy = 0, 0, 0
      local x1, y1, x2, y2 = math.huge, math.huge, -math.huge, -math.huge
      local tiles = {}
      for _, i in ipairs(g) do
        local t = list[i]
        amount = amount + t.amount
        sx, sy = sx + t.x, sy + t.y
        x1, y1 = math.min(x1, math.floor(t.x)), math.min(y1, math.floor(t.y))
        x2, y2 = math.max(x2, math.floor(t.x) + 1), math.max(y2, math.floor(t.y) + 1)
        tiles[math.floor(t.x) .. "," .. math.floor(t.y)] = true
      end
      local n = #g
      local cxm, cym = sx / n, sy / n
      local f = {
        name = name, kind = fluid and "fluid" or "solid",
        tiles = n, amount = amount,
        center = { x = r1(cxm), y = r1(cym) },
        bbox = { x1 = x1, y1 = y1, x2 = x2, y2 = y2 },
        distance = math.floor(area.distance({ x = cxm, y = cym }, c.position) + 0.5),
      }
      -- a field reaching the area border probably continues outside it
      if a.shape == "rect" then
        f.cut = (x1 <= a.x1 + 1) or (y1 <= a.y1 + 1) or (x2 >= a.x2 - 1) or (y2 >= a.y2 - 1)
      else
        f.cut = false
        for _, i in ipairs(g) do
          local t = list[i]
          if area.distance(t, a.center) >= a.radius - 1.5 then f.cut = true break end
        end
      end
      -- our drills mining this field
      local drills = 0
      for _, d in ipairs(surface.find_entities_filtered({
        area = { { x1 - 3, y1 - 3 }, { x2 + 3, y2 + 3 } }, type = "mining-drill", force = force,
      })) do
        local tgt = nil
        pcall(function() tgt = d.mining_target end)
        if tgt and tgt.valid ~= false and tgt.name == name
          and tiles[math.floor(tgt.position.x) .. "," .. math.floor(tgt.position.y)] then
          drills = drills + 1
        end
      end
      f.drills = drills
      if fluid then
        f.wells = n
        local normal, per_unit = 300000, 10
        pcall(function() normal = proto.normal_resource_amount or normal end)
        pcall(function()
          local mp = proto.mineable_properties
          local prod = mp.products and mp.products[1]
          per_unit = (prod and (prod.amount or prod.amount_max) or per_unit) / (mp.mining_time or 1)
        end)
        local frac = amount / normal
        f.yield_pct = r1(frac * 100)
        f.per_s = r1(frac * per_unit)
      end
      fields[#fields + 1] = f
      local t = totals[name]
      if not t then t = { amount = 0, tiles = 0, fields = 0, kind = f.kind }; totals[name] = t end
      t.amount, t.tiles, t.fields = t.amount + amount, t.tiles + n, t.fields + 1
      if fluid then t.yield_pct = r1((t.yield_pct or 0) + f.yield_pct); t.per_s = r1((t.per_s or 0) + f.per_s) end
    end
  end
  table.sort(fields, function(p, q)
    if p.amount ~= q.amount then return p.amount > q.amount end
    return p.distance < q.distance
  end)
  local out = {}
  for i = 1, math.min(#fields, MAX_FIELDS) do out[i] = fields[i] end
  return {
    area = area.describe(a), name = want,
    known_chunks = #chunks, unknown_chunks = math.max(0, total_chunks - #chunks),
    fields = out, more = math.max(0, #fields - #out), totals = totals,
    you = { x = r1(c.position.x), y = r1(c.position.y) },
  }
end

return M
