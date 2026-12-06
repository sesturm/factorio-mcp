-- Rail geometry for route_rail (Factorio 2.x ground rails, base game).
-- Pure Lua, no game API: tests/mod/rail_route_test.lua runs it offline.
--
-- 2.x rails sit on a 2x2 grid. A cardinal straight-rail is centred on odd
-- coordinates (x, y) and joins its neighbours at (x, y±1) or (x±1, y). A 90°
-- turn with the smallest radius is four pieces: curved-rail-a, curved-rail-b,
-- curved-rail-b, curved-rail-a (0° → 22.5° → 45° → 67.5° → 90°). It reaches
-- 13 tiles along each arm from the corner (the crossing point of the two
-- track centre lines), so the first straight rail of an arm is centred 14
-- tiles from the corner. Measured in game on the Kohlebahn curve at corner
-- (-121, -123) (arms east and north) and on a test surface for every
-- direction of every rail type (rail-end positions via get_rail_end).
local M = {}

M.UNIT = { [0] = { 0, -1 }, [4] = { 1, 0 }, [8] = { 0, 1 }, [12] = { -1, 0 } }
M.DIR_NAME = { [0] = "north", [4] = "east", [8] = "south", [12] = "west" }
M.TURN_REACH = 13   -- a turn ends 13 tiles from its corner along each arm
M.ARM_START = 14    -- first straight rail centre on an arm, from the corner
M.MAX_PIECES = 1000

-- The corner with arms east (4) and north (0), offsets from the corner, in
-- order from the east arm to the north arm. Other corners are this one turned
-- clockwise by quarter turns: offsets (dx, dy) -> (-dy, dx), direction + 4.
local CORNER_EN = {
  { name = "curved-rail-a", dx = 11, dy = 0, dir = 14 },
  { name = "curved-rail-b", dx = 6, dy = -2, dir = 14 },
  { name = "curved-rail-b", dx = 2, dy = -6, dir = 8 },
  { name = "curved-rail-a", dx = 0, dy = -11, dir = 8 },
}

-- Rail-end offsets from the entity position for directions 0 and 2; the
-- other six directions are these turned by quarter turns (direction d =
-- base + 4k). Used for footprints (trees to fell, blockers).
local ENDS = {
  ["straight-rail"] = { [0] = { { 0, -1 }, { 0, 1 } }, [2] = { { -1, 1 }, { 1, -1 } } },
  ["half-diagonal-rail"] = { [0] = { { 1, 2 }, { -1, -2 } }, [2] = { { -1, 2 }, { 1, -2 } } },
  ["curved-rail-a"] = { [0] = { { 0, 2 }, { -1, -3 } }, [2] = { { 0, 2 }, { 1, -3 } } },
  ["curved-rail-b"] = { [0] = { { 1, 2 }, { -2, -2 } }, [2] = { { -1, 2 }, { 2, -2 } } },
}
M.ENDS = ENDS

local function rot(dx, dy, k)
  for _ = 1, k % 4 do dx, dy = -dy, dx end
  return dx, dy
end
M.rot = rot

-- The rail's two end points (map coordinates).
function M.ends(name, pos, direction)
  local t = ENDS[name]
  if not t then return nil end
  local d = math.floor(tonumber(direction) or 0) % 16
  d = d - d % 2 -- rails have 8 directions; odd values act like the even one below
  local base = t[d % 4]
  local k = math.floor(d / 4)
  local out = {}
  for i, e in ipairs(base) do
    local dx, dy = rot(e[1], e[2], k)
    out[i] = { x = pos.x + dx, y = pos.y + dy }
  end
  return out
end

-- Axis-aligned box around a rail piece: its centre and both ends, grown by
-- `margin` (rail ties reach ~0.7 tiles from the centre line). nil for
-- non-rail names.
function M.footprint(name, pos, direction, margin)
  local ends = M.ends(name, pos, direction)
  if not ends then return nil end
  margin = margin or 0.8
  local x1, y1, x2, y2 = pos.x, pos.y, pos.x, pos.y
  for _, e in ipairs(ends) do
    x1, y1 = math.min(x1, e.x), math.min(y1, e.y)
    x2, y2 = math.max(x2, e.x), math.max(y2, e.y)
  end
  return { { x1 - margin, y1 - margin }, { x2 + margin, y2 + margin } }
