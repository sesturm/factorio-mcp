-- route_rail RPC: lay a rail line along waypoints (straight legs, 90° curves)
-- on the 2x2 rail grid. mode "plan" only checks every piece (placements,
-- trees/rocks to fell, buildings in the way, counts by rail type, bill);
-- mode "ghosts" lays the whole line as ghosts for construction robots. The
-- hand build is the MCP server's job: it queues the plan's placements as
-- build_plan jobs (walking, reach, items from the inventory, trees felled).
-- Geometry: scripts/rail_geometry.lua.
local companion = require("scripts.companion")
local vision = require("scripts.vision")
local placement = require("scripts.placement")
local blueprint = require("scripts.blueprint")
local G = require("scripts.rail_geometry")

local M = {}

local MAX_LISTED = 40
-- Not obstacles for a rail: they move, are mined by the build, or lie under it.
local PASSABLE = { character = true, ["item-entity"] = true, resource = true, corpse = true, ["character-corpse"] = true,
  ["entity-ghost"] = true, ["tile-ghost"] = true, ["item-request-proxy"] = true, tree = true, ["simple-entity"] = true,
  ["deconstructible-tile-proxy"] = true, ["rail-remnants"] = true, unit = true }

local function item_of(name)
  local proto = prototypes.entity[name]
  local list = proto and proto.items_to_place_this
  local it = list and list[1]
  if it then return it.name, math.max(1, it.count or 1) end
  return name, 1
end

local function where(e) return string.format("%s at (%.1f, %.1f)", e.name, e.position.x, e.position.y) end

