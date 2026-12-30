-- route_belt / route_pipe RPCs: resolve endpoints, scan the area, search,
-- validate, and return build steps (usable by build_plan). Read-only.
local companion = require("scripts.companion")
local compat = require("scripts.compat")
local vision = require("scripts.vision")
local core = require("scripts.route.core")
local scan = require("scripts.route.scan")
local slices = require("scripts.slices")

local M = {}

local MAX_SIDE = 160           -- grid side limit (tiles)
local DEFAULT_MARGIN = 12
local MAX_RETRIES = 3
local MAX_PIPE_RETRIES = 8
local DIR_NAME = { [0] = "north", "east", "south", "west" }

local function d4(dir16) return math.floor((tonumber(dir16) or 0) / 4) % 4 end

local function underground_for(belt)
  local ug = belt:gsub("transport%-belt", "underground-belt")
  if ug == belt then ug = "underground-belt" end
  return ug
end

-- Whole-number coordinates name a tile: look at its centre.
local function tile_point(pos)
  local x, y = pos.x, pos.y
  if x == math.floor(x) then x = x + 0.5 end
  if y == math.floor(y) then y = y + 0.5 end
  return { x = x, y = y }
end

-- Items the character has, or can hand-craft now (recipe unlocked).
local function obtainable(c, item)
  if c.get_item_count(item) > 0 then return true end
  local r = c.force.recipes[item]
  return r ~= nil and r.enabled
end

local function own_entity(c, pos, filter)
  pos = tile_point(pos)
  vision.require_known(c.surface, c.force, pos, "what is there")
  local f = { position = pos, radius = 1.2, force = c.force }
  for k, v in pairs(filter or {}) do f[k] = v end
  local best, bd
  for _, e in ipairs(c.surface.find_entities_filtered(f)) do
    local dx, dy = e.position.x - pos.x, e.position.y - pos.y
    local d = dx * dx + dy * dy
    if not bd or d < bd then best, bd = e, d end
  end
  return best
end

local function fmt_pos(x, y) return string.format("(%.1f, %.1f)", x, y) end

-- Every free (unconnected, not underground) fluid connection of e:
-- { {tile = {x, y}, src = {x, y}, fluid = name|false, box = k}, ... }
local function free_connections(e)
  local out = {}
  for k = 1, compat.fluid_count(e) do
    local fluid = compat.fluid_name(e, k) or false
    for _, conn in ipairs(compat.pipe_connections(e, k)) do
      if conn.connection_type ~= "underground" and conn.target_position and not conn.target then
        local tp = conn.target_position
        out[#out + 1] = { tile = { math.floor(tp.x), math.floor(tp.y) },
          src = { math.floor(conn.position.x), math.floor(conn.position.y) }, fluid = fluid, box = k }
      end
    end
  end
  return out
end

-- An own fluid entity covering tile (x, y), or nil.
local function own_fluid_entity_on(c, x, y)
  for _, e in ipairs(c.surface.find_entities_filtered({ area = { { x + 0.1, y + 0.1 }, { x + 0.9, y + 0.9 } }, force = c.force })) do
    if compat.fluid_count(e) > 0 then return e end
  end
  return nil
end

