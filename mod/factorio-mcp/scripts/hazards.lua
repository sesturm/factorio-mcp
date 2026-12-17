-- Damaging ground fire around a character (#96): spitter and worm acid
-- puddles ("acid-splash-fire-*") and flames ("fire-flame") are all prototype
-- type "fire". Every fire counts as damaging: the damage of a fire prototype
-- isn't readable at runtime, and treating an unknown fire as harmless is the
-- unsafe guess. Perception follows the usual rule (vision.filter_perceivable):
-- another force's fire only while visible, our own (flamethrower) fire on
-- known ground. Shared by get_state, the damage event and the step-out guard.
local vision = require("scripts.vision")

local M = {}

M.SCAN_RADIUS = 8   -- tiles around the character that get_state reports
M.IN_RADIUS = 1.2   -- standing within this of a fire's centre counts as in it
M.CLEAR_RADIUS = 2  -- a tile to step to has no fire within this
local CHAR_HALF = 0.2
local MAX_LISTED = 10

local function round1(v) return math.floor(v * 2 + 0.5) / 2 end

-- A short name for the agent: "spitter acid", "worm acid", "acid" or "fire".
function M.label(name)
  name = tostring(name or "")
  if name:find("acid%-splash%-fire%-spitter") then return "spitter acid" end
  if name:find("acid%-splash%-fire%-worm") then return "worm acid" end
  if name:find("acid") then return "acid" end
  return "fire"
end

-- The perceivable fires within `radius` of `pos`, or nil and why the ground
-- couldn't be scanned (then nothing is known, rule A.2).
function M.fires(c, pos, radius)
  local ok, list = pcall(function()
    return c.surface.find_entities_filtered({ position = pos, radius = radius, type = "fire" })
  end)
  if not ok or type(list) ~= "table" then return nil, "the ground couldn't be scanned for fire" end
  local ok2, seen = pcall(vision.filter_perceivable, list, c.surface, c.force)
  if not ok2 or type(seen) ~= "table" then return nil, "the fire around couldn't be checked for visibility" end
  return seen
end

-- Does the fire reach pos? Within IN_RADIUS of its centre, or a character
-- box at pos overlapping the fire's bounding box. An unreadable position
-- counts as reaching (fail safe).
function M.covers(fire, pos, margin)
  local ok, p = pcall(function() return fire.position end)
  if not ok or type(p) ~= "table" then return true end
  local r = M.IN_RADIUS + (margin or 0)
  local dx, dy = p.x - pos.x, p.y - pos.y
  if dx * dx + dy * dy <= r * r then return true end
  local okb, bb = pcall(function() return fire.bounding_box end)
  if okb and type(bb) == "table" and bb.left_top and bb.right_bottom then
    local h = CHAR_HALF + (margin or 0)
    return pos.x + h > bb.left_top.x and pos.x - h < bb.right_bottom.x
      and pos.y + h > bb.left_top.y and pos.y - h < bb.right_bottom.y
  end
  return false
end

-- The nearest fire in `fires` that reaches pos, or nil.
function M.fire_at(fires, pos, margin)
  local best, best_d
  for _, f in ipairs(fires) do
    if f.valid and M.covers(f, pos, margin) then
      local d = 0
      pcall(function() d = (f.position.x - pos.x) ^ 2 + (f.position.y - pos.y) ^ 2 end)
      if not best_d or d < best_d then best, best_d = f, d end
    end
  end
  return best
end

-- The fire the character stands in (nil when none), or nil and why the
-- ground couldn't be checked.
function M.standing_in(c)
  local pos = c.position
  local fires, why = M.fires(c, pos, M.IN_RADIUS + 1)
  if not fires then return nil, why end
  return M.fire_at(fires, pos)
end

-- get_state's view: { radius, count, nearest_distance, standing_in = {name,
-- label, x, y}, fires = [{name, label, x, y, distance}] (nearest first, at
-- most MAX_LISTED) }, or { radius, unreadable = why }.
function M.scan(c, radius)
  radius = radius or M.SCAN_RADIUS
  local pos = c.position
  local fires, why = M.fires(c, pos, radius)
  if not fires then return { radius = radius, unreadable = why } end
  local list = {}
  for _, f in ipairs(fires) do
    local ok, p = pcall(function() return f.position end)
    if ok and type(p) == "table" then
      local d = math.sqrt((p.x - pos.x) ^ 2 + (p.y - pos.y) ^ 2)
      list[#list + 1] = { name = f.name, label = M.label(f.name), x = round1(p.x), y = round1(p.y),
        distance = math.floor(d * 10 + 0.5) / 10, entity = f }
    else
      -- a fire whose position can't be read still counts, without a place
      list[#list + 1] = { name = f.name, label = M.label(f.name), distance = 0, entity = f }
    end
  end
  table.sort(list, function(a, b) return a.distance < b.distance end)
  local out = { radius = radius, count = #list }
  if #list > 0 then out.nearest_distance = list[1].distance end
  local inside = M.fire_at(fires, pos)
  local shown = {}
  for i, f in ipairs(list) do
    if f.entity == inside then
      out.standing_in = { name = f.name, label = f.label, x = f.x, y = f.y }
    end
    f.entity = nil
    if i <= MAX_LISTED then shown[#shown + 1] = f end
  end
  out.fires = shown
  return out
end

return M
