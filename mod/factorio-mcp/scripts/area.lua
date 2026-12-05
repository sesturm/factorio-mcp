-- Area parameters shared by the query tools (0.3.5): either a rectangle
-- {x1, y1, x2, y2} or a circle {x, y, radius}; without either, a circle of
-- `default_radius` around the character. Returns a table with the bounding
-- box (for find_entities_filtered), the centre, and contains(pos) for the
-- exact shape.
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

-- Union-find clustering of points {x, y}: points closer than `gap` (Chebyshev)
-- end up in one group. Grid-bucketed, near-linear. Returns arrays of indices.
function M.cluster(points, gap)
  local n = #points
  local parent = {}
  for i = 1, n do parent[i] = i end
  local function find(i)
    while parent[i] ~= i do parent[i] = parent[parent[i]]; i = parent[i] end
    return i
  end
  local cells = {}
  local function ck(cx, cy) return cx .. "," .. cy end
  for i, p in ipairs(points) do
    local k = ck(math.floor(p.x / gap), math.floor(p.y / gap))
    local list = cells[k]
    if not list then list = {}; cells[k] = list end
    list[#list + 1] = i
  end
  for i, p in ipairs(points) do
    local cx, cy = math.floor(p.x / gap), math.floor(p.y / gap)
    for dx = -1, 1 do
      for dy = -1, 1 do
        local list = cells[ck(cx + dx, cy + dy)]
        if list then
          for _, j in ipairs(list) do
            if j > i then
              local q = points[j]
              if math.abs(q.x - p.x) <= gap and math.abs(q.y - p.y) <= gap then
                local ri, rj = find(i), find(j)
                if ri ~= rj then parent[ri] = rj end
              end
            end
          end
        end
      end
    end
  end
  local groups, by_root = {}, {}
  for i = 1, n do
    local r = find(i)
    local g = by_root[r]
    if not g then g = {}; by_root[r] = g; groups[#groups + 1] = g end
    g[#g + 1] = i
  end
  return groups
end

return M