-- Endpoint spec -> { tile = {x, y}, dirs = {d...}|nil, join = belt entity|nil, src = {x,y}|nil, label }
-- Pipes on a fluid entity -> { cands = free_connections(e), entity = e, label }
local function resolve(c, spec, role, kind)
  if type(spec) ~= "table" or type(spec.x) ~= "number" or type(spec.y) ~= "number" then
    error(role .. " needs {x, y}")
  end
  local port = spec.port or "tile"
  local pos = { x = spec.x, y = spec.y }
  local dirs = spec.direction ~= nil and { d4(spec.direction) } or nil
  if kind == "pipe" and port == "tile" then
    -- a tile holding one of your pipes (tanks, machines...) joins it at a free connection
    local tx, ty = math.floor(pos.x), math.floor(pos.y)
    local e = own_fluid_entity_on(c, tx, ty)
    if e then
      local cands = free_connections(e)
      if #cands == 0 then
        error(string.format("%s: every fluid connection of the %s at %s is already connected", role, e.name,
          fmt_pos(e.position.x, e.position.y)))
      end
      return { cands = cands, entity = e, label = e.name .. " at " .. fmt_pos(e.position.x, e.position.y) }
    end
    return { tile = { tx, ty }, label = "tile" }
  elseif kind == "pipe" and port == "fluid" then
    local e = own_entity(c, pos, nil)
    local nfb = e and compat.fluid_count(e) or 0
    if nfb == 0 then error(role .. ": no fluid entity of your force at that position") end
    local cands = free_connections(e)
    if #cands == 0 then error(role .. ": every fluid connection of that " .. e.name .. " is already connected") end
    return { cands = cands, entity = e, label = e.name .. " fluid connection" }
  end
  if port == "tile" then
    return { tile = { math.floor(pos.x), math.floor(pos.y) }, dirs = dirs, label = "tile" }
  elseif port == "drop" then
    local e = own_entity(c, pos, { type = { "mining-drill", "inserter" } })
    if not e then error(role .. ": no mining drill or inserter of your force at that position") end
    local p = e.drop_position
    return { tile = { math.floor(p.x), math.floor(p.y) }, dirs = dirs, label = e.name .. " output" }
  elseif port == "pickup" then
    local e = own_entity(c, pos, { type = "inserter" })
    if not e then error(role .. ": no inserter of your force at that position") end
    local p = e.pickup_position
    return { tile = { math.floor(p.x), math.floor(p.y) }, dirs = dirs, label = e.name .. " pickup" }
  elseif port == "belt" then
    local e = own_entity(c, pos, { type = { "transport-belt", "underground-belt" } })
    if not e then error(role .. ": no belt of your force at that position") end
    return { belt = e, label = e.name }
  elseif port == "fluid" then
    local e = own_entity(c, pos, nil)
    local nfb = e and compat.fluid_count(e) or 0
    if nfb == 0 then error(role .. ": no fluid entity of your force at that position") end
    for k = 1, nfb do
      for _, conn in ipairs(compat.pipe_connections(e, k)) do
        if conn.connection_type ~= "underground" and conn.target_position and not conn.target then
          local tp = conn.target_position
          return { tile = { math.floor(tp.x), math.floor(tp.y) }, src = { math.floor(conn.position.x), math.floor(conn.position.y) },
            label = e.name .. " fluid connection" }
        end
      end
    end
    error(role .. ": every fluid connection of that " .. e.name .. " is already connected")
  end
  error("port must be tile, drop, pickup, belt or fluid")
end

local function unit(d) return core.DX[d], core.DY[d] end

