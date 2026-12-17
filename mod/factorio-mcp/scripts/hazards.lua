-- Damaging ground fire around a character (#96): spitter and worm acid
-- puddles ("acid-splash-fire-*") and flames ("fire-flame") are all prototype
-- type "fire". Every fire counts as damaging: the damage of a fire prototype
-- isn't readable at runtime, and treating an unknown fire as harmless is the
-- unsafe guess. Perception follows the usual rule (vision.filter_perceivable):
-- another force's fire only while visible, our own (flamethrower) fire on
-- known ground. Shared by get_state, the damage event and the step-out guard.
--
-- A fire's position alone doesn't say where it burns: a spit that lands
-- near an existing puddle feeds that puddle instead of making a new one, so
-- one fire entity burns wherever the spitter keeps aiming (measured on 2.1: a
-- character 2.1 tiles from the only puddle's centre lost health every few
-- ticks until it died). So the damage itself counts too: a hit by a fire
-- (events.on_entity_damaged records it, per character body) means the
-- character stands in fire where it was hit, for HIT_TICKS.
local vision = require("scripts.vision")

local M = {}

M.SCAN_RADIUS = 8   -- tiles around the character that get_state reports
M.IN_RADIUS = 1.2   -- standing within this of a fire's centre counts as in it
M.CLEAR_RADIUS = 2  -- a tile to step to has no fire within this
local CHAR_HALF = 0.2
local MAX_LISTED = 10
M.HIT_TICKS = 30          -- a fire hit this recent, where the character stands, means it stands in fire
M.HIT_NEAR = 1.0          -- ... within this many tiles of where it was hit
M.HIT_MEMORY_TICKS = 600  -- where hits landed is kept this long (no tile to step to near them)
local MAX_HITS = 16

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

local function body_key(c)
  local ok, id = pcall(function() return c.unit_number end)
  return ok and id or nil
end

local function hits_root()
  storage.hazard_hits = storage.hazard_hits or {}
  return storage.hazard_hits
end

-- A fire hit `c` at its position (called by the damage event, before any
-- throttle). Old hits, also of bodies long gone, are dropped here.
function M.record_hit(c, fire_name)
  local key = body_key(c)
  if not key then return end
  local root, now = hits_root(), game.tick
  for k, list in pairs(root) do
    if k ~= key and (not list[#list] or now - list[#list].tick > M.HIT_MEMORY_TICKS) then root[k] = nil end
  end
  local list = root[key] or {}
  local kept = {}
  for _, h in ipairs(list) do
    if now - h.tick <= M.HIT_MEMORY_TICKS then kept[#kept + 1] = h end
  end
  local p = c.position
  kept[#kept + 1] = { tick = now, x = p.x, y = p.y, name = tostring(fire_name or "fire") }
  while #kept > MAX_HITS do table.remove(kept, 1) end
  root[key] = kept
end

-- Where fire hit this body lately (newest last).
function M.recent_hits(c)
  local key = body_key(c)
  local list = key and storage.hazard_hits and storage.hazard_hits[key]
  if not list then return {} end
  local out, now = {}, game.tick
  for _, h in ipairs(list) do
    if now - h.tick <= M.HIT_MEMORY_TICKS then out[#out + 1] = h end
  end
  return out
end

-- A fire hit within HIT_TICKS near pos, or nil.
function M.hit_at(c, pos)
  local hits = M.recent_hits(c)
  for i = #hits, 1, -1 do
    local h = hits[i]
    if game.tick - h.tick > M.HIT_TICKS then break end
    if (h.x - pos.x) ^ 2 + (h.y - pos.y) ^ 2 <= M.HIT_NEAR * M.HIT_NEAR then return h end
  end
  return nil
end

-- The fire the character stands in (nil when none), or nil and why the
-- ground couldn't be checked: a perceivable fire reaching its position, or
-- a fire hit felt right here a moment ago ({name, position, felt = true}).
function M.standing_in(c)
  local pos = c.position
  local fires, why = M.fires(c, pos, M.IN_RADIUS + 1)
  if not fires then return nil, why end
  local f = M.fire_at(fires, pos)
  if f then return f end
  local h = M.hit_at(c, pos)
  if h then return { name = h.name, position = { x = h.x, y = h.y }, felt = true } end
  return nil
end

-- get_state's view: { radius, count, nearest_distance (nearest known one),
-- position_unknown (how many have no readable position), standing_in =
-- {name, label, x, y, felt?, position_unknown?}, fires = [{name, label, x, y,
-- distance} or {name, label, position_unknown = true}] (known places nearest
-- first, at most MAX_LISTED) }, or { radius, unreadable = why }.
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
      -- or a distance (never a made-up 0)
      list[#list + 1] = { name = f.name, label = M.label(f.name), position_unknown = true, entity = f }
    end
  end
  -- known places nearest first, unknown ones after them
  table.sort(list, function(a, b)
    if (a.distance == nil) ~= (b.distance == nil) then return a.distance ~= nil end
    return (a.distance or 0) < (b.distance or 0)
  end)
  local out = { radius = radius, count = #list }
  local unknown = 0
  for _, f in ipairs(list) do if f.position_unknown then unknown = unknown + 1 end end
  if unknown > 0 then out.position_unknown = unknown end
  if list[1] and list[1].distance then out.nearest_distance = list[1].distance end
  local inside = M.fire_at(fires, pos)
  if not inside then
    -- felt, not seen: burning flames away from any puddle's centre
    local h = M.hit_at(c, pos)
    if h then
      out.standing_in = { name = h.name, label = M.label(h.name), x = round1(h.x), y = round1(h.y), felt = true }
    end
  end
  local shown = {}
  for i, f in ipairs(list) do
    if f.entity == inside then
      out.standing_in = { name = f.name, label = f.label, x = f.x, y = f.y, position_unknown = f.position_unknown }
    end
    f.entity = nil
    if i <= MAX_LISTED then shown[#shown + 1] = f end
  end
  out.fires = shown
  return out
end

return M