end

-- The four curve pieces of the corner at (cx, cy) joining arms a1 and a2
-- (directions from the corner along each arm), ordered from arm `from_arm`.
function M.corner_pieces(cx, cy, from_arm, to_arm)
  for k = 0, 3 do
    local e, n = (4 + 4 * k) % 16, (4 * k) % 16
    local fwd = (from_arm == e and to_arm == n)
    if fwd or (from_arm == n and to_arm == e) then
      local out = {}
      for i = 1, 4 do
        local p = CORNER_EN[fwd and i or (5 - i)]
        local dx, dy = rot(p.dx, p.dy, k)
        out[i] = { name = p.name, x = cx + dx, y = cy + dy, direction = (p.dir + 4 * k) % 16, kind = "curve" }
      end
      return out
    end
  end
  return nil
end

local function is_odd_int(v)
  return type(v) == "number" and v == math.floor(v) and v % 2 == 1
end

local function nearest_odd(v)
  local f = math.floor(v)
  if f % 2 == 1 then return f end
  return f + 1
end

local function heading(a, b)
  if a.x == b.x and b.y < a.y then return 0 end
  if a.y == b.y and b.x > a.x then return 4 end
  if a.x == b.x and b.y > a.y then return 8 end
  if a.y == b.y and b.x < a.x then return 12 end
  return nil
end

local function fmt(p) return string.format("(%g, %g)", p.x, p.y) end

