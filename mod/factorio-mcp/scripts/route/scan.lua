-- Game -> routing grid (see route/core.lua for the grid fields).
--
-- Per-tile legality is lazy and memoized: a tile is free when it is on
-- explored ground and a forced ghost of the belt/pipe fits there (the
-- blueprint_ghost check with forced=true treats trees and rocks as removable
-- — they become "soft" tiles the character mines first — but still refuses
-- buildings, water and other terrain) and no cliff overlaps it. Technique from
-- FactorioMayor's route planner (field.lua), extended with drill drop tiles,
-- precise fluid connections and fog of war.
local vision = require("scripts.vision")
local compat = require("scripts.compat")
local companion = require("scripts.companion")
local belt_types = require("scripts.belt_types")
local slices = require("scripts.slices")

local M = {}

local UNIT = { [0] = { 0, -1 }, [1] = { 1, 0 }, [2] = { 0, 1 }, [3] = { -1, 0 } }
local BELT_TYPES = belt_types.LIST
M.BELT_TYPES = BELT_TYPES

local function d4(dir16) return math.floor((dir16 or 0) / 4) % 4 end

local BELT_TYPE_SET = belt_types.SET

-- Belts that are coming but not built yet: the active and queued build_plan /
-- place jobs of every character of `force` whose body is on `surface` (#16).
-- A route over them would be refused tile by tile when the earlier job has
-- built its belt, or block that job. A character without a body (dead) can't
-- build, and another force's plans are its own business: neither counts.
-- skip_lane: a character whose queue is about to be replaced (replace=true).
-- box = {x1, y1, x2, y2}: only steps inside it are kept (checked before any
-- prototype lookup, so a long queue elsewhere costs a comparison per step).
-- Returns { {name, type, x, y, dir16, ug_type, job, who}, ... }.
function M.queued_belts(surface, skip_lane, force, box)
  local out = {}
  local lanes = storage and storage.tasks and storage.tasks.by_companion
  if not lanes then return out end
  local function entity_of(item, entity)
    local ep
    pcall(function()
      if entity then ep = prototypes.entity[entity]
      else
        local ip = prototypes.item[(string.match(item or "", "^(.-)@[%w%-_]+$") or item)]
        ep = ip and ip.place_result
      end
    end)
    if ep and BELT_TYPE_SET[ep.type] then return ep end
  end
  local function add(task, who, item, entity, pos, dir, ug_type)
    if type(pos) ~= "table" then return end
    local x, y = tonumber(pos.x or pos[1]), tonumber(pos.y or pos[2])
    if not x or not y then return end
    if box and (x < box[1] or x > box[3] or y < box[2] or y > box[4]) then return end
    local ep = entity_of(item, entity)
    if ep then
      out[#out + 1] = { name = ep.name, type = ep.type, x = x, y = y, dir16 = tonumber(dir) or 0, ug_type = ug_type,
        job = task.id, who = who }
    end
  end
  for who, l in pairs(lanes) do
    local counts = false
    if who ~= skip_lane then
      pcall(function()
        local body = companion.get(who)
        counts = body ~= nil and body.valid and body.surface == surface and (force == nil or body.force == force)
      end)
    end
    if counts then
      local list = {}
      if l.active then list[#list + 1] = l.active end
      for _, q in ipairs(l.queue or {}) do list[#list + 1] = q end
      for _, t in ipairs(list) do
        if t.type == "build_plan" and type(t.steps) == "table" then
          for k = math.max(1, tonumber(t._index) or 1), #t.steps do
            local st = t.steps[k]
            if type(st) == "table" then add(t, who, st.item, st.entity, st.position, st.direction, st.underground_type) end
          end
        elseif t.type == "place" then
          add(t, who, t.item, nil, t.position, t.direction, t.underground_type)
        end
      end
    end
  end
  return out
end

-- Build a grid covering [x1..x2] x [y1..y2] (tile coordinates, inclusive).
-- opts = {surface, force, place_name (belt or pipe entity), ug_name,
--         clear_obstacles, avoid = {{x1,y1,x2,y2},...}, planned = {{x,y,dir16},...},
--         queued = false to ignore belts in build jobs, skip_lane = character whose jobs don't count}
-- job: the grid is read over several ticks and its data kept in the job.
function M.build(opts, x1, y1, x2, y2, job)
  job = slices.job(job)
  local surface, force = opts.surface, opts.force
  local W, H = x2 - x1 + 1, y2 - y1 + 1
  local data = job:state("grid", function()
    return { feed = {}, touch = {}, belt = {}, ug = {}, ug_dir = {}, belt_who = {}, feed_who = {},
      fluid_src = {}, fluid_src_fluid = {}, fluid_src_who = {}, blocked = {}, soft = {}, avoid = {} }
  end)
  -- the grid itself has functions and metatables: made anew on every run
  local g = { W = W, H = H, x0 = x1, y0 = y1 }
  for k, v in pairs(data) do g[k] = v end

  local function idx(x, y)
    x, y = math.floor(x) - x1, math.floor(y) - y1
    if x < 0 or y < 0 or x >= W or y >= H then return nil end
    return y * W + x
  end
  g.idx = idx

  local box = { x1 - 1, y1 - 1, x2 + 2, y2 + 2 }

  -- A belt-like thing: its tiles are taken, and the tile it outputs into is fed.
  -- who = { kind = "belt"|"ghost"|"queued"|"planned", name, x, y, job, by }
  local function add_belt(btype, name, x, y, dir16, ug_type, who)
    if not who.name then who.name = name end
    if who.x == nil then who.x, who.y = x, y end
    local d = d4(dir16)
    local u = UNIT[d]
    local tiles
    if btype == "splitter" then
      local px, py = -u[2] * 0.5, u[1] * 0.5
      tiles = { { x + px, y + py }, { x - px, y - py } }
    else
      tiles = { { x, y } }
    end
    for _, t in ipairs(tiles) do
      local i = idx(t[1], t[2])
      if i then
        g.belt[i] = true
        -- a built belt outranks a ghost or a queued one on the same tile in reports
        if not g.belt_who[i] or who.kind == "belt" then g.belt_who[i] = who end
        -- a built underground outranks a ghost or a queued one, as in belt_who
        if btype == "underground-belt" and (who.kind == "belt" or g.ug_dir[i] == nil) then
          g.ug[i] = name; g.ug_dir[i] = d
        end
      end
      local feeds = not (btype == "underground-belt" and ug_type == "input")
      if feeds then
        local j = idx(t[1] + u[1], t[2] + u[2])
        if j then
          g.feed[j] = true
          if not g.feed_who[j] or who.kind == "belt" then g.feed_who[j] = who end
        end
      end
    end
  end

  -- belts of every force
  job:sweep("grid_belts", { surface = surface, box = box, filter = { type = BELT_TYPES }, cost = 12, visit = function(e)
    local ug_type
    if e.type == "underground-belt" then ug_type = e.belt_to_ground_type end
    add_belt(e.type, e.name, e.position.x, e.position.y, e.direction, ug_type, { kind = "belt" })
  end })
  -- ghosts of belts (robots or a blueprint will build them)
  job:sweep("grid_ghosts", { surface = surface, box = box, filter = { ghost_type = BELT_TYPES }, cost = 12, visit = function(e)
      local ug_type
      if e.ghost_type == "underground-belt" then pcall(function() ug_type = e.belt_to_ground_type end) end
      add_belt(e.ghost_type, e.ghost_name, e.position.x, e.position.y, e.direction, ug_type, { kind = "ghost" })
  end })
  -- belts queued in build jobs (characters of this force on this surface), not built yet
  if opts.queued ~= false then job:once("grid_queued", 100, function()
    for _, q in ipairs(M.queued_belts(surface, opts.skip_lane, force, { x1 - 1, y1 - 1, x2 + 2, y2 + 2 })) do
      local x, y = q.x, q.y
      if q.type ~= "splitter" then
        -- a whole number names the tile (build_plan snaps it the same way)
        if x == math.floor(x) then x = x + 0.5 end
        if y == math.floor(y) then y = y + 0.5 end
      end
      add_belt(q.type, q.name, x, y, q.dir16, q.ug_type, { kind = "queued", job = q.job, by = q.who })
    end
  end) end

  -- inserters pick up / drop, drills drop: those tiles interact with anything placed there
  job:sweep("grid_droppers", { surface = surface, box = box, filter = { type = { "inserter", "mining-drill" } }, cost = 5, visit = function(e)
    local ok = pcall(function()
      if e.type == "inserter" then
        local i = idx(e.pickup_position.x, e.pickup_position.y)
        if i then g.touch[i] = true end
      end
      local j = idx(e.drop_position.x, e.drop_position.y)
      if j then g.touch[j] = true end
    end)
    if not ok then end
  end })

  -- fluid connections: record which tiles foreign connections point at, and
  -- the fluid each holds (or is filtered to; false = empty, so unknown)
  if opts.fluid then
    job:sweep("grid_fluids", { surface = surface, box = box, filter = {}, cost = 3, visit = function(e)
      pcall(function()
        local nfb = compat.fluid_count(e)
        if nfb == 0 then return end
        job:spend(20)
        if e.type == "pipe-to-ground" then
          local i = idx(e.position.x, e.position.y)
          if i then g.ug[i] = e.name end
        end
        local src = idx(e.position.x, e.position.y)
        for k = 1, nfb do
          local fluid = compat.fluid_name(e, k) or false
          for _, c in ipairs(compat.pipe_connections(e, k)) do
            if c.connection_type ~= "underground" and c.target_position then
              local t = idx(c.target_position.x, c.target_position.y)
              if t then
                g.fluid_src[t] = g.fluid_src[t] or {}
                g.fluid_src_fluid[t] = g.fluid_src_fluid[t] or {}
                g.fluid_src_who[t] = g.fluid_src_who[t] or {}
                local s = idx(c.position.x, c.position.y) or src
                table.insert(g.fluid_src[t], s or -1)
                table.insert(g.fluid_src_fluid[t], fluid)
                table.insert(g.fluid_src_who[t], { name = e.name, x = e.position.x, y = e.position.y })
              end
            end
          end
        end
      end)
    end })
  end

  -- agent-supplied areas to keep clear and belts planned but not built yet
  local avoid = g.avoid
  job:once("grid_planned", 200, function()
  for _, b in ipairs(opts.avoid or {}) do
    for x = math.floor(b[1]), math.ceil(b[3]) - 1 do
      for y = math.floor(b[2]), math.ceil(b[4]) - 1 do
        local i = idx(x, y)
        if i then avoid[i] = true end
      end
    end
  end
  for _, b in ipairs(opts.planned or {}) do
    if type(b) == "table" and tonumber(b[1]) and tonumber(b[2]) then
      add_belt("transport-belt", "transport-belt", tonumber(b[1]), tonumber(b[2]), tonumber(b[3]) or 0, nil,
        { kind = "planned" })
    end
  end
  end)

  -- lazy, memoized legality
  local known_chunk = {}
  local blocked_memo, soft_memo = g.blocked, g.soft
  local function known(x, y)
    local k = math.floor(x / 32) .. "," .. math.floor(y / 32)
    local v = known_chunk[k]
    if v == nil then
      v = vision.is_known(surface, force, { x = x, y = y })
      known_chunk[k] = v
    end
    return v
  end
  -- is the tile at map position (x, y) explored? (reports never describe what stands on unexplored ground)
  g.known_xy = function(x, y) return known(math.floor(x), math.floor(y)) end
  local function check(i)
    local x, y = (i % W) + x1, math.floor(i / W) + y1
    if avoid[i] or not known(x, y) then return true end
    job:spend(30)
    local pos = { x + 0.5, y + 0.5 }
    local fits = surface.can_place_entity({ name = opts.place_name, position = pos, direction = 0, force = force,
      build_check_type = defines.build_check_type.blueprint_ghost, forced = true })
    if not fits then return true end
    local tile_area = { { x + 0.05, y + 0.05 }, { x + 0.95, y + 0.95 } }
    if surface.count_entities_filtered({ area = tile_area, type = "cliff", limit = 1 }) > 0 then return true end
    local obstacles = surface.find_entities_filtered({ area = tile_area, type = { "tree", "simple-entity" } })
    if #obstacles > 0 then
      if not opts.clear_obstacles then return true end
      soft_memo[i] = obstacles
    end
    return false
  end
  g.blocked = setmetatable({}, { __index = function(t, i)
    local v = blocked_memo[i]
    if v == nil then
      v = check(i)
      blocked_memo[i] = v
    end
    rawset(t, i, v)
    return v
  end })
  g.soft = setmetatable({}, { __index = function(_, i)
    local _ = g.blocked[i]
    return soft_memo[i] ~= nil
  end })
  g.obstacles = soft_memo
  return g
end

return M
