-- Area parameters shared by the query tools (0.3.5): either a rectangle
-- {x1, y1, x2, y2} or a circle {x, y, radius}; without either, a circle of
-- `default_radius` around the character. Returns a table with the bounding
-- box (for find_entities_filtered), the centre, and contains(pos) for the
-- exact shape.
local slices = require("scripts.slices")

local M = {}

-- opts: { default_radius, max_radius, max_side, what }
function M.parse(params, c, opts)
  opts = opts or {}
  local what = opts.what or "this query"
  local x1, y1, x2, y2 = tonumber(params.x1), tonumber(params.y1), tonumber(params.x2), tonumber(params.y2)
  local a = {}
  if x1 or y1 or x2 or y2 then
    if not (x1 and y1 and x2 and y2) then error(what .. ": give all of x1, y1, x2, y2 (or x, y, radius)") end
    if x1 > x2 then x1, x2 = x2, x1 end
    if y1 > y2 then y1, y2 = y2, y1 end
    local max_side = opts.max_side or 1000
    if (x2 - x1) > max_side or (y2 - y1) > max_side then
      error(string.format("%s: area too large (max %d x %d tiles)", what, max_side, max_side))
    end
    a.x1, a.y1, a.x2, a.y2 = x1, y1, x2, y2
    a.center = { x = (x1 + x2) / 2, y = (y1 + y2) / 2 }
    a.contains = function(p) return p.x >= x1 and p.x <= x2 and p.y >= y1 and p.y <= y2 end
    a.shape = "rect"
  else
    local x, y = tonumber(params.x), tonumber(params.y)
    if (x == nil) ~= (y == nil) then error(what .. ": give both x and y, or neither") end
    local center = x and { x = x, y = y } or { x = c.position.x, y = c.position.y }
    local r = tonumber(params.radius) or opts.default_radius or 64
    local max_r = opts.max_radius or 500
    if r <= 0 then error(what .. ": radius must be positive") end
    if r > max_r then error(string.format("%s: radius too large (max %d tiles)", what, max_r)) end
    a.x1, a.y1, a.x2, a.y2 = center.x - r, center.y - r, center.x + r, center.y + r
    a.center = center
    a.radius = r
    local r2 = r * r
    a.contains = function(p)
      local dx, dy = p.x - center.x, p.y - center.y
      return dx * dx + dy * dy <= r2
    end
    a.shape = "circle"
  end
  a.box = { { a.x1, a.y1 }, { a.x2, a.y2 } }
  return a
end

-- The area as plain data for the reply.
function M.describe(a)
  local out = { x1 = a.x1, y1 = a.y1, x2 = a.x2, y2 = a.y2, shape = a.shape }
  if a.radius then out.center = { x = a.center.x, y = a.center.y }; out.radius = a.radius end
  return out
end

function M.distance(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return math.sqrt(dx * dx + dy * dy)
end

-- Clustering of points {x, y}: points closer than `gap` (Chebyshev) end up in
-- one group. Grid-bucketed, near-linear. on_group gets each group as an array
-- of indices (ascending). Runs through a job (scripts/slices.lua), so a long
-- list is spread over ticks.
function M.cluster_sliced(job, key, points, gap, on_group)
  local floor, abs = math.floor, math.abs
  local st = job:state(key, function() return { cells = {}, cx = {}, cy = {}, of = {}, groups = {} } end)
  local cells, of, groups = st.cells, st.of, st.groups
  job:range(key .. ".bucket", 1, #points, 1, function(i)
    local p = points[i]
    local cx, cy = floor(p.x / gap), floor(p.y / gap)
    st.cx[i], st.cy[i] = cx, cy
    local k = cx * 1048576 + cy
    local list = cells[k]
    if not list then list = {}; cells[k] = list end
    list[#list + 1] = i
  end)
  -- flood fill from every point not in a group yet; st.g is the group being
  -- filled, st.at its next frontier entry
  st.i = st.i or 1
  while st.i <= #points do
    local g = st.g
    if not g then
      job:check()
      local i = st.i
      while i <= #points and of[i] do i = i + 1 end
      st.i = i
      if i > #points then break end
      g = { i }
      groups[#groups + 1] = g
      of[i] = #groups
      st.g, st.at = g, 1
    end
    while st.at <= #g do
      if st.at % 16 == 0 then job:check() end
      local a = g[st.at]
      st.at = st.at + 1
      local pa = points[a]
      job:spend(5)
      for dx = -1, 1 do
        for dy = -1, 1 do
          local list = cells[(st.cx[a] + dx) * 1048576 + st.cy[a] + dy]
          if list then
            for _, b in ipairs(list) do
              if not of[b] then
                local pb = points[b]
                if abs(pb.x - pa.x) <= gap and abs(pb.y - pa.y) <= gap then
                  of[b] = #groups
                  g[#g + 1] = b
                end
              end
            end
          end
        end
      end
    end
    st.g = nil
  end
  job:each(key .. ".groups", 5, function() return groups end, function(g)
    job:spend(#g)
    table.sort(g)
    on_group(g)
  end)
end

-- The same at once, as a list of groups (short lists).
function M.cluster(points, gap)
  local out = {}
  M.cluster_sliced(slices.job(), "c", points, gap, function(g) out[#out + 1] = g end)
  return out
end

return M
