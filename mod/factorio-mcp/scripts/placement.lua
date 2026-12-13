-- Why can_place_entity said no, as specifically as we can tell. Shared by
-- can_place (spatial.lua), place (actions/build.lua) and build_plan.
local rail_geometry = require("scripts.rail_geometry")
local free_spot = require("scripts.free_spot")
local companion = require("scripts.companion")
local vision = require("scripts.vision")

local M = {}

-- The prototype's collision box at `pos`; quarter turns swap the axes.
-- Curved and diagonal rails get a box around the piece itself (their
-- collision box is turned by eighths, which this axis swap can't express).
function M.footprint(proto, pos, direction)
  local d0 = math.floor(tonumber(direction) or 0) % 16
  if proto.name and (proto.name ~= "straight-rail" or d0 % 4 ~= 0) then
    local fp = rail_geometry.footprint(proto.name, pos, d0, 0.75)
    if fp then return fp end
  end
  local box = proto.collision_box
  local lt, rb = box.left_top, box.right_bottom
  local d = math.floor(tonumber(direction) or 0) % 16
  if d == 4 or d == 12 then
    lt, rb = { x = lt.y, y = lt.x }, { x = rb.y, y = rb.x }
  end
  return { { pos.x + lt.x, pos.y + lt.y }, { pos.x + rb.x, pos.y + rb.y } }
end

-- Trees and rocks in a footprint are felled before building, like a player
-- clearing the spot by hand: each takes its vanilla hand-mining time and its
-- products go into the inventory. Returns "ok" when the spot is clear, nil
-- while still mining (call again next tick), or a failure table.
-- State lives in task._clear (reset per footprint key), task._cleared counts.
local NATURAL = { "tree", "simple-entity" }

local function hand_ticks(c, e)
  local t = 1
  pcall(function() t = e.prototype.mineable_properties.mining_time or 1 end)
  local base, bonus = 0.5, 1
  pcall(function() base = c.prototype.mining_speed or 0.5 end)
  pcall(function() bonus = 1 + (c.force.manual_mining_speed_modifier or 0) + (c.character_mining_speed_modifier or 0) end)
  return math.max(1, math.ceil(t * 60 / (base * bonus)))
end

function M.natural_in(surface, area)
  local found = {}
  for _, e in ipairs(surface.find_entities_filtered({ area = area, type = NATURAL })) do
    local minable = false
    pcall(function() minable = e.minable and e.prototype.mineable_properties.minable end)
    if minable then found[#found + 1] = e end
  end
  return found
end

function M.clear_natural(task, c, entity_name, pos, direction)
  local proto = prototypes.entity[entity_name]
  if not proto then return "ok" end
  local area = M.footprint(proto, pos, direction)
  local key = string.format("%s@%.1f,%.1f/%d", entity_name, pos.x, pos.y, math.floor(tonumber(direction) or 0) % 16)
  local st = task._clear
  if not st or st.key ~= key then
    st = { key = key }
    task._clear = st
  end
  if st.target and st.target.valid then
    if game.tick < st.until_tick then return nil end
    local inv = c.get_main_inventory()
    local ok = false
    if inv then pcall(function() ok = st.target.mine({ inventory = inv, raise_destroyed = true }) end) end
    if not ok then
      return { status = "failed", detail = string.format("couldn't fell the %s at (%.1f, %.1f) that is in the way — my inventory is probably full",
        st.target.name, st.target.position.x, st.target.position.y) }
    end
    task._cleared = (task._cleared or 0) + 1
    st.target = nil
    return nil
  end
  local nat = M.natural_in(c.surface, area)
  if #nat == 0 then return "ok" end
  st.target = nat[1]
  st.until_tick = game.tick + hand_ticks(c, nat[1])
  return nil
end

-- Snap a requested position onto the tile grid the way the game aligns the
-- entity: odd sizes sit on tile centres (x.5), even sizes on tile corners.
-- (92, -12) for a 1x1 belt means tile (92, -12), i.e. (92.5, -11.5).
-- Aligned positions are unchanged.
function M.snap(proto, pos, direction)
  local w, h = 1, 1
  pcall(function() w, h = proto.tile_width or 1, proto.tile_height or 1 end)
  local d = math.floor(tonumber(direction) or 0) % 16
  if d == 4 or d == 12 then w, h = h, w end
  local function s(v, n)
    if n % 2 == 1 then return math.floor(v) + 0.5 end
    return math.floor(v + 0.5)
  end
  return { x = s(pos.x, w), y = s(pos.y, h) }
end

-- Does the character stand inside this footprint? (Its own collision box is
-- about 0.4 x 0.4 tiles.)
function M.character_inside(c, area)
  return free_spot.inside(c.position, area)
end

-- Does an entity of this prototype collide with a character? Belts, rails
-- and the like don't (a character walks over them); buildings do. Unreadable
-- masks count as colliding (fail safe: the caller then refuses).
function M.collides_with_character(proto)
  local mine, theirs
  pcall(function() mine = prototypes.entity["character"].collision_mask.layers end)
  pcall(function() theirs = proto.collision_mask.layers end)
  if type(mine) ~= "table" or type(theirs) ~= "table" then return true end
  for layer in pairs(theirs) do
    if mine[layer] then return true end
  end
  return false
end

local function player_name(e)
  local name
  pcall(function() name = e.player and e.player.name end)
  if not name then pcall(function() name = e.associated_player and e.associated_player.name end) end
  return name
end

-- May the acting character's force perceive e (the same rule as every scan:
-- own and neutral entities on known ground, others only in sight)? A check
-- that can't run counts as no.
function M.perceivable(c, e)
  local ok, list = pcall(vision.filter_perceivable, { e }, c.surface, c.force)
  return ok and type(list) == "table" and list[1] ~= nil
end

-- Who a character is, for messages: another agent by name, a player by
-- name, else "a character that isn't one of the agents".
function M.describe_character(e)
  local agent
  pcall(function() agent = companion.name_of(e) end)
  if agent then return "the agent " .. agent end
  local player = player_name(e)
  if player then return "the player " .. player end
  return "a character that isn't one of the agents"
end

-- Another character standing in (or touching) a footprint about to be built
-- on (#82). The game's manual build check refuses to build on any character,
-- even one only touching the box, and nothing pushes it aside; this names
-- who is in the way before the engine's check would only say "character".
-- Agents, players and unknown characters alike are never moved. The acting
-- character steps aside on its own (approach.step_aside). Call right before
-- placing; returns the refusal text, or nil when no other character is there.
function M.character_in_way(c, entity_name, pos, direction)
  local proto = prototypes.entity[entity_name]
  if not proto then return string.format("no entity called '%s'", tostring(entity_name)) end
  if not M.collides_with_character(proto) then return nil end
  local area = M.footprint(proto, pos, direction)
  local grown = { { area[1][1] - 0.3, area[1][2] - 0.3 }, { area[2][1] + 0.3, area[2][2] + 0.3 } }
  for _, e in ipairs(c.surface.find_entities_filtered({ area = grown, type = "character" })) do
    if e.valid and e ~= c and M.character_inside(e, area) then
      if not M.perceivable(c, e) then
        -- the refusal stands, but nothing the force can't perceive is named
        return "something is standing in the footprint — the game doesn't build on a character; "
          .. "wait for it to move, or build somewhere else"
      end
      return string.format("%s is standing in the footprint at (%.1f, %.1f) — the game doesn't build on a "
        .. "character; ask them to step aside, or build somewhere else", M.describe_character(e),
        e.position.x, e.position.y)
    end
  end
  return nil
end

-- Our own building standing in the footprint (placing there would
-- fast-replace it: the engine destroys it, contents and all). Returns the
-- entity and how many items it holds, or nil.
local IGNORE = { character = true, ["entity-ghost"] = true, ["tile-ghost"] = true, ["item-entity"] = true,
  ["item-request-proxy"] = true, resource = true, corpse = true, ["character-corpse"] = true }
-- Rolling stock stands ON rails: the rails under a locomotive or wagon are
-- its foundation, not an occupant (placing it never replaces them). Without
-- this every locomotive/wagon placement failed with "the straight-rail ...
-- is in the way". The engine's can_place_entity still checks the rest
-- (no rail there, other trains, buildings).
local ROLLING_STOCK = { locomotive = true, ["cargo-wagon"] = true, ["fluid-wagon"] = true,
  ["artillery-wagon"] = true, ["infinity-cargo-wagon"] = true }
local RAIL = { ["straight-rail"] = true, ["curved-rail-a"] = true, ["curved-rail-b"] = true,
  ["half-diagonal-rail"] = true, ["legacy-straight-rail"] = true, ["legacy-curved-rail"] = true,
  ["rail-ramp"] = true, ["rail-support"] = true, ["elevated-straight-rail"] = true,
  ["elevated-curved-rail-a"] = true, ["elevated-curved-rail-b"] = true, ["elevated-half-diagonal-rail"] = true }
M.RAIL_TYPES = RAIL

-- The first entity in `list` that `accept` takes, rails last: rails are the
-- floor under rolling stock, so "what stands at this point" is the wagon an
-- inserter loads, not the straight-rail under it.
function M.first_off_rails(list, accept)
  local rail
  for _, e in ipairs(list) do
    if (not accept or accept(e)) then
      if not RAIL[e.type] then return e end
      rail = rail or e
    end
  end
  return rail
end

function M.occupant(c, entity_name, pos, direction)
  local proto = prototypes.entity[entity_name]
  if not proto then return nil end
  -- Rolling stock stands on rails; rails overlap other rails at curves,
  -- junctions and crossings (2.0 curve pieces always overlap their
  -- neighbours' boxes). In both cases the engine's can_place_entity decides.
  local on_rails = ROLLING_STOCK[proto.type] == true or RAIL[proto.type] == true
  local a = M.footprint(proto, pos, direction)
  local area = { { a[1][1] + 0.05, a[1][2] + 0.05 }, { a[2][1] - 0.05, a[2][2] - 0.05 } }
  for _, e in ipairs(c.surface.find_entities_filtered({ area = area, force = c.force })) do
    if e.valid and not IGNORE[e.type] and not (on_rails and RAIL[e.type]) then
      local n = 0
      pcall(function()
        for i = 1, e.get_max_inventory_index() do
          local inv = e.get_inventory(i)
          if inv then n = n + inv.get_item_count() end
        end
      end)
      return e, n
    end
  end
  return nil
end

-- Directions: most buildings face only north/east/south/west; a diagonal
-- value (e.g. 6) used to snap silently to a quarter turn.
function M.check_direction(entity_name, direction)
  local d = math.floor(tonumber(direction) or 0) % 16
  if d % 4 == 0 then return nil end
  local proto = prototypes.entity[entity_name]
  local flags = proto and proto.flags or {}
  local eight = flags["building-direction-8-way"] or flags["building-direction-16-way"]
  if eight and (d % 2 == 0 or flags["building-direction-16-way"]) then return nil end
  return string.format("direction %d is diagonal, but a %s can only face 0 (north), 4 (east), 8 (south) or 12 (west)",
    d, entity_name)
end

local function is_water(surface, x, y)
  local ok, res = pcall(function()
    return surface.get_tile(math.floor(x), math.floor(y)).collides_with("water_tile")
  end)
  return ok and res == true
end

local function touches_water(surface, area)
  for ty = math.floor(area[1][2]), math.max(math.ceil(area[2][2]) - 1, math.floor(area[1][2])) do
    for tx = math.floor(area[1][1]), math.max(math.ceil(area[2][1]) - 1, math.floor(area[1][1])) do
      if is_water(surface, tx, ty) then return true end
    end
  end
  return false
end

-- Resources a drill at pos could mine (matching its resource categories).
local function minable_under_drill(surface, proto, pos)
  local radius = 0
  pcall(function() radius = proto.get_mining_drill_radius() end)
  if radius <= 0 then return nil end
  local cats = {}
  pcall(function() cats = proto.resource_categories or {} end)
  local n = 0
  for _, r in ipairs(surface.find_entities_filtered({
    area = { { pos.x - radius, pos.y - radius }, { pos.x + radius, pos.y + radius } },
    type = "resource",
  })) do
    local cat = nil
    pcall(function() cat = r.prototype.resource_category end)
    if cat == nil or cats[cat] then n = n + 1 end
  end
  return n, radius
end

function M.explain(c, entity_name, pos, direction)
  local surface = c.surface
  local proto = prototypes.entity[entity_name]
  if not proto then return "no entity called '" .. tostring(entity_name) .. "'" end
  local area = M.footprint(proto, pos, direction)

  local blocker, me = nil, false
  for _, e in ipairs(surface.find_entities_filtered({ area = area })) do
    if e.valid then
      if e == c then
        me = true
      elseif e.type ~= "resource" and e.type ~= "item-entity" and not blocker then
        blocker = e
      end
    end
  end
  if blocker then
    local too = me and "; your character is standing in the footprint too" or ""
    if blocker.type == "character" and not M.perceivable(c, blocker) then
      return "blocked by something standing in the footprint" .. too
    end
    local what = blocker.name
    if blocker.type == "character" then what = M.describe_character(blocker) .. " (a character)" end
    return string.format("blocked by %s at (%.1f, %.1f)", what, blocker.position.x, blocker.position.y) .. too
  end
  if proto.type == "offshore-pump" then
    -- Its footprint is meant to reach over water, so the generic water
    -- message would mislead. Say which directions would work here.
    local ok_dirs = {}
    for _, d in ipairs({ 0, 4, 8, 12 }) do
      local fits = false
      pcall(function()
        fits = surface.can_place_entity({ name = entity_name, position = pos, direction = d, force = c.force,
          build_check_type = defines.build_check_type.manual })
      end)
      if fits then ok_dirs[#ok_dirs + 1] = ({ [0] = "north (0)", [4] = "east (4)", [8] = "south (8)", [12] = "west (12)" })[d] end
    end
    if #ok_dirs > 0 then
      return "an offshore pump fits here only facing " .. table.concat(ok_dirs, " or ")
    end
    return "an offshore pump needs a shore spot: land tiles behind it and water under its intake, "
      .. "in some direction — none of the 4 directions fits here; move along the shore"
  end
  if touches_water(surface, area) then
    return "the footprint touches water"
  end
  if proto.type == "mining-drill" then
    local n, radius = minable_under_drill(surface, proto, pos)
    if n == 0 then
      local side = math.floor(radius * 2 + 0.5)
      return string.format("no resource this drill can mine under its %gx%g mining area at (%.1f, %.1f)",
        side, side, pos.x, pos.y)
    end
  end
  if me then
    return "your character is standing in the footprint"
  end
  -- Name what is in the way: an entity whose edge overlaps the footprint
  -- (found just outside it), else the tiles under it.
  local grown = { { area[1][1] - 0.3, area[1][2] - 0.3 }, { area[2][1] + 0.3, area[2][2] + 0.3 } }
  local near, nd
  local cx, cy = (area[1][1] + area[2][1]) / 2, (area[1][2] + area[2][2]) / 2
  for _, e in ipairs(surface.find_entities_filtered({ area = grown })) do
    if e.valid and e ~= c and e.type ~= "resource" and e.type ~= "item-entity" then
      local d = (e.position.x - cx) ^ 2 + (e.position.y - cy) ^ 2
      if not nd or d < nd then near, nd = e, d end
    end
  end
  if near then
    return string.format("the %s at (%.1f, %.1f) overlaps the footprint's edge — move it or place one tile over",
      near.name, near.position.x, near.position.y)
  end
  local tiles, seen = {}, {}
  pcall(function()
    for _, t in ipairs(surface.find_tiles_filtered({ area = area })) do
      if not seen[t.name] then seen[t.name] = true tiles[#tiles + 1] = t.name end
    end
  end)
  return "blocked by the ground here (tiles: " .. (#tiles > 0 and table.concat(tiles, ", ") or "unknown")
    .. ") — this tile type may not allow building, or the spot is outside the map"
end

return M