-- Waypoints {{x=,y=}...} -> {pieces = {{name, x, y, direction, kind}...},
-- corners = {{x, y, from, to}}, start_heading, end_heading} or nil, reason.
-- Waypoints are track centre points on the rail grid (odd x and y): the
-- first and last are the centres of the end rails, the ones between are
-- corners. Consecutive waypoints share x or y; each corner turns 90°.
function M.plan(waypoints)
  if type(waypoints) ~= "table" or #waypoints < 2 then
    return nil, "give at least 2 waypoints: start, any corners, end"
  end
  local pts = {}
  for i, w in ipairs(waypoints) do
    local x, y = tonumber(w.x or w[1]), tonumber(w.y or w[2])
    if not x or not y then return nil, string.format("waypoint %d needs x and y", i) end
    if not is_odd_int(x) or not is_odd_int(y) then
      return nil, string.format("waypoint %d (%g, %g) is off the rail grid: rails sit on a 2x2 grid with track "
        .. "centres on ODD coordinates (like the existing track, e.g. (-51, -123)) — try (%d, %d)",
        i, x, y, nearest_odd(x), nearest_odd(y))
    end
    pts[i] = { x = x, y = y }
  end
  -- headings; drop waypoints that don't turn
  local legs = {}
  for i = 1, #pts - 1 do
    local h = heading(pts[i], pts[i + 1])
    if not h then
      if pts[i].x == pts[i + 1].x and pts[i].y == pts[i + 1].y then
        return nil, string.format("waypoints %d and %d are the same point %s", i, i + 1, fmt(pts[i]))
      end
      return nil, string.format("waypoints %d %s and %d %s are not in a straight line along x or y — "
        .. "route_rail lays straight legs with 90° corners; add a corner waypoint, e.g. (%g, %g)",
        i, fmt(pts[i]), i + 1, fmt(pts[i + 1]), pts[i + 1].x, pts[i].y)
    end
    local prev = legs[#legs]
    if prev and prev.h == h then
      prev.b = pts[i + 1]
    else
      if prev and (prev.h + 8) % 16 == h then
        return nil, string.format("the track reverses at waypoint %d %s — a train can't turn back there", i, fmt(pts[i]))
      end
      legs[#legs + 1] = { a = pts[i], b = pts[i + 1], h = h }
    end
  end

  local pieces, corners = {}, {}
  for li, leg in ipairs(legs) do
    local u = M.UNIT[leg.h]
    local len = math.abs(leg.b.x - leg.a.x) + math.abs(leg.b.y - leg.a.y)
    local s = (li > 1) and M.ARM_START or 0
    local e = (li < #legs) and M.ARM_START or 0
    local need = (li > 1 and li < #legs) and 2 * M.TURN_REACH or ((li > 1 or li < #legs) and M.ARM_START or 0)
    if len < need then
      local what = (li > 1 and li < #legs) and "between two corners" or "between an end and a corner"
      return nil, string.format("the leg %s -> %s is %d tiles long; %s it needs at least %d (a 90° turn takes %d "
        .. "tiles along each arm)", fmt(leg.a), fmt(leg.b), len, what, need, M.TURN_REACH)
    end
    local sdir = (leg.h == 0 or leg.h == 8) and 0 or 4
    local count = math.floor((len - s - e) / 2) + 1
    if li > 1 and li < #legs then count = math.floor((len - 2 * M.TURN_REACH) / 2) end
    for j = 0, count - 1 do
      local t = s + 2 * j
      pieces[#pieces + 1] = { name = "straight-rail", x = leg.a.x + u[1] * t, y = leg.a.y + u[2] * t,
        direction = sdir, kind = "straight", leg = li }
    end
    local nxt = legs[li + 1]
    if nxt then
      local c = leg.b
      local cp = M.corner_pieces(c.x, c.y, (leg.h + 8) % 16, nxt.h)
      corners[#corners + 1] = { x = c.x, y = c.y, from = leg.h, to = nxt.h,
        turn = ((nxt.h - leg.h) % 16 == 4) and "right" or "left" }
      for _, p in ipairs(cp) do
        p.corner = #corners
        pieces[#pieces + 1] = p
      end
    end
    if #pieces > M.MAX_PIECES then
      return nil, string.format("more than %d rail pieces — split the route", M.MAX_PIECES)
    end
  end
  return { pieces = pieces, corners = corners, legs = legs, start_heading = legs[1].h, end_heading = legs[#legs].h,
    first = pts[1], last = pts[#pts] }
end

-- Train stop beside the rail centred at `rail` for trains travelling
-- `travel` (0/4/8/12): on the right-hand side, 2 tiles from the centre line,
-- facing the travel direction (as the base game places it).
function M.stop_for(rail, travel)
  local u = M.UNIT[travel]
  local rx, ry = -u[2], u[1] -- right of the travel direction (y grows south)
  return { name = "train-stop", x = rail.x + 2 * rx, y = rail.y + 2 * ry, direction = travel, kind = "stop" }
end

-- Rail signal beside the straight rail `rail` ({x, y, direction 0 or 4}) for
-- trains travelling `travel` (0/4/8/12 along the rail): on the right-hand
-- side, 1.5 tiles from the centre line, facing the oncoming trains
-- (travel + 8), at the tile centre nearest `along` (the coordinate along the
-- track). Measured in game: on an east-west rail a signal on the north side
-- faces east and holds westbound trains. nil if travel crosses the rail.
function M.signal_for(rail, travel, along)
  local axis = (math.floor(tonumber(rail.direction) or 0) % 8 == 0) and 0 or 4
  if travel ~= axis and travel ~= (axis + 8) % 16 then return nil end
  local u = M.UNIT[travel]
  local rx, ry = -u[2], u[1] -- right of the travel direction (y grows south)
  local a = math.floor(tonumber(along) or ((axis == 0) and rail.y or rail.x)) + 0.5
  local x, y
  if axis == 0 then x, y = rail.x + 1.5 * rx, a else x, y = a, rail.y + 1.5 * ry end
  return { x = x, y = y, direction = (travel + 8) % 16, side = M.DIR_NAME[(travel + 4) % 16] }
end

return M
