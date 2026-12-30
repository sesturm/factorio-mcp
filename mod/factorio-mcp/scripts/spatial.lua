-- Spatial perception (introduced in protocol v3): scan_area (ASCII tile grid), can_place
-- (dry-run placement check with blocker naming), find_buildable_area (nearest
-- clear rectangle) and describe_prototype (geometry/energy facts about items,
-- entities and recipes). All instant methods — no tasks, no side effects.
local companion = require("scripts.companion")
local compat = require("scripts.compat")
local vision = require("scripts.vision")
local placement = require("scripts.placement")
local slices = require("scripts.slices")

local M = {}

local SCAN_DEFAULT_RADIUS = 15
local SCAN_MIN_RADIUS = 5
local SCAN_MAX_RADIUS = 120
local SCAN_MAX_COLUMNS = 81 -- larger scans are downsampled to about this width
local AREA_DEFAULT_DISTANCE = 50
local AREA_MAX_DISTANCE = 100
local AREA_MAX_SIDE = 100
local AREA_RING_STEP = 2
local DESCRIBE_MAX_NAMES = 10

local UPPER_LETTERS = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
local BELT_ARROW_SET = { ["^"] = true, [">"] = true, ["v"] = true, ["<"] = true }
local LOWER_LETTERS = "abcdefghijklmnopqrstuvwxyz"

-- ---------------------------------------------------------------- helpers

-- something standing at a point: not the character, the ore under it or an
-- item lying on the ground
local function standing(t)
  return t.valid and t.type ~= "character" and t.type ~= "resource" and t.type ~= "item-entity"
end

local function require_position(pos, message)
  if type(pos) ~= "table" or tonumber(pos.x) == nil or tonumber(pos.y) == nil then
    error(message)
  end
  return { x = tonumber(pos.x), y = tonumber(pos.y) }
end

-- Water test for one tile. 2.0 names the collision layer "water_tile"; we
-- probe once per session (falling back to the hyphenated spelling, then to
-- reading the prototype collision mask directly) so a rename never breaks us.
local water_layer -- nil = not probed yet, false = probing failed, string = layer id

local function tile_is_water(tile)
  if water_layer then
    local ok, res = pcall(function() return tile.collides_with(water_layer) end)
    if ok then return res == true end
  end
  if water_layer == nil then
    for _, layer in ipairs({ "water_tile", "water-tile" }) do
      local ok, res = pcall(function() return tile.collides_with(layer) end)
      if ok then
        water_layer = layer
        return res == true
      end
    end
    water_layer = false
  end
  local ok, mask = pcall(function() return tile.prototype.collision_mask end)
  if ok and type(mask) == "table" and type(mask.layers) == "table" then
    return mask.layers["water_tile"] == true or mask.layers["water-tile"] == true
  end
  return false
end

