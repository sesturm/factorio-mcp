-- Offline tests (0.3.2):
--  * placement.clear_natural fells a tree in the footprint with vanilla
--    hand-mining time before building (trees in the way are felled, not
--    routed around).
--  * deconstruct.power_cut_reason refuses a pole that is the only wire link
--    of its network or the only pole powering a building (a science block
--    once blacked out when bridge poles were taken down).
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.defines = { wire_connector_id = { pole_copper = 5 } }
_G.game = { tick = 0 }
_G.prototypes = { entity = { ["transport-belt"] = { collision_box = { left_top = { x = -0.4, y = -0.4 }, right_bottom = { x = 0.4, y = 0.4 } } } } }

-- ------------------------------------------------------------ clear_natural
local placement = require("scripts.placement")
local tree = { valid = true, name = "tree-01", type = "tree", minable = true, position = { x = 0.5, y = 0.5 },
  prototype = { mineable_properties = { minable = true, mining_time = 0.5 } } }
tree.mine = function() tree.valid = false; return true end
local surface = {
  find_entities_filtered = function(f)
    if tree.valid then return { tree } end
    return {}
  end,
}
local c = { surface = surface, prototype = { mining_speed = 0.5 }, force = { manual_mining_speed_modifier = 0 },
  get_main_inventory = function() return {} end }
local task = {}
local pos = { x = 0.5, y = 0.5 }
local r = placement.clear_natural(task, c, "transport-belt", pos, 0)
check(r == nil and task._clear.target == tree, "a tree in the footprint starts a felling timer")
-- 0.5 s mining time at speed 0.5 = 1 s = 60 ticks
game.tick = 59
check(placement.clear_natural(task, c, "transport-belt", pos, 0) == nil and tree.valid, "the tree stands until its hand-mining time is over")
game.tick = 60
placement.clear_natural(task, c, "transport-belt", pos, 0)
check(not tree.valid and task._cleared == 1, "after the mining time the tree is felled into the inventory")
check(placement.clear_natural(task, c, "transport-belt", pos, 0) == "ok", "then the spot is clear")

local full_tree = { valid = true, name = "rock-big", type = "simple-entity", minable = true, position = { x = 0.5, y = 0.5 },
  prototype = { mineable_properties = { minable = true, mining_time = 1 } }, mine = function() return false end }
local s2 = { find_entities_filtered = function() return { full_tree } end }
local c2 = { surface = s2, prototype = { mining_speed = 0.5 }, force = {}, get_main_inventory = function() return {} end }
local t2 = {}
game.tick = 100
placement.clear_natural(t2, c2, "transport-belt", pos, 0)
game.tick = 1000
local fail = placement.clear_natural(t2, c2, "transport-belt", pos, 0)
check(type(fail) == "table" and fail.status == "failed" and fail.detail:find("inventory", 1, true), "a full inventory fails with a reason")

-- ------------------------------------------------------------ power guard
package.loaded["scripts.companion"] = {}
package.loaded["scripts.actions.approach"] = {}
package.loaded["scripts.vision"] = {}
local decon = require("scripts.actions.deconstruct")

local function pole(id, x, y)
  local p = { valid = true, unit_number = id, name = "medium-electric-pole", type = "electric-pole", position = { x = x, y = y },
    prototype = { get_supply_area_distance = function() return 3.5 end }, force = "player", links = {} }
  p.get_wire_connector = function()
    local conns = {}
    for _, o in ipairs(p.links) do conns[#conns + 1] = { target = { owner = o } } end
    return { connections = conns }
  end
  return p
end
local function link(a, b) a.links[#a.links + 1] = b; b.links[#b.links + 1] = a end

-- a chain A - B - C: B is a bridge
local A, B, C = pole(1, 0, 0), pole(2, 7, 0), pole(3, 14, 0)
link(A, B); link(B, C)
local world = { poles = { A, B, C }, machines = {} }
local surf = {
  find_entities_filtered = function(f)
    local out = {}
    if f.type == "electric-pole" then
      for _, p in ipairs(world.poles) do if p.valid then out[#out + 1] = p end end
      return out
    end
    for _, m in ipairs(world.machines) do out[#out + 1] = m end
    return out
  end,
}
for _, p in ipairs(world.poles) do p.surface = surf end
local why = decon.power_cut_reason(B)
check(why and why:find("only wire link", 1, true), "a bridge pole is refused: the network would split")

-- add a ring A - C: B is no longer a bridge
link(A, C)
check(decon.power_cut_reason(B) == nil, "a pole with another path around it is safe")

-- a machine only B covers
local m = { valid = true, name = "assembling-machine-2", type = "assembling-machine", position = { x = 7, y = 2 },
  electric_buffer_size = 100, force = "player",
  bounding_box = { left_top = { x = 5.6, y = 0.6 }, right_bottom = { x = 8.4, y = 3.4 } } }
m.surface = surf
world.machines = { m }
why = decon.power_cut_reason(B)
check(why and why:find("would lose power", 1, true) and why:find("assembling-machine-2", 1, true),
  "a pole that is the only one powering a building is refused, naming it")

if failures > 0 then print(failures .. " FAILURES") os.exit(1) end
print("all ok")
os.exit(0)
