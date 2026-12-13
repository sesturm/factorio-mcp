-- Where a character can stand just outside an area (a footprint about to be
-- built on, or a building a character is stuck in). Shared by step_aside
-- (approach.lua), placement.make_room and the walker's escape (walk.lua).
-- No requires: every caller loads it, including test stubs.
local M = {}

-- Does a character at pos (its collision box is about 0.4 x 0.4 tiles)
-- overlap area {{x1, y1}, {x2, y2}}?
function M.inside(pos, area)
  local r = 0.25
  return pos.x + r > area[1][1] and pos.x - r < area[2][1] and pos.y + r > area[1][2] and pos.y - r < area[2][2]
end

-- The nearest free spot right beside one of the area's four sides (the side
-- `near` is closest to first), or nil when every side is blocked. `accept`
-- (optional) can turn a found spot down.
function M.outside(surface, area, near, accept)
  local cx, cy = (area[1][1] + area[2][1]) / 2, (area[1][2] + area[2][2]) / 2
  local candidates = {
    { cx, area[2][2] + 0.7 }, { cx, area[1][2] - 0.7 }, { area[2][1] + 0.7, cy }, { area[1][1] - 0.7, cy },
  }
  table.sort(candidates, function(a, b)
    return (a[1] - near.x) ^ 2 + (a[2] - near.y) ^ 2 < (b[1] - near.x) ^ 2 + (b[2] - near.y) ^ 2
  end)
  for _, cand in ipairs(candidates) do
    local free = surface.find_non_colliding_position("character", { x = cand[1], y = cand[2] }, 2, 0.25)
    if free and not M.inside(free, area) and (not accept or accept(free)) then return free end
  end
  return nil
end

return M
