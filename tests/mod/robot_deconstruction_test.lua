-- Offline tests (0.3.3): marking buildings for construction robots
-- (deconstruct mode="robots") and cancel_deconstruction.
--  * targets are marked with order_deconstruction for the own force, any
--    distance from the character, only on explored ground;
--  * the power guard of the hand demolition holds: a pole whose removal
--    would cut something that stays is kept and named. Poles feeding only
--    things marked in the same order are fine (leaf poles peel off);
--  * the report names targets outside every robot construction area and
--    the robots the covering networks have;
--  * trees and rocks only with include_natural;
--  * cancel_deconstruction takes the same targets back.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.defines = { wire_connector_id = { pole_copper = 5 } }
_G.game = { tick = 0 }
_G.storage = {}
_G.prototypes = { entity = {} }

local FORCE = { name = "player", index = 1 }
local world = {}
local SURFACE -- set below; entities reach it through e.surface

local function box(x, y, h)
  return { left_top = { x = x - h, y = y - h }, right_bottom = { x = x + h, y = y + h } }
end

local function entity(name, etype, x, y, opts)
  opts = opts or {}
  local e = { valid = true, name = name, type = etype, position = { x = x, y = y },
    force = opts.force or FORCE, bounding_box = box(x, y, opts.half or 0.4), marked = opts.marked or false,
    electric_buffer_size = opts.electric and 100 or nil, links = {},
    prototype = { mineable_properties = { minable = opts.minable ~= false, mining_time = 0.5 },
      get_supply_area_distance = function() return opts.supply or 0 end } }
  e.unit_number = #world + 1
  e.surface = SURFACE
  e.to_be_deconstructed = function() return e.marked end
  e.order_deconstruction = function(force)
    if force ~= FORCE then return false end
    e.marked = true
    return true
  end
  e.cancel_deconstruction = function(force)
    if not e.marked then return false end
    e.marked = false
    return true
  end
  e.get_wire_connector = function()
    local conns = {}
    for _, o in ipairs(e.links) do conns[#conns + 1] = { target = { owner = o } } end
    return { connections = conns }
  end
  world[#world + 1] = e
  return e
end
local function link(a, b) a.links[#a.links + 1] = b; b.links[#b.links + 1] = a end

local function matches_type(f, e)
  if f.type == nil then return true end
  if type(f.type) == "string" then return e.type == f.type end
  for _, t in ipairs(f.type) do if t == e.type then return true end end
  return false
end

local surface = {
  index = 1,
  find_entities_filtered = function(f)
    local out = {}
    for _, e in ipairs(world) do
      local ok = e.valid and matches_type(f, e)
      if ok and f.force and e.force ~= f.force then ok = false end
      if ok and f.to_be_deconstructed ~= nil and e.marked ~= f.to_be_deconstructed then ok = false end
      if ok and f.position and f.radius then
        local dx, dy = e.position.x - f.position.x, e.position.y - f.position.y
        if dx * dx + dy * dy > f.radius * f.radius then ok = false end
      end
      if ok and f.area then
        local lt, rb = f.area[1] or f.area.left_top, f.area[2] or f.area.right_bottom
        local ax1, ay1 = lt[1] or lt.x, lt[2] or lt.y
        local ax2, ay2 = rb[1] or rb.x, rb[2] or rb.y
        local bb = e.bounding_box -- the engine matches footprints that overlap the area
        if bb.right_bottom.x < ax1 or bb.left_top.x > ax2 or bb.right_bottom.y < ay1 or bb.left_top.y > ay2 then ok = false end
      end
      if ok then out[#out + 1] = e end
    end
    return out
  end,
  -- one roboport network whose construction area covers x < 5
  find_logistic_networks_by_construction_area = function(pos, force)
    if pos.x < 5 then
      return { { network_id = 1, all_construction_robots = 10, available_construction_robots = 7 } }
    end
    return {}
  end,
}

SURFACE = surface
local c = { valid = true, name = "character", type = "character", surface = surface, force = FORCE, position = { x = 500, y = 500 } }
package.loaded["scripts.companion"] = { require_companion = function() return c end }
package.loaded["scripts.actions.walk"] = {}
package.loaded["scripts.vision"] = {
  is_known = function(_, _, pos) return pos.x < 100 end,
  require_known = function(_, _, pos, what)
    if pos.x >= 100 then error(string.format("(%.0f, %.0f) is unexplored — walk closer to see %s", pos.x, pos.y, what)) end
  end,
}
local orders = require("scripts.robot_orders")

local function reset() for k in pairs(world) do world[k] = nil end end

local function contains(list, needle)
  for _, s in ipairs(list or {}) do if s:find(needle, 1, true) then return true end end
  return false
end

-- --------------------------------------------------------------- the block
-- P1 (0,0) - P2 (7,0) - P3 (14,0) - P4 (30,0), P4 is the far side.
-- M1 (7,2) hangs on P2 only, M3 (16,3) on P3 only (outside the area),
-- M2 (30,2) on P4. Area: centre (7,0), radius 8 -> P1, P2, P3, M1.
local P1, P2, P3, P4, M1, M2, M3, TREE
local function block()
  reset()
  P1 = entity("small-electric-pole", "electric-pole", 0, 0, { supply = 2.5 })
  P2 = entity("small-electric-pole", "electric-pole", 7, 0, { supply = 2.5 })
  P3 = entity("small-electric-pole", "electric-pole", 14, 0, { supply = 2.5 })
  P4 = entity("small-electric-pole", "electric-pole", 30, 0, { supply = 2.5 })
  link(P1, P2); link(P2, P3); link(P3, P4)
  M1 = entity("assembling-machine-1", "assembling-machine", 7, 2, { electric = true, half = 1.4 })
  M2 = entity("assembling-machine-1", "assembling-machine", 30, 2, { electric = true, half = 1.4 })
  M3 = entity("assembling-machine-1", "assembling-machine", 16, 3, { electric = true, half = 1.4 })
  TREE = entity("tree-01", "tree", 3, -3, { force = { name = "neutral" } })
end

block()
local r = orders.order({ area = { center = { x = 7, y = 0 }, radius = 8 } })
check(r.marked == 3 and M1.marked and P1.marked and P2.marked,
  "the area order marks the machine and the poles that only feed it (leaf poles peel off)")
check(not P3.marked and #r.kept == 1 and r.kept[1]:find("would lose power", 1, true) and r.kept[1]:find("(14.0, 0.0)", 1, true),
  "a pole still powering a building that stays is kept, with the reason")
check(not P4.marked and not M2.marked and not M3.marked, "nothing outside the area is touched")
check(not TREE.marked, "trees are left alone without include_natural")
check(r.outside_count == 2 and contains(r.outside, "small-electric-pole at (7.0, 0.0)")
  and contains(r.outside, "assembling-machine-1 at (7.0, 2.0)"),
  "targets outside every construction area are named")
check(r.construction_robots == 10 and r.available_robots == 7, "the covering network's robots are counted")
check(r.by_name["small-electric-pole"] == 2 and r.by_name["assembling-machine-1"] == 1, "marked targets are counted by name")

-- the same order again: everything is already marked
local again = orders.order({ area = { center = { x = 7, y = 0 }, radius = 8 } })
check(again.marked == 0 and again.already == 3 and #again.kept == 1, "a repeated order counts the already marked ones")

-- allow_power_cut marks the guarded pole too
block()
r = orders.order({ area = { center = { x = 7, y = 0 }, radius = 8 }, allow_power_cut = true })
check(r.marked == 4 and P3.marked and #r.kept == 0, "allow_power_cut marks the guarded pole as well")

-- include_natural marks the tree; it is never ours
block()
r = orders.order({ area = { center = { x = 7, y = 0 }, radius = 8 }, include_natural = true })
check(TREE.marked and r.by_name["tree-01"] == 1, "include_natural marks trees and rocks in the area")

-- single points: a pole in the middle of a live line is refused outright
block()
local ok, err = pcall(orders.order, { targets = { { x = 14, y = 0 } } })
check(not ok and tostring(err):find("allow_power_cut", 1, true) and not P3.marked,
  "a single guarded pole is refused, pointing at allow_power_cut")
r = orders.order({ targets = { { x = 30, y = 2 }, { x = 16, y = 3 } } })
check(r.marked == 2 and M2.marked and M3.marked, "several single points mark one building each")
ok, err = pcall(orders.order, { targets = { { x = 22, y = 9 } } })
check(not ok and tostring(err):find("nothing", 1, true), "a point with no building there fails")

-- several points: one marked, one empty -> the empty one is reported, not fatal
block()
r = orders.order({ targets = { { x = 30, y = 2 }, { x = 22, y = 9 } } })
check(r.marked == 1 and #r.missed == 1 and r.missed[1]:find("(22.0, 9.0)", 1, true),
  "an empty point among several is reported as missed")

-- fog of war: an unexplored centre fails, unexplored targets in an area are skipped
block()
ok, err = pcall(orders.order, { targets = { { x = 120, y = 0 } } })
check(not ok and tostring(err):find("unexplored", 1, true), "an unexplored point fails")
local FAR = entity("wooden-chest", "container", 101, 0)
local NEAR = entity("wooden-chest", "container", 97, 0)
r = orders.order({ area = { center = { x = 98, y = 0 }, radius = 5 } })
check(NEAR.marked and not FAR.marked and r.unexplored == 1, "targets on unexplored ground are skipped and counted")

-- foreign forces are never marked
block()
local ENEMY = entity("gun-turret", "ammo-turret", 2, 5, { force = { name = "enemy" } })
ok, err = pcall(orders.order, { area = { center = { x = 2, y = 5 }, radius = 3 }, include_natural = true })
check(not ok and not ENEMY.marked, "another force's building is never marked")

-- ---------------------------------------------------------------- cancel
block()
orders.order({ area = { center = { x = 7, y = 0 }, radius = 8 }, include_natural = true })
local cr = orders.cancel({ targets = { { x = 7, y = 2 } } })
check(cr.cancelled == 1 and not M1.marked and P1.marked, "cancel at a point unmarks that building only")
cr = orders.cancel({ area = { center = { x = 7, y = 0 }, radius = 8 } })
check(cr.cancelled == 2 and not P1.marked and not P2.marked and TREE.marked,
  "cancel in an area unmarks our buildings, trees stay marked without include_natural")
cr = orders.cancel({ area = { center = { x = 7, y = 0 }, radius = 8 }, include_natural = true })
check(cr.cancelled == 1 and not TREE.marked and cr.by_name["tree-01"] == 1, "include_natural cancels trees too")
ok, err = pcall(orders.cancel, { area = { center = { x = 7, y = 0 }, radius = 8 } })
check(not ok and tostring(err):find("nothing", 1, true), "cancel with nothing marked fails")

if failures > 0 then print(failures .. " FAILURES") os.exit(1) end
print("all ok")
os.exit(0)