-- The water tiles in [x1, x2) x [y1, y2), as {x, y} tile coordinates.
local function water_tiles(surface, x1, y1, x2, y2)
  local out = {}
  local ok, found = pcall(surface.find_tiles_filtered, { area = { { x1, y1 }, { x2, y2 } }, collision_mask = "water_tile" })
  if ok then
    for i, t in ipairs(found) do out[i] = t.position end
    return out
  end
  -- the layer has another name in this version: tile by tile
  for y = y1, y2 - 1 do
    for x = x1, x2 - 1 do
      local got, tile = pcall(surface.get_tile, x, y)
      if got and tile and tile_is_water(tile) then out[#out + 1] = { x = x, y = y } end
    end
  end
  return out
end

local function any_water(surface, x1, y1, x2, y2)
  local ok, n = pcall(surface.count_tiles_filtered,
    { area = { { x1, y1 }, { x2, y2 } }, collision_mask = "water_tile", limit = 1 })
  if ok then return n > 0 end
  return #water_tiles(surface, x1, y1, x2, y2) > 0
end

-- Normalize a Factorio Vector ({x=,y=} or {1,2}) to a plain {x, y} table.
local function vec_xy(v)
  if type(v) ~= "table" then return nil end
  local x = tonumber(v.x) or tonumber(v[1])
  local y = tonumber(v.y) or tonumber(v[2])
  if x == nil or y == nil then return nil end
  return { x = x, y = y }
end

-- Sorted list of the keys of a {name = true} dictionary (nil when empty).
local function sorted_keys(dict)
  if type(dict) ~= "table" then return nil end
  local keys = {}
  for k in pairs(dict) do keys[#keys + 1] = k end
  if #keys == 0 then return nil end
  table.sort(keys)
  return keys
end

-- --------------------------------------------------------------- scan_area

-- Higher paints over lower when several things share a tile.
local PRIORITY = {
  land = 0, water = 1, cliff = 2, rock = 3, tree = 4,
  resource = 5, building = 6, enemy = 7, player = 8, companion = 9,
}

function M.scan_area(params, job)
  job = slices.job(job)
  local c = companion.require_companion()
  local view = job:view(c)
  local surface, force = view.surface, view.force

  local radius = math.floor(tonumber(params.radius) or SCAN_DEFAULT_RADIUS)
  radius = math.max(SCAN_MIN_RADIUS, math.min(radius, SCAN_MAX_RADIUS))

  local center = view.position
  if params.center ~= nil then
    center = require_position(params.center, "scan_area center must be {x, y}")
  end

  local ox = math.floor(center.x) - radius
  local oy = math.floor(center.y) - radius
  local size = radius * 2 + 1

  -- Fixed symbols are pre-registered so dynamically assigned letters can
  -- never collide with them (T/R/E/P and lowercase c are reserved).
  local acc = job:state("acc", function() return { arrows = {}, chars = {}, prio = {}, inserters = {}, drills = {}, grid = {} } end)
  acc.legend = acc.legend or {
    ["?"] = "unexplored (fog of war)",
    ["."] = "buildable land",
    ["~"] = "water",
    ["c"] = "cliff",
    ["T"] = "tree",
    ["R"] = "rock",
    ["@"] = "you",
    ["P"] = "player or another agent character",
    ["E"] = "enemy (unit in view, or a spawner/worm on charted ground)",
    ["^"] = "your transport belt moving north (toward smaller y)",
    [">"] = "your transport belt moving east",
    ["v"] = "your transport belt moving south (toward larger y)",
    ["<"] = "your transport belt moving west",
  }
  local legend = acc.legend
  local BELT_ARROW = { [0] = "^", [4] = ">", [8] = "v", [12] = "<" }
  -- Arrow keys are only listed when a belt is on screen.
  local arrows_used = acc.arrows

  -- Letters are remembered per force, so the same building/resource keeps its
  -- symbol across scans and is the same letter for every agent of the force
  -- (storage.scan_letters["force:<name>"][name]).
  storage.scan_letters = storage.scan_letters or {}
  local fkey = "force:" .. force.name
  local mine = storage.scan_letters[fkey] or {}
  storage.scan_letters[fkey] = mine
  local taken = {}
  for n, ch in pairs(mine) do taken[ch] = n end
  local function letter_for(name, alphabet)
    local ch = mine[name]
    if ch and BELT_ARROW_SET[ch] then -- remembered before belts became arrows
      mine[name], taken[ch], ch = nil, nil, nil
    end
    if not ch then
      for i = 1, #alphabet do
        local cand = string.sub(alphabet, i, i)
        if legend[cand] == nil and taken[cand] == nil then
          ch = cand
          break
        end
      end
      if not ch then
        legend["*"] = "several different things (ran out of letters)"
        return "*"
      end
      mine[name] = ch
      taken[ch] = name
    end
    legend[ch] = name
    return ch
  end

  -- Terrain pass: unexplored / land / water. Unexplored tiles stay "?" —
  -- nothing paints over them (fog of war, see scripts/vision.lua).
  local known = vision.known_fn(surface, force)
  local UNKNOWN = 1000
  local chars, prio = acc.chars, acc.prio
  local floor = math.floor
  job:range("terrain", 1, size, 4 + size * 0.3, function(row)
    local crow, prow = {}, {}
    chars[row], prio[row] = crow, prow
    local cy, cx, ok = floor((oy + row - 1) / 32), nil, nil
    for col = 1, size do
      local x = floor((ox + col - 1) / 32)
      if x ~= cx then cx, ok = x, known(x, cy) end
      if ok then crow[col], prow[col] = ".", PRIORITY.land else crow[col], prow[col] = "?", UNKNOWN end
    end
  end)
  -- Water, one query per chunk.
  local cx1, cy1 = floor(ox / 32), floor(oy / 32)
  local cw = floor((ox + size - 1) / 32) - cx1 + 1
  local ch_n = cw * (floor((oy + size - 1) / 32) - cy1 + 1)
  job:range("water", 1, ch_n, 60, function(k)
    local cx, cy = cx1 + (k - 1) % cw, cy1 + floor((k - 1) / cw)
    if not known(cx, cy) then return end
    local x1, y1 = math.max(cx * 32, ox), math.max(cy * 32, oy)
    local x2, y2 = math.min(cx * 32 + 32, ox + size), math.min(cy * 32 + 32, oy + size)
    local tiles = water_tiles(surface, x1, y1, x2, y2)
    job:spend(#tiles * 1.5)
    for _, t in ipairs(tiles) do
      local col, row = t.x - ox + 1, t.y - oy + 1
      chars[row][col], prio[row][col] = "~", PRIORITY.water
    end
  end)

  -- Entity pass: every entity of the box once. Buildings paint every tile of
  -- their footprint; everything else paints its center tile. Entities of other
  -- forces must be in view, except enemy bases (spawners, worms): those are on
  -- the map wherever it is charted, as for a player.
  local enemy_force = game.forces.enemy
  local seen_by = {}
  local function paint(e, at)
    local kind, eforce = e.type, e.force
    if eforce and eforce ~= force and eforce.name ~= "neutral"
      and not (eforce == enemy_force and (kind == "unit-spawner" or kind == "turret"))
      and not vision.is_visible(surface, force, at, seen_by) then return end
    local ours = eforce == force
    if ours and kind == "inserter" and #acc.inserters < 40 then acc.inserters[#acc.inserters + 1] = e end
    if ours and kind == "mining-drill" and #acc.drills < 40 then acc.drills[#acc.drills + 1] = e end
    local ch, p
    local footprint = false
    if e == c then
      ch, p = "@", PRIORITY.companion
    elseif kind == "character" then
      ch, p = "P", PRIORITY.player
    elseif eforce == enemy_force then
      ch, p = "E", PRIORITY.enemy
    elseif ours and kind == "transport-belt" and BELT_ARROW[e.direction] then
      ch, p = BELT_ARROW[e.direction], PRIORITY.building
      arrows_used[ch] = true
    elseif ours then
      ch, p = letter_for(e.name, LOWER_LETTERS), PRIORITY.building
      footprint = true
    elseif kind == "resource" then
      ch, p = letter_for(e.name, UPPER_LETTERS), PRIORITY.resource
    elseif kind == "tree" then
      ch, p = "T", PRIORITY.tree
    elseif kind == "simple-entity" then
      ch, p = "R", PRIORITY.rock
    elseif kind == "cliff" then
      ch, p = "c", PRIORITY.cliff
    end
    if not ch then return end
    local x1, y1, x2, y2 = at.x, at.y, at.x, at.y
    if footprint then
      local bb = e.bounding_box
      x1, y1 = bb.left_top.x + 0.01, bb.left_top.y + 0.01
      x2, y2 = bb.right_bottom.x - 0.01, bb.right_bottom.y - 0.01
    end
    for ty = floor(y1), floor(y2) do
      for tx = floor(x1), floor(x2) do
        local col, row = tx - ox + 1, ty - oy + 1
        if col >= 1 and col <= size and row >= 1 and row <= size and p > prio[row][col] then
          chars[row][col], prio[row][col] = ch, p
        end
      end
    end
  end
  job:sweep("entities", { surface = surface, box = { ox, oy, ox + size, oy + size }, filter = {}, chunk_ok = known,
    cost = 8, visit = paint })

  -- Large scans: one character per scale x scale tiles, showing the most
  -- important known thing in the cell ("?" only if the whole cell is unknown).
  local scale = math.floor(tonumber(params.scale) or 0)
  if scale < 1 then scale = math.max(1, math.ceil(size / SCAN_MAX_COLUMNS)) end
  scale = math.min(scale, 8)
  local grid = acc.grid
  if scale == 1 then
    job:range("grid", 1, size, 5, function(row) grid[row] = table.concat(chars[row]) end)
  else
    local cells = math.ceil(size / scale)
    job:range("grid", 1, cells, 5 + size * scale * 0.05, function(R)
      local line = {}
      for C = 1, cells do
        local best, bp = "?", -1
        for row = (R - 1) * scale + 1, math.min(R * scale, size) do
          for col = (C - 1) * scale + 1, math.min(C * scale, size) do
            local pr = prio[row][col]
            if pr ~= UNKNOWN and pr > bp then best, bp = chars[row][col], pr end
          end
        end
        line[C] = best
      end
      grid[R] = table.concat(line)
    end)
  end

  -- Inserters, with what is at each end: belt/inserter directions are the
  -- most common building mistake, and a single letter can't show them. The
  -- direction is listed with the ends because the mapping is learned the
  -- hard way otherwise: an inserter's direction is the side it PICKS UP
  -- FROM (facing north it picks from the north tile and drops south) —
  -- verified against the game, but the opposite of what "facing" suggests.
  local inserters = job:state("inserters")
  -- rails last: an inserter loading a wagon picks into the wagon, not the
  -- straight-rail under it
  local function thing_at(pos)
    local t = placement.first_off_rails(vision.filter_perceivable(
      surface.find_entities_filtered({ position = pos, limit = 8 }), surface, force), standing)
    return t and t.name or "nothing"
  end
  job:each("inserter_ends", 50, function() return acc.inserters end, function(e)
    if e.valid then
      local ok = pcall(function()
        inserters[#inserters + 1] = {
          position = { x = e.position.x, y = e.position.y },
          name = e.name,
          direction = e.direction or 0,
          pickup = { x = e.pickup_position.x, y = e.pickup_position.y },
          pickup_from = thing_at(e.pickup_position),
          drop = { x = e.drop_position.x, y = e.drop_position.y },
          drop_into = thing_at(e.drop_position),
        }
      end)
      if not ok then end
    end
  end)

  -- Mining drills, with the ONE tile each outputs onto (e.drop_position
  -- points into it — the middle tile of the facing side, next to the
  -- footprint; a 2x2 burner drill has no middle, the drop point picks the
  -- tile). A belt placed anywhere else on the drill collects nothing, and a
  -- drill on depleted ore looks fed to the last belt it filled — exactly the
  -- states a planning agent must see, so those drills come first.
  local status_names = {}
  for name, value in pairs(defines.entity_status) do status_names[value] = name end
  local drills, rest = job:state("drills_first"), job:state("drills_rest")
  job:each("drill_ends", 40, function() return acc.drills end, function(e)
    if e.valid then
      local ok = pcall(function()
        local status
        local ok_s, st = pcall(function() return e.status end)
        if ok_s and st ~= nil then status = status_names[st] or tostring(st) end
        local d = {
          position = { x = e.position.x, y = e.position.y },
          name = e.name,
          direction = e.direction or 0,
          status = status,
          output = {
            x = math.floor(e.drop_position.x) + 0.5,
            y = math.floor(e.drop_position.y) + 0.5,
          },
          output_into = thing_at(e.drop_position),
        }
        if d.output_into == "nothing" or status == "no_minable_resources" then
          drills[#drills + 1] = d
        else
          rest[#rest + 1] = d
        end
      end)
      if not ok then end
    end
  end)
  -- from here on nothing yields
  for ch in pairs(BELT_ARROW_SET) do
    if not arrows_used[ch] then legend[ch] = nil end
  end
  for i = 1, #rest do drills[#drills + 1] = rest[i] end

  return {
    origin = { x = ox, y = oy },
    width = size,
    height = size,
    scale = scale,
    grid = grid,
    legend = legend,
    inserters = inserters,
    drills = drills,
    note = "Your force's buildings cover their whole footprint; other entities mark their center tile."
      .. " Letters stay the same across scans and for every agent of your force.",
  }
end

-- --------------------------------------------------------------- can_place

local function can_place_one(c, surface, item, position, direction)
  if type(item) ~= "string" then
    error("can_place requires item = <item name>")
  end
  local pos = require_position(position, "can_place requires position = {x, y}")
  direction = math.floor(tonumber(direction) or 0) % 16
  vision.require_known(surface, c.force, pos, "whether it's free")

  local item_proto = prototypes.item[item]
  if not item_proto then
    error("no item called '" .. item .. "' — check the spelling with describe_prototype")
  end
  local entity_proto = item_proto.place_result
  if not entity_proto then
    error(item .. " is not a placeable item — it doesn't turn into a building")
  end
  -- the same tile alignment as placing: (8, -7) for a 1x1 chest means tile (8, -7)
  pos = placement.snap(entity_proto, pos, direction)
  local bad_dir = placement.check_direction(entity_proto.name, direction)
  if bad_dir then return { can_place = false, reason = bad_dir, position = pos } end

  -- our own building there: placing would destroy it (unless fast_replace)
  local occ, occ_items = placement.occupant(c, entity_proto.name, pos, direction)
  if occ then
    return { can_place = false, position = pos, reason = string.format(
      "the %s at (%.1f, %.1f)%s is in the way — deconstruct it first, or place with fast_replace=true",
      occ.name, occ.position.x, occ.position.y, occ_items > 0 and string.format(" holding %d items", occ_items) or "") }
  end

  -- another character in or against the footprint: place refuses it too (#82)
  local in_way = placement.character_in_way(c, entity_proto.name, pos, direction)
  if in_way then return { can_place = false, position = pos, reason = in_way } end

  local ok = surface.can_place_entity({
    name = entity_proto.name,
    position = pos,
    direction = direction,
    force = c.force,
    build_check_type = defines.build_check_type.manual,
  })
  if ok then
    return { can_place = true, position = pos }
  end

  local reason = placement.explain(c, entity_proto.name, pos, direction)
  return { can_place = false, reason = reason, position = pos }
end

local MAX_PLACEMENTS = 24

-- Single check ({item, position, direction}) or batched: placements =
-- [{item?, position = {x,y}, direction?}, ...] checks up to MAX_PLACEMENTS
-- spots in ONE call (item falls back to the top-level one). Spot-checking a
-- build one tile at a time costs the brain a full think per tile.
-- map_overview {center?, radius?}: what the map screen shows a player, at
-- chunk resolution, over all KNOWN ground (explored by agents or charted):
-- resource patches, rock clusters, forests, water and enemy bases, each
-- grouped into connected chunk areas with a centre, bounding box, size and
-- distance. Enemy bases count as known once their chunk is known (they show on
-- a player's map too).
local OVERVIEW_DEFAULT_RADIUS, OVERVIEW_MAX_RADIUS = 320, 640

function M.map_overview(params, job)
  job = slices.job(job)
  local c = job:view(companion.require_companion())
  local surface, force = c.surface, c.force
  local center = c.position
  if params.center ~= nil then center = require_position(params.center, "map_overview center must be {x, y}") end
  local r = math.max(32, math.min(tonumber(params.radius) or OVERVIEW_DEFAULT_RADIUS, OVERVIEW_MAX_RADIUS))
  local chunks = job:once("chunks", (r / 16) ^ 2, function()
    return vision.known_chunks(surface, force, center.x - r, center.y - r, center.x + r, center.y + r)
  end)

  -- per category: chunk key -> count
  local cats = job:state("cats")
  local function add(cat, cx, cy, n)
    if n <= 0 then return end
    cats[cat] = cats[cat] or {}
    cats[cat][cx .. "," .. cy] = { cx = cx, cy = cy, n = n }
  end
  local names = job:state("names") -- the resources seen, in the order they were met
  job:range("counts", 1, #chunks, 70, function(k)
    local cx, cy = chunks[k][1], chunks[k][2]
    local area = { { cx * 32, cy * 32 }, { cx * 32 + 32, cy * 32 + 32 } }
    if surface.count_entities_filtered({ area = area, type = "resource", limit = 1 }) > 0 then
      local left = surface.count_entities_filtered({ area = area, type = "resource" })
      -- known names first; reading the entities is only needed for a new one
      for _, name in ipairs(names) do
        if left <= 0 then break end
        local n = surface.count_entities_filtered({ area = area, name = name })
        add(name, cx, cy, n)
        left = left - n
        job:spend(10)
      end
      if left > 0 then
        local per = {}
        local list = surface.find_entities_filtered({ area = area, type = "resource" })
        job:spend(#list * 1.5)
        for _, e in ipairs(list) do per[e.name] = (per[e.name] or 0) + 1 end
        for name, n in pairs(per) do
          if not (cats[name] and cats[name][cx .. "," .. cy]) then
            names[#names + 1] = name
            add(name, cx, cy, n)
          end
        end
      end
    end
    add("rocks", cx, cy, surface.count_entities_filtered({ area = area, type = "simple-entity" }))
    add("trees", cx, cy, surface.count_entities_filtered({ area = area, type = "tree" }))
    pcall(function()
      add("water", cx, cy, surface.count_tiles_filtered({ area = area, collision_mask = "water_tile" }))
    end)
    add("enemy base", cx, cy, surface.count_entities_filtered({ area = area, force = "enemy", type = { "unit-spawner", "turret" } }))
  end)

  -- group each category into 4-connected chunk components
  local groups = job:state("groups")
  job:each("group", 50, function()
    local list = {}
    for cat in pairs(cats) do list[#list + 1] = cat end
    table.sort(list)
    return list
  end, function(cat)
    local cells = cats[cat]
    local seen = {}
    for k, cell in pairs(cells) do
      if not seen[k] then
        local stack, comp = { cell }, {}
        seen[k] = true
        while #stack > 0 do
          local cur = table.remove(stack)
          comp[#comp + 1] = cur
          for _, d in ipairs({ { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 } }) do
            local nk = (cur.cx + d[1]) .. "," .. (cur.cy + d[2])
            if cells[nk] and not seen[nk] then
              seen[nk] = true
              stack[#stack + 1] = cells[nk]
            end
          end
        end
        job:spend(60 + 8 * #comp)
        local total, sx, sy = 0, 0, 0
        local x1, y1, x2, y2 = math.huge, math.huge, -math.huge, -math.huge
        for _, cell in ipairs(comp) do
          total = total + cell.n
          sx, sy = sx + (cell.cx * 32 + 16) * cell.n, sy + (cell.cy * 32 + 16) * cell.n
          x1, y1 = math.min(x1, cell.cx * 32), math.min(y1, cell.cy * 32)
          x2, y2 = math.max(x2, cell.cx * 32 + 32), math.max(y2, cell.cy * 32 + 32)
        end
        local gx, gy = sx / total, sy / total
        -- a patch's own tile nearest to its centre, so a walk or scan lands on it
        local nearest = { x = gx, y = gy }
        if cat ~= "rocks" and cat ~= "trees" and cat ~= "water" then
          local filter = { position = { gx, gy }, radius = 48, limit = 64 }
          if cat == "enemy base" then filter.force = "enemy"; filter.type = { "unit-spawner", "turret" } else filter.name = cat end
          local best, bd
          for _, e in ipairs(surface.find_entities_filtered(filter)) do
            local dd = (e.position.x - gx) ^ 2 + (e.position.y - gy) ^ 2
            if not bd or dd < bd then best, bd = e, dd end
          end
          if best then nearest = { x = best.position.x, y = best.position.y } end
        end
        groups[#groups + 1] = {
          kind = cat, count = total, chunks = #comp,
          center = { x = math.floor(gx + 0.5), y = math.floor(gy + 0.5) },
          at = { x = nearest.x, y = nearest.y },
          area = { x1 = x1, y1 = y1, x2 = x2, y2 = y2 },
          distance = math.floor(math.sqrt((gx - c.position.x) ^ 2 + (gy - c.position.y) ^ 2) + 0.5),
        }
      end
    end
  end)
  table.sort(groups, function(a, b) return a.distance < b.distance end)
  local out = {}
  for i = 1, math.min(#groups, 60) do out[i] = groups[i] end
  local want = 0
  local ax, ay = math.floor((center.x - r) / 32), math.floor((center.y - r) / 32)
  local bx, by = math.floor((center.x + r) / 32), math.floor((center.y + r) / 32)
  want = (bx - ax + 1) * (by - ay + 1)
  return {
    center = { x = center.x, y = center.y }, radius = r, you = { x = c.position.x, y = c.position.y },
    known_chunks = #chunks, total_chunks = want, groups = out, more = math.max(0, #groups - #out),
  }
end

-- the first non-character/resource/item entity standing at pos (rails last:
-- a wagon on them is what stands there), and its type; "nothing" on empty
-- ground, "unexplored" on fog of war
local function what_at(surface, force, pos)
  if not vision.is_known(surface, force, pos) then return "unexplored" end
  -- only what the force may perceive: no foreign wagon out of sight
  local t = placement.first_off_rails(vision.filter_perceivable(
    surface.find_entities_filtered({ position = pos, limit = 8 }), surface, force), standing)
  if t then return t.name, t.type end
  return "nothing"
end

-- layout_context {area = {x1, y1, x2, y2}, points = {{x, y}, ...}}: what a
-- build check needs to know about the ground a plan will join: belts in the
-- area (with direction), the mining drills (each with the one tile it
-- outputs onto and what stands there) and the entity standing at each
-- point. Known ground only; points on unexplored ground report
-- "unexplored".
function M.layout_context(params, job)
  job = slices.job(job)
  local c = job:view(companion.require_companion())
  local surface, force = c.surface, c.force
  local a = params.area
  local belts = job:state("belts")
  local drills = job:state("drills")
  if type(a) == "table" and #a == 4 then
    local x1, y1 = math.min(a[1], a[3]), math.min(a[2], a[4])
    local x2, y2 = math.max(a[1], a[3]), math.max(a[2], a[4])
    x2, y2 = math.min(x2, x1 + 200), math.min(y2, y1 + 200)
    local known, seen_by = vision.known_fn(surface, force), {}
    local function perceivable(e, p)
      local f = e.force
      return f == nil or f == force or f.name == "neutral" or vision.is_visible(surface, force, p, seen_by)
    end
    job:sweep("belt_scan", { surface = surface, box = { x1, y1, x2, y2 }, chunk_ok = known, cost = 7,
      filter = { type = { "transport-belt", "underground-belt", "splitter" } }, visit = function(e, p)
        if #belts >= 2000 or not perceivable(e, p) then return end
        local b = { x = p.x, y = p.y, direction = e.direction, type = e.type, name = e.name }
        if b.type == "underground-belt" then b.underground_type = e.belt_to_ground_type end
        belts[#belts + 1] = b
      end })
    -- Mining drills: a drill outputs onto ONE tile (its drop_position), so a
    -- build check needs the drill, that tile and what receives there.
    local status_names = {}
    for name, value in pairs(defines.entity_status) do status_names[value] = name end
    job:sweep("drill_scan", { surface = surface, box = { x1, y1, x2, y2 }, chunk_ok = known, cost = 40,
      filter = { type = "mining-drill" }, visit = function(e, p)
      if #drills >= 400 or not perceivable(e, p) then return end
      local ok = pcall(function()
        local status
        local ok_s, st = pcall(function() return e.status end)
        if ok_s and st ~= nil then status = status_names[st] or tostring(st) end
        local into, into_type = what_at(surface, force, e.drop_position)
        drills[#drills + 1] = {
          x = e.position.x, y = e.position.y,
          name = e.name,
          direction = e.direction or 0,
          drop = { x = e.drop_position.x, y = e.drop_position.y },
          drop_into = into,
          drop_into_type = into_type,
          status = status,
        }
      end)
      if not ok then end
    end })
  end
  local at = job:state("at")
  local points = params.points or {}
  job:range("points", 1, math.min(#points, 400), 25, function(i)
    local pt = points[i]
    local pos = { x = tonumber(pt.x) or tonumber(pt[1]) or 0, y = tonumber(pt.y) or tonumber(pt[2]) or 0 }
    at[i] = what_at(surface, force, pos)
  end)
  return { belts = belts, drills = drills, at = at }
end

function M.can_place(params)
  local c = companion.require_companion()
  local surface = c.surface

  if type(params.placements) == "table" then
    if #params.placements == 0 then
      error("placements must be a non-empty array")
    end
    if #params.placements > MAX_PLACEMENTS then
      error("can_place takes at most " .. MAX_PLACEMENTS .. " placements per call — split the list")
    end
    local out = {}
    for i, p in ipairs(params.placements) do
      local ok, res = pcall(can_place_one, c, surface,
        p.item or params.item, p.position, p.direction)
      if not ok then
        res = { can_place = false, reason = tostring(res):gsub("^.-:%d+:%s*", "") }
      end
      res.position = {
        x = tonumber(type(p.position) == "table" and p.position.x or nil),
        y = tonumber(type(p.position) == "table" and p.position.y or nil),
      }
      out[i] = res
    end
    return { results = out }
  end

  return can_place_one(c, surface, params.item, params.position, params.direction)
end

-- ------------------------------------------------------- find_buildable_area

-- Offsets on the square ring of Chebyshev radius d, in AREA_RING_STEP steps.
local function ring_offsets(d)
  if d == 0 then return { { 0, 0 } } end
  local offsets = {}
  for x = -d, d, AREA_RING_STEP do
    offsets[#offsets + 1] = { x, -d }
    offsets[#offsets + 1] = { x, d }
  end
  for y = -d + AREA_RING_STEP, d - AREA_RING_STEP, AREA_RING_STEP do
    offsets[#offsets + 1] = { -d, y }
    offsets[#offsets + 1] = { d, y }
  end
  return offsets
end

function M.find_buildable_area(params, job)
  job = slices.job(job)
  local c = companion.require_companion()
  local view = job:view(c)
  local surface = view.surface

  local width = math.floor(tonumber(params.width) or 0)
  local height = math.floor(tonumber(params.height) or 0)
  if width < 1 or height < 1 then
    error("find_buildable_area requires width and height (whole tile counts, at least 1)")
  end
  if width > AREA_MAX_SIDE or height > AREA_MAX_SIDE then
    error(string.format(
      "that rectangle is huge — keep width and height at %d tiles or less", AREA_MAX_SIDE))
  end
  local near = require_position(params.near, "find_buildable_area requires near = {x, y}")
  local max_distance = math.floor(tonumber(params.max_distance) or AREA_DEFAULT_DISTANCE)
  max_distance = math.max(0, math.min(max_distance, AREA_MAX_DISTANCE))

  -- Candidate rectangles are centered on `near`, then shifted in expanding
  -- rings.
  local base_x = math.floor(near.x) - math.floor(width / 2)
  local base_y = math.floor(near.y) - math.floor(height / 2)

  local known = vision.known_fn(surface, view.force)
  local function rect_known(tlx, tly)
    for cy = math.floor(tly / 32), math.floor((tly + height - 1) / 32) do
      for cx = math.floor(tlx / 32), math.floor((tlx + width - 1) / 32) do
        if not known(cx, cy) then return false end
      end
    end
    return true
  end

  -- Returns the tree count when the rect works, nil when it doesn't.
  -- Only explored ground counts (fog of war). Asks for the first thing in the
  -- way instead of reading everything there.
  local function try_spot(tlx, tly)
    job:spend(3)
    if not rect_known(tlx, tly) then return nil end
    local area = { { tlx, tly }, { tlx + width, tly + height } }
    job:spend(20)
    for _, e in ipairs(surface.find_entities_filtered({ area = area, type = "tree", invert = true, limit = 2 })) do
      if e ~= c then return nil end
    end
    job:spend(20)
    if any_water(surface, tlx, tly, tlx + width, tly + height) then return nil end
    return surface.count_entities_filtered({ area = area, type = "tree" })
  end

  local st = job:state("rings", function() return { d = 0, i = 1 } end)
  while st.d <= max_distance do
    local offsets = ring_offsets(st.d)
    while st.i <= #offsets do
      if st.i % 8 == 0 then job:check() end
      local off = offsets[st.i]
      st.i = st.i + 1
      local tlx, tly = base_x + off[1], base_y + off[2]
      local trees = try_spot(tlx, tly)
      if trees then
        return {
          center = { x = tlx + width / 2, y = tly + height / 2 },
          top_left = { x = tlx, y = tly },
          trees_in_area = trees,
        }
      end
    end
    st.d, st.i = st.d + AREA_RING_STEP, 1
  end

  error(string.format(
    "no free %dx%d spot on explored ground within %d tiles of (%.0f, %.0f)",
    width, height, max_distance, near.x, near.y))
end

-- -------------------------------------------------------- describe_prototype

local function describe_entity(ent, item_name)
  local out = { kind = "entity", entity = ent.name, type = ent.type }

  if not item_name then
    -- Which item places this entity (nice to know when the caller asked by
    -- entity name).
    local ok, items = pcall(function() return ent.items_to_place_this end)
    if ok and type(items) == "table" and type(items[1]) == "table" and items[1].name then
      item_name = items[1].name
    end
  end
  if item_name then out.placed_by_item = item_name end

  local ok, v

  ok, v = pcall(function() return ent.tile_width end)
  if ok and type(v) == "number" then out.tile_width = v end
  ok, v = pcall(function() return ent.tile_height end)
  if ok and type(v) == "number" then out.tile_height = v end

  -- Mining drills: where the ore comes out, at direction 0 (rotate with the
  -- entity — 4:(x,y)->(-y,x), 8:(-x,-y), 12:(y,-x)).
  ok, v = pcall(function() return ent.vector_to_place_result end)
  if ok then
    local offset = vec_xy(v)
    if offset then out.drop_offset = offset end
  end

  local burner, electric
  ok, v = pcall(function() return ent.burner_prototype end)
  if ok then burner = v end
  ok, v = pcall(function() return ent.electric_energy_source_prototype end)
  if ok then electric = v end
  out.energy = (burner and "burner") or (electric and "electric") or "none"
  if burner then
    ok, v = pcall(function() return burner.fuel_categories end)
    if ok then out.fuel_categories = sorted_keys(v) end
  end

  ok, v = pcall(function() return ent.mining_speed end)
  if ok and type(v) == "number" then out.mining_speed = v end

  ok, v = pcall(function() return ent.crafting_categories end)
  if ok then out.crafting_categories = sorted_keys(v) end

  -- Gun range lives on the ITEM prototype; turrets carry theirs on the entity.
  if item_name then
    local it = prototypes.item[item_name]
    if it then
      ok, v = pcall(function() return it.attack_parameters end)
      if ok and type(v) == "table" and type(v.range) == "number" then out.range = v.range end
    end
  end
  if out.range == nil then
    ok, v = pcall(function() return ent.attack_parameters end)
    if ok and type(v) == "table" and type(v.range) == "number" then out.range = v.range end
  end

  ok, v = pcall(function() return ent.inserter_pickup_position end)
  if ok then
    local offset = vec_xy(v)
    if offset then out.inserter_pickup_offset = offset end
  end
  ok, v = pcall(function() return ent.inserter_drop_position end)
  if ok then
    local offset = vec_xy(v)
    if offset then out.inserter_drop_offset = offset end
  end

  ok, v = pcall(function() return ent.belt_speed end)
  if ok and type(v) == "number" then out.belt_speed = v end

  -- Fluid connections for the entity facing north: where a pipe must sit
  -- (offset from the entity's centre) and which way fluid may flow. Rotate
  -- the offsets with the entity's facing.
  pcall(function()
    local fbs = ent.fluidbox_prototypes
    if not fbs or #fbs == 0 then return end
    local conns = {}
    for i, fb in ipairs(fbs) do
      for _, pc in ipairs(fb.pipe_connections or {}) do
        local at = pc.positions and pc.positions[1]
        if at then
          local d = pc.direction or 0
          local u = ({ [0] = { 0, -1 }, [4] = { 1, 0 }, [8] = { 0, 1 }, [12] = { -1, 0 } })[d] or { 0, 0 }
          conns[#conns + 1] = {
            fluidbox = i,
            role = fb.production_type,          -- "input", "output", "input-output" or "none"
            filter = fb.filter and fb.filter.name or nil,
            flow = pc.flow_direction,           -- "input", "output" or "input-output"
            type = pc.connection_type,          -- "normal" or "underground"
            at = { x = at.x, y = at.y },        -- the entity's own connection tile
            pipe_at = { x = at.x + u[1], y = at.y + u[2] }, -- where the pipe goes
            side = ({ [0] = "north", [4] = "east", [8] = "south", [12] = "west" })[d],
          }
        end
      end
    end
    if #conns > 0 then out.fluid_connections = conns end
  end)

  return out
end

local function describe_recipe(rec, force)
  local ingredients, products = {}, {}
  for _, ing in ipairs(rec.ingredients or {}) do
    if ing.name then
      ingredients[ing.name] = (ingredients[ing.name] or 0) + (ing.amount or 1)
    end
  end
  for _, p in ipairs(rec.products or {}) do
    if p.name then
      products[p.name] = (products[p.name] or 0) + (p.amount or p.amount_max or 1)
    end
  end
  local force_recipe = force.recipes[rec.name]
  return {
    name = rec.name,
    ingredients = ingredients,
    products = products,
    energy = rec.energy,
    category = table.concat(compat.recipe_categories(rec), "/"),
    enabled = (force_recipe and force_recipe.enabled) or false,
  }
end

local function describe_item(it)
  local out = { name = it.name, stack_size = it.stack_size }
  local ok, v = pcall(function() return it.fuel_value end)
  if ok and type(v) == "number" and v > 0 then
    out.fuel_value_mj = v / 1e6
    pcall(function() local cats = {}; for k in pairs(compat.fuel_categories(it)) do cats[#cats + 1] = k end; table.sort(cats); out.fuel_category = table.concat(cats, "/") end)
  end
  pcall(function() if it.place_result then out.places = it.place_result.name end end)
  return out
end

-- Power/speed facts shared by every entity kind (J/tick -> kW = x * 60 / 1000).
local function energy_facts(ent, out)
  local ok, v = pcall(function() return ent.get_max_energy_usage() end)
  if ok and type(v) == "number" and v > 0 then out.power_kw = v * 60 / 1000 end
  ok, v = pcall(function() return ent.get_max_energy_production() end)
  if ok and type(v) == "number" and v > 0 then out.power_output_kw = v * 60 / 1000 end
  ok, v = pcall(function() return ent.get_crafting_speed() end)
  if ok and type(v) == "number" and v > 0 then out.crafting_speed = v end
  ok, v = pcall(function() return ent.get_mining_drill_radius() end)
  if ok and type(v) == "number" and v > 0 then out.mining_area = math.floor(2 * v + 0.5) end
  ok, v = pcall(function() return ent.resource_categories end)
  if ok and type(v) == "table" then out.resource_categories = sorted_keys(v) end
  ok, v = pcall(function() return ent.module_inventory_size end)
  if ok and type(v) == "number" and v > 0 then out.module_slots = v end
  ok, v = pcall(function() return ent.get_inserter_rotation_speed() end)
  if ok and type(v) == "number" and v > 0 then out.inserter_rotation_speed = v end
  ok, v = pcall(function() return ent.get_inventory_size(defines.inventory.chest) end)
  if ok and type(v) == "number" and v > 0 then out.inventory_slots = v end
  ok, v = pcall(function() return ent.get_researching_speed() end)
  if ok and type(v) == "number" and v > 0 then out.researching_speed = v end
end

-- Every view of a name at once: the item (stack size, fuel value), the
-- entity it places (geometry, power, speeds) and the recipe that makes it.
function M.describe_prototype(params)
  local names = params.names
  if type(names) ~= "table" or #names == 0 then
    error('describe_prototype requires names = ["burner-mining-drill", ...]')
  end
  if #names > DESCRIBE_MAX_NAMES then
    error(string.format(
      "describe_prototype takes at most %d names per call — split the list and call again",
      DESCRIBE_MAX_NAMES))
  end

  local c = companion.get()
  local force = (c and c.force) or game.forces.player

  local out = {}
  for _, name in ipairs(names) do
    if type(name) == "string" then
      local r = {}
      local item = prototypes.item[name]
      if item then r.item = describe_item(item) end
      local ent = (item and item.place_result) or prototypes.entity[name]
      if ent then
        r.entity = describe_entity(ent, item and item.place_result and name or nil)
        energy_facts(ent, r.entity)
      end
      if prototypes.recipe[name] then r.recipe = describe_recipe(prototypes.recipe[name], force) end
      local fluid = prototypes.fluid[name]
      if fluid then
        r.fluid = { name = name, default_temperature = fluid.default_temperature, max_temperature = fluid.max_temperature }
      end
      if next(r) == nil then r.unknown = true end
      out[name] = r
    end
  end
  return out
end

return M