-- ------------------------------------------------------------ pipe endpoints
-- Fluids known at an endpoint: an entity's free connections, or, for a plain
-- tile, the lines whose connections point at it.
local function endpoint_fluids(g, ep)
  local set, list = {}, {}
  local function add(f) if f and not set[f] then set[f] = true; list[#list + 1] = f end end
  if ep.plain then
    local t = ep.cands[1].tile
    local i = g.idx(t[1], t[2])
    for _, f in ipairs(i and g.fluid_src_fluid[i] or {}) do add(f) end
  else
    for _, cd in ipairs(ep.cands) do add(cd.fluid) end
  end
  return set, list
end

-- Decide the route's fluid, keep the endpoint candidates that may carry it
-- and are legal, and fill endpoint/endpoint_src. Returns starts, goal_tiles,
-- fluid (or nil when unknown), notes. Errors explain an unusable end.
function M.pipe_endpoints(view, g, from, to, params, endpoint, endpoint_src)
  local notes = {}
  local fluid = params.fluid
  if fluid ~= nil then
    if type(fluid) ~= "string" or fluid == "" then error("fluid must be a fluid name") end
    local ok, known = pcall(function() return prototypes.fluid[fluid] end)
    if ok and not known then error("no fluid called '" .. fluid .. "'") end
  else
    local fs, fl = endpoint_fluids(g, from)
    local ts, tl = endpoint_fluids(g, to)
    local both = {}
    if #fl > 0 and #tl > 0 then
      for _, f in ipairs(fl) do if ts[f] then both[#both + 1] = f end end
      if #both == 0 then
        local function what(ep)
          if ep.plain then return fmt_pos(ep.cands[1].tile[1] + 0.5, ep.cands[1].tile[2] + 0.5) .. " is next to" end
          return ep.label .. " carries"
        end
        error(string.format("no pipe route: from %s %s and to %s %s — a pipe between them would mix the fluids, so it "
          .. "is refused", what(from), table.concat(fl, "/"), what(to), table.concat(tl, "/")))
      end
    else
      both = #fl > 0 and fl or tl
    end
    if #both == 1 then
      fluid = both[1]
    elseif #both > 1 then
      -- an entity with several fluid boxes: keep the old choice (its first
      -- free connection) when both ends share that fluid, else its first free
      -- connection of a shared fluid; fluid= overrides. An unknown (empty,
      -- unfiltered) first connection decides nothing here.
      local shared = {}
      for _, f in ipairs(both) do shared[f] = true end
      for _, ep in ipairs({ from, to }) do
        if not fluid and not ep.plain and ep.entity then
          local pick = ep.cands[1].fluid
          if pick and not shared[pick] then
            pick = nil
            for _, cd in ipairs(ep.cands) do
              if cd.fluid and shared[cd.fluid] then pick = cd.fluid; break end
            end
          end
          if pick then
            fluid = pick
            notes[#notes + 1] = string.format("%s has free connections for %s; used the %s one — pass fluid= to "
              .. "choose another", ep.entity.name, table.concat(both, ", "), fluid)
          end
        end
      end
    end
  end

  -- an entity end keeps only connections that may carry the route's fluid
  for _, ep in ipairs({ from, to }) do
    if not ep.plain and ep.entity and fluid then
      local keep, carry = {}, {}
      for _, cd in ipairs(ep.cands) do
        if cd.fluid == false or cd.fluid == fluid then keep[#keep + 1] = cd else carry[cd.fluid] = true end
      end
      if #keep == 0 then
        local names = {}
        for f in pairs(carry) do names[#names + 1] = f end
        table.sort(names)
        error(string.format("no pipe route: %s has no free connection for %s (its free connections carry %s)",
          ep.label, fluid, table.concat(names, ", ")))
      end
      ep.cands = keep
    end
  end
  for _, ep in ipairs({ from, to }) do
    for _, cd in ipairs(ep.cands) do
      if cd.src then
        local si = g.idx(cd.src[1], cd.src[2])
        if si then endpoint_src[si] = true end
      end
    end
  end

  local fluid_conflict = false
  local function check(cd)
    local tx, ty = cd.tile[1], cd.tile[2]
    local i = g.idx(tx, ty)
    local where = fmt_pos(tx + 0.5, ty + 0.5)
    if not i then return nil, "tile " .. where .. " is outside the routing area" end
    if g.blocked[i] or (g.belt and g.belt[i]) then
      local what = view.surface.find_entities_filtered({ area = { { tx + 0.1, ty + 0.1 }, { tx + 0.9, ty + 0.9 } }, limit = 1 })[1]
      return nil, string.format("tile %s is not free%s", where,
        what and (": " .. what.name .. " is there") or " (unexplored, water, cliff or kept free)")
    end
    local bad = {}
    local fl, who = g.fluid_src_fluid[i], g.fluid_src_who[i]
    for k, s_ in ipairs(g.fluid_src[i] or {}) do
      local held = fl and fl[k]
      if not endpoint_src[s_] and not (fluid and held == fluid) then
        local w = who and who[k]
        bad[#bad + 1] = string.format("%s %s holding %s", w and w.name or "a fluid connection",
          w and fmt_pos(w.x, w.y) or "", held or "nothing (empty, so its fluid is unknown)")
      end
    end
    if #bad > 0 then
      fluid_conflict = true
      return nil, string.format("tile %s touches %s", where, table.concat(bad, ", "))
    end
    return i
  end

  local function legal(ep, role)
    local out, why = {}, {}
    for _, cd in ipairs(ep.cands) do
      local i, reason = check(cd)
      if i then out[#out + 1] = i else why[#why + 1] = reason end
    end
    if #out == 0 then
      local hint
      if fluid_conflict and not fluid then
        hint = "the route's fluid is unknown, so every line next to it counts as foreign — pass fluid=<name> to join a "
          .. "line of that fluid, or start/end on the existing pipe itself"
      elseif fluid_conflict then
        hint = "a pipe there would connect to another fluid line — pick a tile next to " .. fluid
          .. " pipes only, or start/end on the existing pipe itself"
      else
        hint = "pick a free tile next to it, or start/end on the pipe or a port of the entity there"
      end
      error(string.format("no pipe route: no usable %s%s: %s — %s", role, ep.plain and "" or (" at " .. ep.label),
        table.concat(why, "; ", 1, math.min(#why, 4)) .. (#why > 4 and "; …" or ""), hint))
    end
    return out
  end

  local s_list = legal(from, "start")
  local g_list = legal(to, "goal")
  local starts, goal_tiles = {}, {}
  for _, i in ipairs(s_list) do starts[#starts + 1] = { tile = i }; endpoint[i] = true end
  for _, i in ipairs(g_list) do goal_tiles[i] = true; endpoint[i] = true end
  if from.plain and to.plain and goal_tiles[s_list[1]] then error("from and to are the same tile") end
  return starts, goal_tiles, fluid, notes
end

-- Why a pipe search found nothing: budget, foreign lines in the way, no undergrounds.
function M.pipe_failure(g, opts, stats, expansions, from, to, fluid, why)
  if stats and stats.exhausted then
    return string.format("no pipe route from %s to %s: search limit reached (%d expansions, max_expansions=%d) — "
      .. "pass a larger max_expansions, a smaller margin, or route it in segments", from.label, to.label, expansions,
      opts.max_expansions)
  end
  local parts = { string.format("no pipe route from %s to %s (no legal path after %d expansions; fluid %s)",
    from.label, to.label, expansions, fluid or "unknown") }
  local seen, lines = {}, {}
  for i in pairs(stats and stats.fluid_refused or {}) do
    local fl, who = g.fluid_src_fluid[i] or {}, g.fluid_src_who[i] or {}
    for k, w in ipairs(who) do
      local held = fl[k]
      if not (fluid and held == fluid) then
        local key = string.format("%s %s %s", w.name, fmt_pos(w.x, w.y), held or "empty")
        if not seen[key] then seen[key] = true; lines[#lines + 1] = key end
      end
    end
  end
  table.sort(lines)
  if #lines > 0 then
    parts[#parts + 1] = string.format("tiles next to other fluid lines are off limits (%d line pieces, e.g. %s)",
      #lines, table.concat(lines, ", ", 1, math.min(#lines, 5)))
    if not fluid then parts[#parts + 1] = "the route's fluid is unknown, so every existing line counts as foreign — pass fluid=<name>" end
  end
  if why then parts[#parts + 1] = "last conflict: " .. why end
  if not opts.allow_ug then
    parts[#parts + 1] = "pipe-to-ground was not used (allow_underground=false, or not carried and not craftable) — "
      .. "it passes under foreign lines"
  else
    parts[#parts + 1] = "try a larger margin or other endpoints"
  end
  return table.concat(parts, "; ")
end

-- ------------------------------------------------------------ belt endpoints
-- A belt-like thing on the grid (#16), in words.
-- g given: a belt on unexplored ground is not described (fog of war).
local function who_text(w, g)
  if not w then return "a belt" end
  if g and g.known_xy and w.x and not g.known_xy(w.x, w.y) then return "a belt on unexplored ground" end
  local at = fmt_pos(w.x, w.y)
  if w.kind == "ghost" then return "a ghost of " .. w.name .. " at " .. at end
  if w.kind == "queued" then
    return string.format("%s at %s queued in job #%s%s", w.name, at, tostring(w.job), w.by and (" of " .. w.by) or "")
  end
  if w.kind == "planned" then return "a planned belt (planned_belts) at " .. at end
  return w.name .. " at " .. at
end
M.who_text = who_text

local function tile_text(g, i)
  local lx, ly = core.xy(g, i)
  return fmt_pos(lx + g.x0 + 0.5, ly + g.y0 + 0.5)
end

-- Why a belt search found nothing: budget, foreign belts in the way (built,
-- ghosts, queued, planned), belts that would feed the route, undergrounds.
function M.belt_failure(g, opts, stats, expansions, from, to, why)
  local head = string.format("no belt route from %s to %s", from.label, to.label)
  if stats and stats.exhausted then
    return string.format("%s: search limit reached (%d expansions) — pass a smaller margin or route it in segments",
      head, expansions)
  end
  local parts = { string.format("%s (no legal path after %d expansions)", head, expansions) }
  -- not-yet-built belts first: they are the ones an agent doesn't see on the map
  local RANK = { queued = 1, ghost = 2, planned = 3 }
  local seen, items, n = {}, {}, 0
  for i in pairs(stats and stats.belt_refused or {}) do
    n = n + 1
    local w = g.belt_who[i]
    local t = who_text(w, g)
    if not seen[t] then seen[t] = true; items[#items + 1] = { t = t, r = RANK[w and w.kind] or 4 } end
  end
  table.sort(items, function(a, b) if a.r ~= b.r then return a.r < b.r end return a.t < b.t end)
  local list = {}
  for k, it in ipairs(items) do list[k] = it.t end
  if n > 0 then
    parts[#parts + 1] = string.format("the route never builds over a belt that is not part of it: %d tile(s) refused, "
      .. "e.g. %s", n, table.concat(list, ", ", 1, math.min(#list, 5)) .. (#list > 5 and ", …" or ""))
  end
  local fed, fl = 0, {}
  local fseen = {}
  for i in pairs(stats and stats.feed_refused or {}) do
    fed = fed + 1
    local t = who_text(g.feed_who[i], g)
    if not fseen[t] then fseen[t] = true; fl[#fl + 1] = t end
  end
  table.sort(fl)
  if fed > 0 then
    parts[#parts + 1] = string.format("%d tile(s) are skipped because a foreign belt outputs into them (it would pour "
      .. "its items into the route), e.g. from %s", fed, table.concat(fl, ", ", 1, math.min(#fl, 3)))
  end
  if stats and (stats.ug_refused or 0) > 0 then
    parts[#parts + 1] = string.format("%d underground span(s) skipped: a foreign %s on the same line could pair with "
      .. "one of its ends", stats.ug_refused, opts.ug_name)
  end
  if why then parts[#parts + 1] = "last conflict: " .. why end
  if not opts.allow_ug then
    parts[#parts + 1] = "undergrounds were not used (allow_underground=false, or not carried and not craftable) — they "
      .. "pass under other belts"
  else
    parts[#parts + 1] = "try a larger margin, other endpoints, or route it in segments"
  end
  parts[#parts + 1] = "trees/rocks are already felled unless clear_obstacles=false"
  return table.concat(parts, "; ")
end

function M.route(params, kind, job)
  job = slices.job(job)
  local c = companion.require_companion()
  local view = job:view(c)
  local is_belt = kind == "belt"
  local place = is_belt and (params.belt or "transport-belt") or (params.pipe or "pipe")
  local ug_name = params.underground or (is_belt and underground_for(place) or "pipe-to-ground")
  local proto, ug_proto = prototypes.entity[place], prototypes.entity[ug_name]
  if not proto then error("no entity called '" .. place .. "'") end
  -- allow_underground: true/false, or nil = only if the character has or can craft them
  local allow_ug = ug_proto ~= nil
  if params.allow_underground == false then allow_ug = false
  elseif params.allow_underground == nil then allow_ug = allow_ug and obtainable(c, ug_name) end
  local ug_max = 5
  if ug_proto then
    pcall(function() ug_max = ug_proto.max_underground_distance or ug_max end)
    if not is_belt then
      pcall(function()
        for _, pc in pairs(ug_proto.fluidbox_prototypes[1].pipe_connections) do
          if pc.connection_type == "underground" and pc.max_underground_distance then ug_max = pc.max_underground_distance end
        end
      end)
    end
  end

  -- the ends and the area are settled once, at the start
  local ends = job:once("ends", 100, function()
  local from = resolve(c, params.from, "from", kind)
  local to = resolve(c, params.to, "to", kind)
  if from.belt then
    -- continue an existing belt: start on the tile it outputs into
    local e = from.belt
    local dx, dy = unit(d4(e.direction))
    from = { tile = { math.floor(e.position.x) + dx, math.floor(e.position.y) + dy }, dirs = from.dirs, continues = e, label = from.label }
  end

  -- pipes: every endpoint is a list of candidate tiles (a plain tile is one)
  if not is_belt then
    for _, ep in ipairs({ from, to }) do
      if not ep.cands then ep.cands = { { tile = ep.tile, src = ep.src, fluid = false } }; ep.plain = ep.src == nil end
    end
  end

  -- grid bounds
  local pts = {}
  if is_belt then
    pts[1] = from.tile or { math.floor(to.belt.position.x), math.floor(to.belt.position.y) }
    pts[2] = to.tile or { math.floor(to.belt.position.x), math.floor(to.belt.position.y) }
  else
    for _, ep in ipairs({ from, to }) do
      for _, cd in ipairs(ep.cands) do pts[#pts + 1] = cd.tile end
    end
  end
  local margin = math.max(2, math.min(tonumber(params.margin) or DEFAULT_MARGIN, 40))
  local x1, y1, x2, y2 = pts[1][1], pts[1][2], pts[1][1], pts[1][2]
  for _, t in ipairs(pts) do
    x1, y1 = math.min(x1, t[1]), math.min(y1, t[2])
    x2, y2 = math.max(x2, t[1]), math.max(y2, t[2])
  end
  x1, y1, x2, y2 = x1 - margin, y1 - margin, x2 + margin, y2 + margin
  if x2 - x1 + 1 > MAX_SIDE or y2 - y1 + 1 > MAX_SIDE then
    error(string.format("the endpoints are too far apart for one route (area %dx%d > %d) — route it in segments",
      x2 - x1 + 1, y2 - y1 + 1, MAX_SIDE))
  end
  return { from = from, to = to, x1 = x1, y1 = y1, x2 = x2, y2 = y2 }
  end)
  local from, to, x1, y1, x2, y2 = ends.from, ends.to, ends.x1, ends.y1, ends.x2, ends.y2
  for _, e in pairs({ from.continues or false, from.entity or false, to.belt or false, to.entity or false }) do
    if e and not e.valid then error("the entity at one end of the route was removed while it was planned") end
  end
  local g = scan.build({ surface = view.surface, force = view.force, place_name = place, fluid = not is_belt,
    clear_obstacles = params.clear_obstacles ~= false, avoid = params.avoid, planned = params.planned_belts,
    -- replace=true cancels this character's queue before the route is built: its queued belts don't count
    skip_lane = params.replace_queue == true and companion.context() or nil }, x1, y1, x2, y2, job)

  local plan = job:once("plan", 200, function()
  local endpoint, endpoint_src, feed_ok = {}, {}, {}
  local route_fluid, pipe_notes
  local s_i, goal_tiles, goal_dirs, join_info, starts
  if not is_belt then
    starts, goal_tiles, route_fluid, pipe_notes = M.pipe_endpoints(view, g, from, to, params, endpoint, endpoint_src)
    goal_dirs, join_info = nil, {}
  else
  s_i = from.tile and g.idx(from.tile[1], from.tile[2])
  if not s_i then error("from is outside the routing area") end
  -- a start on an occupied tile can't route at all ("0 expansions"): say why
  local s_at = fmt_pos(from.tile[1] + 0.5, from.tile[2] + 0.5)
  if from.continues then
    if g.belt[s_i] then
      error(string.format("%s at %s already outputs into %s — the route never builds over a belt; continue from the "
        .. "end of that line (trace_belt shows where it ends)", from.label,
        fmt_pos(from.continues.position.x, from.continues.position.y), who_text(g.belt_who[s_i], g)))
    end
    feed_ok[s_i] = true
  elseif g.belt[s_i] then
    error(string.format("the start tile %s holds %s — the route never builds over a belt; start on a free tile, or "
      .. 'with port="belt" on your belt to continue it from its output end', s_at, who_text(g.belt_who[s_i], g)))
  elseif g.feed[s_i] then
    error(string.format("%s outputs into the start tile %s, so its items would flow into the route — start with "
      .. 'port="belt" on that belt to continue it, or on a tile no belt outputs into', who_text(g.feed_who[s_i], g), s_at))
  end
  if g.blocked[s_i] then
    local tx, ty = from.tile[1] + 0.5, from.tile[2] + 0.5
    local what = view.surface.find_entities_filtered({ position = { tx, ty }, radius = 0.5, limit = 1 })[1]
    error(string.format("the start tile (%.1f, %.1f) is not free%s — start on a free tile next to it, or use a port "
      .. "(drop/pickup/belt) of the entity there", tx, ty, what and (": " .. what.name .. " is there") or ""))
  end
  endpoint[s_i] = true
  if from.src then local si = g.idx(from.src[1], from.src[2]); if si then endpoint_src[si] = true end end

  goal_tiles, goal_dirs = {}, nil
  join_info = {}
  if to.belt then
    local e = to.belt
    local bx, by = math.floor(e.position.x), math.floor(e.position.y)
    local bd = d4(e.direction)
    goal_dirs = {}
    local why_not = {}
    for d = 0, 3 do
      local nx, ny = bx - core.DX[d], by - core.DY[d]   -- tile from which facing d points into the belt
      local ni = g.idx(nx, ny)
      if ni and d ~= core.opposite(bd) then
        if g.belt[ni] then
          why_not[#why_not + 1] = who_text(g.belt_who[ni], g) .. " is there"
        elseif g.feed[ni] then
          why_not[#why_not + 1] = who_text(g.feed_who[ni], g) .. " outputs into " .. fmt_pos(nx + 0.5, ny + 0.5)
        else
          goal_tiles[ni] = true
          goal_dirs[ni] = { [d] = true }
          endpoint[ni] = true
          join_info[ni] = (d == bd) and "extends" or "side"
        end
      end
    end
    if next(goal_tiles) == nil then
      error(string.format("no belt route: %s at %s has no free side to join (%s)", to.label,
        fmt_pos(e.position.x, e.position.y), table.concat(why_not, "; ")))
    end
  else
    local t_i = g.idx(to.tile[1], to.tile[2])
    if not t_i then error("to is outside the routing area") end
    local t_at = fmt_pos(to.tile[1] + 0.5, to.tile[2] + 0.5)
    if g.belt[t_i] then
      error(string.format("the goal tile %s holds %s — the route never builds over a belt; end on a free tile, or "
        .. 'with port="belt" on your belt to join it', t_at, who_text(g.belt_who[t_i], g)))
    elseif g.feed[t_i] then
      error(string.format("%s outputs into the goal tile %s, so it would side-load into the route's last belt — end "
        .. 'on another tile, or with port="belt" on a belt to join it', who_text(g.feed_who[t_i], g), t_at))
    end
    goal_tiles[t_i] = true
    endpoint[t_i] = true
    if to.dirs and is_belt then goal_dirs = { [t_i] = { [to.dirs[1]] = true } } end
    if to.src then local ti = g.idx(to.src[1], to.src[2]); if ti then endpoint_src[ti] = true end end
  end
  if s_i and goal_tiles[s_i] then error("from and to are the same tile") end
  starts = { { tile = s_i, dirs = from.dirs } }
  end
  return { endpoint = endpoint, endpoint_src = endpoint_src, feed_ok = feed_ok, starts = starts, goal_tiles = goal_tiles,
    goal_dirs = goal_dirs, join_info = join_info, fluid = route_fluid, notes = pipe_notes }
  end)
  local route_fluid, pipe_notes, join_info = plan.fluid, plan.notes, plan.join_info

  local cost = params.costs or {}
  local opts = {
    kind = kind, starts = plan.starts, goal_tiles = plan.goal_tiles, goal_dirs = plan.goal_dirs, fluid = route_fluid,
    endpoint = plan.endpoint, endpoint_src = plan.endpoint_src, allow_ug = allow_ug, ug_name = ug_name, ug_max = ug_max,
    cost = { step = cost.step, turn = cost.turn, ug = cost.underground, soft = cost.obstacle, near_belt = cost.near_belt },
    max_expansions = math.min(tonumber(params.max_expansions) or 60000, 200000), banned = {},
    allow_touch = params.through_inserters == true, feed_ok = plan.feed_ok,
  }

  local try = job:state("try", function() return { attempt = 1, expansions = 0, banned = opts.banned } end)
  opts.banned = try.banned
  while not try.done do
    local path, stats = core.search(g, opts, job, "search")
    try.expansions = try.expansions + (stats.expansions or 0)
    try.stats, try.pl = stats, nil
    if path then
      job:spend(5 * #path)
      local pl = core.placements(g, path, kind)
      local bad
      if is_belt then
        bad, try.why = core.validate_belts(g, pl, ug_max, ug_name)
      else
        bad, try.why = core.validate_pipes(g, pl, ug_max)
      end
      if bad then opts.banned[bad] = true else try.pl = pl end
    end
    job:drop("search")
    try.attempt = try.attempt + 1
    try.done = not path or try.pl ~= nil or try.attempt > (is_belt and MAX_RETRIES or MAX_PIPE_RETRIES) + 1
  end
  local stats, pl, why, expansions = try.stats, try.pl, try.why, try.expansions
  if not pl then
    if not is_belt then error(M.pipe_failure(g, opts, stats, expansions, from, to, route_fluid, why)) end
    error(M.belt_failure(g, opts, stats, expansions, from, to, why))
  end

  -- Did avoiding inserter/drill tiles make the route longer? Say so (it used
  -- to detour silently): a quick second search that may pass through them.
  local detour = job:state("detour")
  if is_belt and not opts.allow_touch and next(g.touch) ~= nil and not detour.done then
    local o2 = {}
    for k, v in pairs(opts) do o2[k] = v end
    o2.allow_touch, o2.banned, o2.max_expansions = true, {}, math.min(opts.max_expansions, 30000)
    local p2 = core.search(g, o2, job, "search2")
    if p2 then detour.tiles = #pl - #core.placements(g, p2, kind) end
    detour.done = true
    job:drop("search2")
  end

  -- Safety net: nothing may stand on a tile of the route (checked against the
  -- live map, not the grid). hits[k] = what stands on the k-th tile.
  local hits = job:state("hits")
  if is_belt then
    job:range("live_check", 1, #pl, 30, function(k)
      local lx, ly = core.xy(g, pl[k].tile)
      local box = { { lx + x1 + 0.05, ly + y1 + 0.05 }, { lx + x1 + 0.95, ly + y1 + 0.95 } }
      local hit = view.surface.find_entities_filtered({ area = box, type = scan.BELT_TYPES, limit = 1 })[1]
      if hit then hits[k] = hit.name .. " at " .. fmt_pos(hit.position.x, hit.position.y) return end
      local gh
      pcall(function() gh = view.surface.find_entities_filtered({ area = box, ghost_type = scan.BELT_TYPES, limit = 1 })[1] end)
      if gh then hits[k] = "a ghost of " .. gh.ghost_name .. " at " .. fmt_pos(gh.position.x, gh.position.y) return end
      if g.belt[pl[k].tile] then hits[k] = who_text(g.belt_who[pl[k].tile], g) end
    end)
  end

  -- from here on nothing yields
  -- placements -> steps in map coordinates
  local steps, bill, turns, ug_pairs = {}, {}, 0, 0
  local mine_first, mine_seen = {}, {}
  local prev_d
  for _, p in ipairs(pl) do
    local lx, ly = core.xy(g, p.tile)
    local x, y = lx + x1 + 0.5, ly + y1 + 0.5
    local item = (p.kind == "belt" or p.kind == "pipe") and place or ug_name
    local step = { item = item, x = x, y = y, direction = p.d * 4 }
    if p.ug_type then step.underground_type = p.ug_type end
    steps[#steps + 1] = step
    bill[item] = (bill[item] or 0) + 1
    if p.kind == "ug" and p.ug_type == "input" then ug_pairs = ug_pairs + 1 end
    if is_belt and prev_d and prev_d ~= p.d then turns = turns + 1 end
    prev_d = p.d
    for _, o in ipairs(g.obstacles[p.tile] or {}) do
      -- a tree overlapping two path tiles is listed once
      local k = string.format("%.2f,%.2f", o.position.x, o.position.y)
      if o.valid and not mine_seen[k] then
        mine_seen[k] = true
        mine_first[#mine_first + 1] = { name = o.name, x = o.position.x, y = o.position.y }
      end
    end
  end
  if not is_belt then
    local n = 0
    for _, p in ipairs(pl) do if p.kind == "ptg" then n = n + 1 end end
    ug_pairs = math.floor(n / 2)
  end

  local effects = {}
  local last = pl[#pl]
  if to.belt and last then
    local kindj = join_info[last.tile]
    if kindj == "extends" then
      effects[#effects + 1] = "the last belt feeds " .. to.label .. " from behind (extends it)"
    else
      local e = to.belt
      local behind = g.idx(math.floor(e.position.x) - core.DX[d4(e.direction)], math.floor(e.position.y) - core.DY[d4(e.direction)])
      local fed = behind and g.feed[behind]
      if fed then
        effects[#effects + 1] = "side-loads onto " .. to.label .. " (items go onto the lane nearest this belt)"
      else
        effects[#effects + 1] = "joins " .. to.label .. " from the side while nothing feeds it from behind, so that belt becomes a curve"
      end
    end
  end
  if from.continues then effects[#effects + 1] = "continues " .. from.label .. " from its output end" end
  local warnings, overbuild = {}, {}
  if is_belt then
    -- belts passed underneath (fine: an underground does not touch them)
    local under = 0
    for k, p in ipairs(pl) do
      local q = pl[k + 1]
      if p.kind == "ug" and p.ug_type == "input" and q then
        local t = core.neighbour(g, p.tile, p.d)
        while t and t ~= q.tile do
          if g.belt[t] then under = under + 1 end
          t = core.neighbour(g, t, p.d)
        end
      end
    end
    if under > 0 then
      effects[#effects + 1] = string.format("passes under %d belt tile(s) of other lines with undergrounds", under)
    end
    -- a required last direction that points into a belt not joined on purpose
    if not to.belt and last then
      local o = core.neighbour(g, last.tile, last.d)
      if o and g.belt[o] then
        warnings[#warnings + 1] = string.format("the last belt at %s outputs into %s, a belt that is not part of this "
          .. "route (it extends or side-loads it) — pass another direction, or end with port=\"belt\" on it if that "
          .. "is the plan", tile_text(g, last.tile), who_text(g.belt_who[o], g))
      end
    end
    for k, st in ipairs(steps) do
      local w = hits[k]
      if w then
        overbuild[#overbuild + 1] = w
        warnings[#warnings + 1] = string.format("the route places %s on %s where %s already is — building it would "
          .. "fail or replace that belt", st.item, fmt_pos(st.x, st.y), w)
      end
    end
  end
  for _, n in ipairs(pipe_notes or {}) do effects[#effects + 1] = n end
  if not is_belt and route_fluid and pl[1] then
    -- say where the new pipe joins an existing network of its fluid
    local joined = {}
    for _, p in ipairs(pl) do
      local fl, who = g.fluid_src_fluid[p.tile], g.fluid_src_who[p.tile]
      for k, s_ in ipairs(g.fluid_src[p.tile] or {}) do
        local connects = p.kind == "pipe" or s_ == core.neighbour(g, p.tile, p.d)
        if connects and fl and fl[k] == route_fluid and who and who[k] then
          local key = fmt_pos(who[k].x, who[k].y)
          if not joined[key] then
            joined[key] = true
            joined[#joined + 1] = who[k].name .. " " .. key
          end
        end
      end
    end
    if #joined > 0 then
      effects[#effects + 1] = "joins the existing " .. route_fluid .. " line at " .. table.concat(joined, ", ", 1, math.min(#joined, 4))
        .. (#joined > 4 and ", …" or "")
    end
  end

  if (detour.tiles or 0) > 0 then
    effects[#effects + 1] = string.format("detoured %d tile(s) to keep clear of inserter pickup/drop and drill "
      .. "drop tiles; pass through_inserters=true to route through them (a belt through an inserter's pickup "
      .. "tile feeds that inserter)", detour.tiles)
  end

  -- inventory check: missing = not carried; unavailable = missing and not craftable now
  local missing, unavailable = {}, {}
  for item, n in pairs(bill) do
    local have = c.get_item_count(item)
    if have < n then
      missing[item] = n - have
      local r = c.force.recipes[item]
      if not (r and r.enabled) then unavailable[#unavailable + 1] = item end
    end
  end

  return {
    kind = kind, fluid = route_fluid, steps = steps, bill = bill, missing = missing, unavailable = unavailable,
    underground_used = allow_ug, mine_first = mine_first, effects = effects,
    warnings = is_belt and warnings or nil, overbuild = is_belt and overbuild or nil,
    length = #pl, turns = turns, underground_pairs = ug_pairs, cost = stats.cost, expansions = expansions,
    from = from.label, to = to.label, start = { x = steps[1].x, y = steps[1].y },
    finish = { x = steps[#steps].x, y = steps[#steps].y, direction = DIR_NAME[last and last.d or 0] },
  }
end

function M.route_belt(params, job) return M.route(params, "belt", job) end
function M.route_pipe(params, job) return M.route(params, "pipe", job) end

return M