-- Status of one piece: "built" (that rail is there), "ghost" (its ghost is
-- there), "free", "fell" (only trees/rocks in the way) or "blocked".
local function check_piece(c, p, trees, seen_trees)
  local surface, force = c.surface, c.force
  local pos = { x = p.x, y = p.y }
  local same = surface.find_entities_filtered({ position = pos, name = p.name, force = force, limit = 1 })[1]
  if same and (same.direction == nil or same.direction == p.direction) then return "built" end
  local ghost = surface.find_entities_filtered({ position = pos, ghost_name = p.name, force = force, limit = 1 })[1]
  if ghost and (ghost.direction == nil or ghost.direction == p.direction) then return "ghost" end
  if not vision.is_known(surface, force, pos) then return "blocked", "unexplored ground" end
  local fp = G.footprint(p.name, pos, p.direction, 0.75)
    or placement.footprint(prototypes.entity[p.name], pos, p.direction)
  local nat = placement.natural_in(surface, fp)
  for _, n in ipairs(nat) do
    local k = string.format("%.2f,%.2f", n.position.x, n.position.y)
    if not seen_trees[k] then
      seen_trees[k] = true
      trees[#trees + 1] = n
    end
  end
  -- A train stop needs its rail to exist for the manual check, and the rails
  -- of this line come first: check only its ground and collisions.
  local fits = surface.can_place_entity({ name = p.name, position = pos, direction = p.direction, force = force,
    build_check_type = p.kind ~= "stop" and defines.build_check_type.manual or nil })
  if fits then return "free" end
  -- something other than trees/rocks? (buildings, foreign rails, cliffs, water)
  for _, e in ipairs(surface.find_entities_filtered({ area = fp })) do
    if e.valid and not PASSABLE[e.type] and not (placement.RAIL_TYPES[e.type] and p.kind ~= "stop") then
      return "blocked", "blocked by " .. where(e)
    end
  end
  if #nat > 0 then return "fell" end
  -- a crossing rail that doesn't fit, a cliff edge, water...
  for _, e in ipairs(surface.find_entities_filtered({ area = fp })) do
    if e.valid and placement.RAIL_TYPES[e.type] then return "blocked", "crosses " .. where(e) .. " where rails can't cross" end
  end
  local only_chars = false
  for _, e in ipairs(surface.find_entities_filtered({ area = fp, type = "character" })) do
    if e.valid then only_chars = true end
  end
  if only_chars then return "free" end -- the builder steps aside, robots wait
  return "blocked", placement.explain(c, p.name, pos, p.direction)
end

function M.route_rail(params)
  local c = companion.require_companion()
  local mode = params.mode or "plan"
  if mode ~= "plan" and mode ~= "ghosts" then error('mode must be "plan" or "ghosts"') end
  local plan, why = G.plan(params.waypoints)
  if not plan then error(why) end

  local pieces = {}
  for _, p in ipairs(plan.pieces) do pieces[#pieces + 1] = p end
  local ts = params.train_stop or "none"
  if ts ~= "none" and ts ~= "start" and ts ~= "end" and ts ~= "both" then
    error('train_stop must be "none", "start", "end" or "both"')
  end
  if ts == "start" or ts == "both" then
    -- trains arriving at the start travel against the line's first leg
    pieces[#pieces + 1] = G.stop_for(plan.first, (plan.start_heading + 8) % 16)
    pieces[#pieces].at = "start"
  end
  if ts == "end" or ts == "both" then
    pieces[#pieces + 1] = G.stop_for(plan.last, plan.end_heading)
    pieces[#pieces].at = "end"
  end

  local surface, force = c.surface, c.force
  local trees, seen_trees = {}, {}
  local placements, counts, bill, blocked = {}, {}, {}, {}
  local n_built, n_ghost, n_fell = 0, 0, 0
  for _, p in ipairs(pieces) do
    local status, reason = check_piece(c, p, trees, seen_trees)
    local item, cost = item_of(p.name)
    counts[p.name] = (counts[p.name] or 0) + 1
    if status == "built" then
      n_built = n_built + 1
    elseif status == "ghost" then
      n_ghost = n_ghost + 1
    else
      bill[item] = (bill[item] or 0) + cost
      if status == "fell" then n_fell = n_fell + 1 end
      if status == "blocked" then
        blocked[#blocked + 1] = string.format("%s at (%g, %g): %s", p.name, p.x, p.y, reason)
      end
    end
    placements[#placements + 1] = { entity = p.name, item = item, count = cost, x = p.x, y = p.y,
      direction = p.direction, kind = p.kind, leg = p.leg, corner = p.corner, at = p.at, status = status }
  end

  local missing, unavailable = {}, {}
  for item, n in pairs(bill) do
    local have = c.get_item_count(item)
    if have < n then
      missing[item] = n - have
      local r = force.recipes[item]
      if not (r and r.enabled) then unavailable[#unavailable + 1] = item end
    end
  end

  local tree_list = {}
  for _, t in ipairs(trees) do
    tree_list[#tree_list + 1] = { name = t.name, x = t.position.x, y = t.position.y }
  end
  local corners = {}
  for _, k in ipairs(plan.corners) do
    corners[#corners + 1] = { x = k.x, y = k.y, from = G.DIR_NAME[k.from], to = G.DIR_NAME[k.to], turn = k.turn }
  end
  local legs = {}
  for _, l in ipairs(plan.legs) do
    legs[#legs + 1] = { from = l.a, to = l.b, heading = G.DIR_NAME[l.h] }
  end

  local r = {
    mode = mode, placements = placements, counts = counts, bill = bill, missing = missing, unavailable = unavailable,
    trees = tree_list, blocked = blocked, already_built = n_built, already_ghosts = n_ghost, to_fell_pieces = n_fell,
    corners = corners, legs = legs, start_heading = G.DIR_NAME[plan.start_heading],
    end_heading = G.DIR_NAME[plan.end_heading],
  }
  if #blocked > MAX_LISTED then
    r.blocked_count = #blocked
    local cut = {}
    for i = 1, MAX_LISTED do cut[i] = blocked[i] end
    r.blocked = cut
  end
  if mode == "plan" then return r end

  -- ghosts: all or nothing, so the robots never build half a line
  if #blocked > 0 then
    r.refused = "the line is blocked; nothing was placed"
    r.placed = 0
    return r
  end
  local marked, ghosts = 0, {}
  for _, t in ipairs(trees) do
    if t.valid and not t.to_be_deconstructed() then
      pcall(function() t.order_deconstruction(force) end)
      marked = marked + 1
    end
  end
  local failed = {}
  for _, p in ipairs(placements) do
    if p.status == "free" or p.status == "fell" then
      local g = surface.create_entity({ name = "entity-ghost", inner_name = p.entity, position = { x = p.x, y = p.y },
        direction = p.direction, force = force, raise_built = true })
      if g and g.valid then
        ghosts[#ghosts + 1] = g
      else
        failed[#failed + 1] = string.format("%s at (%g, %g)", p.entity, p.x, p.y)
      end
    end
  end
  local cov = blueprint.ghost_report(c, ghosts)
  for k, v in pairs(cov) do r[k] = v end
  r.placed = #ghosts
  r.failed = failed
  r.trees_marked = marked
  return r
end

return M
