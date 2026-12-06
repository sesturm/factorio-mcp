-- Offline tests for route_rail (mod 0.3.4): rail geometry (scripts/rail_geometry.lua),
-- the route_rail RPC (scripts/rail_route.lua) on a stub surface, and the
-- item cost of entity steps in build_plan (a curve costs 3 rails).
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

local G = require("scripts.rail_geometry")

local function find(pieces, name, x, y, dir)
  for _, p in ipairs(pieces) do
    if p.name == name and p.x == x and p.y == y and p.direction == dir then return p end
  end
  return nil
end

local function count(pieces, name)
  local n = 0
  for _, p in ipairs(pieces) do if p.name == name then n = n + 1 end end
  return n
end

-- consecutive pieces must share a rail end (the joint)
local function joined(pieces)
  for i = 1, #pieces - 1 do
    local a = G.ends(pieces[i].name, pieces[i], pieces[i].direction)
    local b = G.ends(pieces[i + 1].name, pieces[i + 1], pieces[i + 1].direction)
    local ok = false
    for _, ea in ipairs(a) do
      for _, eb in ipairs(b) do
        if ea.x == eb.x and ea.y == eb.y then ok = true end
      end
    end
    if not ok then return false, i end
  end
  return true
end

-- 1. the Kohlebahn curve (corner (-121,-123), arms east and north) as measured in game
do
  local plan = assert(G.plan({ { x = -101, y = -123 }, { x = -121, y = -123 }, { x = -121, y = -141 } }))
  local p = plan.pieces
  check(find(p, "curved-rail-a", -110, -123, 14) and find(p, "curved-rail-b", -115, -125, 14)
    and find(p, "curved-rail-b", -119, -129, 8) and find(p, "curved-rail-a", -121, -134, 8),
    "reference corner: the 4 curve pieces of the existing Kohlebahn curve")
  check(find(p, "straight-rail", -107, -123, 4) and not find(p, "straight-rail", -109, -123, 4),
    "reference corner: last straight of the east arm at x=-107 (14 from the corner)")
  check(find(p, "straight-rail", -121, -137, 0) and find(p, "straight-rail", -121, -141, 0),
    "reference corner: north arm starts at y=-137")
  check(count(p, "straight-rail") == 4 + 3 and #p == 11, "reference corner: 7 straights + 4 curves")
  check(p[1].x == -101 and p[#p].y == -141, "pieces run from the first waypoint to the last")
  check(joined(p), "reference corner: every piece joins the next")
  check(plan.corners[1].turn == "right" and plan.start_heading == 12 and plan.end_heading == 0,
    "reference corner: west then north is a right turn")
end

-- 2. every corner type joins (4 rotations x 2 travel directions)
do
  local cases = {
    { { 41, 1 }, { 1, 1 }, { 1, 41 } }, { { 41, 1 }, { 1, 1 }, { 1, -41 } },
    { { -41, 1 }, { 1, 1 }, { 1, 41 } }, { { -41, 1 }, { 1, 1 }, { 1, -41 } },
    { { 1, 41 }, { 1, 1 }, { 41, 1 } }, { { 1, 41 }, { 1, 1 }, { -41, 1 } },
    { { 1, -41 }, { 1, 1 }, { 41, 1 } }, { { 1, -41 }, { 1, 1 }, { -41, 1 } },
  }
  local all = true
  for i, c in ipairs(cases) do
    local wp = {}
    for j, q in ipairs(c) do wp[j] = { x = q[1], y = q[2] } end
    local plan, why = G.plan(wp)
    local ok, at = plan and joined(plan.pieces)
    if not ok then all = false print("  case " .. i .. ": " .. tostring(why or at)) end
  end
  check(all, "all 8 corner variants: consecutive pieces share their joints")
end

-- 3. the 1s line (Plan 1s-stein-nordost: G4/G3 y=-291, K1, x=369, K2, y=-157 to x=-41)
do
  local plan = assert(G.plan({ { x = 609, y = -291 }, { x = 369, y = -291 }, { x = 369, y = -157 }, { x = -41, y = -157 } }))
  local p = plan.pieces
  check(count(p, "straight-rail") == 114 + 54 + 199, "1s: 114 + 54 + 199 straight rails as planned")
  check(count(p, "curved-rail-a") == 4 and count(p, "curved-rail-b") == 4, "1s: 2 corners = 4 curved-rail-a + 4 curved-rail-b")
  check(find(p, "curved-rail-a", 369, -280, 2) and find(p, "curved-rail-b", 371, -285, 2)
    and find(p, "curved-rail-b", 375, -289, 12) and find(p, "curved-rail-a", 380, -291, 12), "1s: K1 pieces at (369,-291)")
  -- (the plan's hand-rotated K2 had the directions of its two halves swapped)
  check(find(p, "curved-rail-a", 369, -168, 10) and find(p, "curved-rail-b", 367, -163, 10)
    and find(p, "curved-rail-b", 363, -159, 4) and find(p, "curved-rail-a", 358, -157, 4), "1s: K2 pieces at (369,-157)")
  check(find(p, "straight-rail", 383, -291, 4) and find(p, "straight-rail", 369, -277, 0)
    and find(p, "straight-rail", 369, -171, 0) and find(p, "straight-rail", 355, -157, 4), "1s: arms end where the plan says")
  check(joined(p), "1s: the whole line joins up")
  check(plan.corners[1].turn == "left" and plan.corners[2].turn == "right", "1s: K1 turns left (west->south), K2 right")
end

-- 4. collinear waypoints are merged; refusals
do
  local plan = assert(G.plan({ { x = 1, y = 1 }, { x = 11, y = 1 }, { x = 21, y = 1 } }))
  check(#plan.corners == 0 and #plan.pieces == 11, "a straight-through waypoint is not a corner")
  local _, why = G.plan({ { x = 0, y = 1 }, { x = 20, y = 1 } })
  check(why and why:find("ODD") and why:find("%(1, 1%)"), "even coordinates are refused with the nearest grid point")
  _, why = G.plan({ { x = 1, y = 1 }, { x = 21, y = 21 } })
  check(why and why:find("straight line") and why:find("%(21, 1%)"), "diagonal legs are refused with a corner hint")
  _, why = G.plan({ { x = 1, y = 1 }, { x = 21, y = 1 }, { x = 11, y = 1 } })
  check(why and why:find("reverses"), "reversing is refused")
  _, why = G.plan({ { x = 1, y = 1 }, { x = 13, y = 1 }, { x = 13, y = 41 } })
  check(why and why:find("at least 14"), "an end leg shorter than 14 is refused")
  _, why = G.plan({ { x = 1, y = 1 }, { x = 41, y = 1 }, { x = 41, y = 21 }, { x = 81, y = 21 } })
  check(why and why:find("at least 26"), "a leg between corners shorter than 26 is refused")
  plan = assert(G.plan({ { x = 1, y = 1 }, { x = 41, y = 1 }, { x = 41, y = 27 }, { x = 81, y = 27 } }))
  check(joined(plan.pieces) and count(plan.pieces, "straight-rail") == 14 + 14, "26 between corners: the curves meet directly")
  _, why = G.plan({ { x = 1, y = 1 } })
  check(why and why:find("at least 2"), "one waypoint is refused")
end

-- 5. train stops: right-hand side of the travel direction, 2 tiles out
do
  local s = G.stop_for({ x = 609, y = -291 }, 4)
  check(s.x == 609 and s.y == -289 and s.direction == 4, "stop for eastbound trains sits south of the track")
  s = G.stop_for({ x = -41, y = -157 }, 12)
  check(s.x == -41 and s.y == -159 and s.direction == 12, "stop for westbound trains sits north (like Stein West)")
  s = G.stop_for({ x = 1, y = 1 }, 0)
  check(s.x == 3 and s.y == 1, "stop for northbound trains sits east")
end

-- 6. footprints of curve pieces cover the piece (trees to fell, blockers)
do
  local fp = G.footprint("curved-rail-a", { x = -110, y = -123 }, 14, 0.8)
  check(fp[1][1] <= -113.8 and fp[2][1] >= -107.2 and fp[1][2] <= -124.8 and fp[2][2] >= -122.2,
    "curved-rail-a footprint spans both its ends")
  check(G.footprint("stone-furnace", { x = 0, y = 0 }, 0) == nil, "no rail footprint for non-rails")
end

-- ---------------------------------------------------------------- stubs
_G.defines = { build_check_type = { manual = 0, manual_ghost = 1 } }
local function item_list(n) return { { name = "rail", count = n } } end
_G.prototypes = {
  entity = {
    ["straight-rail"] = { name = "straight-rail", type = "straight-rail", items_to_place_this = item_list(1), flags = { ["building-direction-8-way"] = true },
      collision_box = { left_top = { x = -0.7, y = -1 }, right_bottom = { x = 0.7, y = 1 } } },
    ["curved-rail-a"] = { name = "curved-rail-a", type = "curved-rail-a", items_to_place_this = item_list(3), flags = { ["building-direction-8-way"] = true },
      collision_box = { left_top = { x = -0.7, y = -2.5 }, right_bottom = { x = 0.7, y = 2.5 } } },
    ["curved-rail-b"] = { name = "curved-rail-b", type = "curved-rail-b", items_to_place_this = item_list(3), flags = { ["building-direction-8-way"] = true },
      collision_box = { left_top = { x = -0.7, y = -2.4 }, right_bottom = { x = 0.7, y = 2.4 } } },
    ["train-stop"] = { name = "train-stop", type = "train-stop", items_to_place_this = { { name = "train-stop", count = 1 } },
      collision_box = { left_top = { x = -0.9, y = -0.9 }, right_bottom = { x = 0.9, y = 0.9 } } },
  },
  item = { rail = { name = "rail", place_result = { name = "straight-rail" } } },
}

local inventory = { rail = 10 }
local ghosts, marked = {}, 0
local tree = { name = "tree-01", valid = true, position = { x = 30.3, y = 1.2 }, minable = true,
  prototype = { mineable_properties = { minable = true } }, to_be_deconstructed = function() return false end,
  order_deconstruction = function() marked = marked + 1 end }
local furnace = { name = "stone-furnace", type = "furnace", valid = true, position = { x = 50, y = 1 } }
local blocked_at = {}
local surface
surface = {
  find_entities_filtered = function(f)
    local out = {}
    if f.area then
      local a = f.area
      local function inside(e) return e.position.x >= a[1][1] and e.position.x <= a[2][1] and e.position.y >= a[1][2] and e.position.y <= a[2][2] end
      if f.type and inside(tree) then
        out[#out + 1] = tree
      elseif not f.type and not f.name and blocked_at.furnace and inside(furnace) then
        out[#out + 1] = furnace
      end
    end
    return out
  end,
  can_place_entity = function(args)
    local p = args.position
    -- like the game: the manual check refuses a train stop while its rail isn't built yet
    if args.name == "train-stop" and args.build_check_type == defines.build_check_type.manual then return false end
    if math.abs(p.x - tree.position.x) < 2 and math.abs(p.y - tree.position.y) < 2 then return false end
    if blocked_at.furnace and math.abs(p.x - furnace.position.x) < 2 and math.abs(p.y - furnace.position.y) < 2 then return false end
    return true
  end,
  create_entity = function(args)
    ghosts[#ghosts + 1] = args
    return { valid = true, position = args.position }
  end,
  get_tile = function() return { collides_with = function() return false end } end,
  find_logistic_network_by_position = function() return nil end,
}
local character = {
  surface = surface, force = { name = "player", recipes = { rail = { name = "rail", enabled = true } } },
  get_item_count = function(name) return inventory[name] or 0 end,
  position = { x = 0, y = 0 },
}
package.loaded["scripts.companion"] = {
  require_companion = function() return character end,
  get = function() return character end,
}
package.loaded["scripts.vision"] = {
  is_known = function() return true end,
  require_known = function() end,
}

local rail_route = require("scripts.rail_route")

-- 7. plan mode: counts by type, rail items, trees to fell, nothing placed
do
  local r = rail_route.route_rail({ waypoints = { { x = 1, y = 1 }, { x = 61, y = 1 }, { x = 61, y = 41 } }, mode = "plan" })
  check(r.counts["straight-rail"] == 24 + 14 and r.counts["curved-rail-a"] == 2 and r.counts["curved-rail-b"] == 2,
    "plan: rail counts by type")
  check(r.bill.rail == 38 + 4 * 3, "plan: the bill counts 3 rails per curve piece")
  check(r.missing.rail == 50 - 10, "plan: missing rails against the inventory")
  check(#r.trees == 1 and r.trees[1].name == "tree-01", "plan: the tree on the line is listed to fell")
  check(#r.blocked == 0 and #ghosts == 0, "plan: nothing blocked, nothing placed")
  check(#r.placements == 42 and r.placements[1].item == "rail" and r.placements[1].entity == "straight-rail",
    "plan: placements carry item and entity")
end

-- 8. a building on the line blocks; ghost mode refuses then
do
  blocked_at.furnace = true
  local r = rail_route.route_rail({ waypoints = { { x = 1, y = 1 }, { x = 61, y = 1 } }, mode = "plan" })
  check(#r.blocked >= 1 and r.blocked[1]:find("stone%-furnace"), "plan: a building on the line is reported as blocking")
  r = rail_route.route_rail({ waypoints = { { x = 1, y = 1 }, { x = 61, y = 1 } }, mode = "ghosts" })
  check(r.refused and #ghosts == 0, "ghosts: refused while a building blocks the line")
  blocked_at.furnace = false
end

-- 9. ghost mode with a train stop at the end
do
  ghosts, marked = {}, 0
  local r = rail_route.route_rail({ waypoints = { { x = 1, y = 1 }, { x = 61, y = 1 } }, mode = "ghosts", train_stop = "end" })
  check(r.placed == 31 + 1 and #ghosts == 32, "ghosts: one ghost per rail piece plus the stop")
  check(ghosts[1].name == "entity-ghost" and ghosts[1].inner_name == "straight-rail", "ghosts: entity-ghosts of the rail entities")
  local last = ghosts[#ghosts]
  check(last.inner_name == "train-stop" and last.position.x == 61 and last.position.y == 3 and last.direction == 4,
    "ghosts: the stop sits right of the eastbound track at its end")
  check(marked == 1, "ghosts: the tree on the line is marked for the robots")
end

-- 10. build_plan: an entity step costs what the entity takes to place
do
  local crafted = {}
  character.crafting_queue_size = 0
  character.begin_crafting = function(args) crafted[args.recipe] = args.count return args.count end
  character.force.recipes.rail.products = { { type = "item", name = "rail", amount = 2 } }
  inventory.rail = 0
  package.loaded["scripts.actions.approach"] = { ensure = function() return nil end }
  local build_plan = require("scripts.actions.build_plan")
  local task = { steps = {
    { item = "rail", entity = "curved-rail-a", position = { x = 2, y = 1 }, direction = 14 },
    { item = "rail", entity = "straight-rail", position = { x = 1, y = 1 }, direction = 4 },
  } }
  build_plan.start(task)
  check(task.steps[1]._cost == 3 and task.steps[2]._cost == 1, "build_plan: a curve step costs 3 rails, a straight 1")
  check(crafted.rail == 2, "build_plan: auto-craft makes the 4 rails needed (2 crafts of 2)")
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
