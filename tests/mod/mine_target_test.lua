-- Offline tests for mine {target} (actions/mine.lua, #27): a point inside one
-- of our buildings means that building, the way deconstruct picks it. mine
-- used to look only for ore, trees and rocks within 2 tiles, so a point on an
-- assembler took the rock next to it, or failed naming the neighbouring belt.
-- Now the building covering the point is taken down (deconstruct's pick,
-- hand-mining time and power guard) and the result names it; ore, trees and
-- rocks are still mined where no building covers the point.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.defines = { wire_connector_id = { pole_copper = 5 } }
_G.game = { tick = 0 }
_G.prototypes = { entity = {} }

-- ---------------------------------------------------------------- world
local world = {}
local c

local function inside(e, p)
  local bb = e.bounding_box
  return p.x >= bb.left_top.x and p.x <= bb.right_bottom.x and p.y >= bb.left_top.y and p.y <= bb.right_bottom.y
end

local function overlaps(e, area)
  local bb = e.bounding_box
  local lt, rb = area[1], area[2]
  local lx, ly = lt.x or lt[1], lt.y or lt[2]
  local rx, ry = rb.x or rb[1], rb.y or rb[2]
  return bb.left_top.x < rx and bb.right_bottom.x > lx and bb.left_top.y < ry and bb.right_bottom.y > ly
end

local function type_ok(e, t)
  if t == nil then return true end
  if type(t) == "string" then return e.type == t end
  for _, x in ipairs(t) do if e.type == x then return true end end
  return false
end

local surface = {
  find_entities_filtered = function(f)
    local out = {}
    for _, e in ipairs(world) do
      if e.valid and type_ok(e, f.type) and (f.force == nil or e.force == f.force) and (f.name == nil or e.name == f.name) then
        local hit = true
        if f.area then
          hit = overlaps(e, f.area)
        elseif f.position and f.radius then
          -- the engine: the collision box within radius of the point
          local bb = e.bounding_box
          local nx = math.max(bb.left_top.x, math.min(f.position.x, bb.right_bottom.x))
          local ny = math.max(bb.left_top.y, math.min(f.position.y, bb.right_bottom.y))
          local dx, dy = nx - f.position.x, ny - f.position.y
          hit = dx * dx + dy * dy <= f.radius * f.radius
        elseif f.position then
          hit = inside(e, f.position)
        end
        if hit then out[#out + 1] = e end
      end
    end
    return out
  end,
}

local function ent(name, etype, x, y, half, opts)
  opts = opts or {}
  local e = {
    valid = true, name = name, type = etype, position = { x = x, y = y },
    force = opts.force, unit_number = #world + 1, surface = surface,
    bounding_box = { left_top = { x = x - half, y = y - half }, right_bottom = { x = x + half, y = y + half } },
    prototype = { mineable_properties = { minable = true, mining_time = opts.mining_time or 0.5,
      products = { { type = "item", name = opts.product or name } } },
      get_supply_area_distance = function() return opts.supply or 0 end },
    electric_buffer_size = opts.buffer,
  }
  e.mine = function(spec)
    spec.inventory.insert({ name = opts.product or name, count = opts.yield or 1 })
    e.valid = false
    return true
  end
  world[#world + 1] = e
  return e
end

local function fresh_character()
  local items = {}
  c = {
    valid = true, type = "character", position = { x = 0, y = 0 }, force = "player",
    reach_distance = 10, resource_reach_distance = 2.7,
    surface = surface, prototype = { mining_speed = 0.5 },
    update_selected_entity = function() c.selected = nil end, -- engine can't point: script op
    get_main_inventory = function()
      return {
        get_item_count = function(name)
          if name then return items[name] or 0 end
          local n = 0
          for _, v in pairs(items) do n = n + v end
          return n
        end,
        insert = function(spec) items[spec.name] = (items[spec.name] or 0) + spec.count; return spec.count end,
        can_insert = function() return true end,
      }
    end,
  }
  c.items = items
  return c
end

package.loaded["scripts.companion"] = {
  require_companion = function() return c end,
  get = function() return c end,
}
package.loaded["scripts.vision"] = {
  require_known = function() end,
  is_known = function() return true end,
  filter_known = function(list) return list end,
}
package.loaded["scripts.stats"] = { record_produced = function() end }
package.loaded["scripts.actions.walk"] = {}
package.loaded["scripts.placement"] = { RAIL_TYPES = {} }
local approach = require("scripts.actions.approach")
approach.ensure = function() return "ok" end -- arrive instantly
local mine = require("scripts.actions.mine")

local function run(task)
  local ok, err = pcall(mine.start, task)
  if not ok then return { status = "error", detail = tostring(err) } end
  for _ = 1, 2000 do
    game.tick = game.tick + 1
    local r = mine.tick(task)
    if r then return r end
  end
  return { status = "timeout", detail = "" }
end

-- ------------------------------------------- a building next to a belt
world = {}
fresh_character()
local asm = ent("assembling-machine-1", "assembling-machine", 10.5, 10.5, 1.4, { force = "player" })
local belt = ent("transport-belt", "transport-belt", 12.5, 11.5, 0.4, { force = "player" })
local pole = ent("small-electric-pole", "electric-pole", 8.5, 10.5, 0.15, { force = "player" })
-- a rock within 2 tiles of the point: the old pick took it
local rock = ent("big-rock", "simple-entity", 11.5, 13.2, 0.6, { product = "stone", yield = 20 })

-- (11.8, 11.5): inside the assembler, nearer the belt's centre than its own
local r = run({ type = "mine", target = { x = 11.8, y = 11.5 } })
check(r.status == "done", "mine on an assembler next to a belt succeeds: " .. r.status .. " " .. r.detail)
check(not asm.valid, "the assembler covering the point is taken down")
check(belt.valid and pole.valid and rock.valid, "the belt, pole and rock next to it stay")
check(c.items["assembling-machine-1"] == 1, "the assembler is in the inventory")
check(r.detail:find("assembling-machine-1", 1, true) and r.detail:find("10.5, 10.5", 1, true),
  "the result names the building and where it stood: " .. r.detail)

-- ------------------------------------------------ a pole next to a belt
world = {}
fresh_character()
local p2 = ent("small-electric-pole", "electric-pole", 5.5, 5.5, 0.15, { force = "player" })
local b2 = ent("transport-belt", "transport-belt", 6.5, 5.5, 0.4, { force = "player" })
r = run({ type = "mine", target = { x = 5.5, y = 5.5 } })
check(r.status == "done" and not p2.valid and b2.valid, "mine at a pole next to a belt takes the pole: " .. r.detail)
check(r.detail:find("small-electric-pole", 1, true), "and says so")

-- two belts side by side: the one the point is in, not the other
world = {}
fresh_character()
local b3 = ent("transport-belt", "transport-belt", 6.5, 5.5, 0.5, { force = "player" })
local b4 = ent("transport-belt", "transport-belt", 5.5, 5.5, 0.5, { force = "player" })
r = run({ type = "mine", target = { x = 6.2, y = 5.5 } })
check(r.status == "done" and not b3.valid and b4.valid, "a point inside one belt takes that belt, not its neighbour")

-- -------------------------------------- the power guard still holds
world = {}
fresh_character()
local p5 = ent("small-electric-pole", "electric-pole", 20.5, 20.5, 0.15, { force = "player", supply = 2.5 })
local m5 = ent("assembling-machine-1", "assembling-machine", 22.5, 20.5, 1.4, { force = "player", buffer = 100 })
r = run({ type = "mine", target = { x = 20.5, y = 20.5 } })
check(r.status == "error" and p5.valid and m5.valid, "a pole that powers a building alone is kept: " .. r.detail)
check(r.detail:find("deconstruct", 1, true) and r.detail:find("allow_power_cut", 1, true),
  "the refusal points to deconstruct's allow_power_cut (mine has none)")

-- ------------------------------------- rocks, trees and ore as before
world = {}
fresh_character()
local rock2 = ent("big-rock", "simple-entity", 30.5, 30.5, 0.6, { product = "stone", yield = 20, mining_time = 1 })
ent("transport-belt", "transport-belt", 32.5, 30.5, 0.4, { force = "player" })
r = run({ type = "mine", target = { x = 30.5, y = 30.5 } })
check(r.status == "done" and not rock2.valid and c.items.stone == 20, "a rock with no building on the point is mined: " .. r.detail)
check(r.detail:find("big-rock", 1, true), "and named")

world = {}
fresh_character()
local tree = ent("tree-01", "tree", 40.5, 40.5, 0.4, { product = "wood", yield = 4 })
ent("assembling-machine-1", "assembling-machine", 42.9, 40.5, 1.4, { force = "player" })
-- a point beside the tree, outside the assembler next to it
r = run({ type = "mine", target = { x = 40.9, y = 40.6 } })
check(r.status == "done" and not tree.valid and c.items.wood == 4, "a tree next to a building is felled: " .. r.detail)

world = {}
fresh_character()
local ore = ent("iron-ore", "resource", 50.5, 50.5, 0.5, { product = "iron-ore", mining_time = 1 })
ore.mine = function(spec) spec.inventory.insert({ name = "iron-ore", count = 1 }); return false end
r = run({ type = "mine", target = { x = 50.5, y = 50.5 }, count = 3 })
check(r.status == "done" and c.items["iron-ore"] == 3 and ore.valid, "count=3 on an ore tile mines it three times: " .. r.detail)

-- --------------------- empty ground beside a building: name it, don't take it
world = {}
fresh_character()
local m6 = ent("assembling-machine-1", "assembling-machine", 60.5, 60.5, 1.4, { force = "player" })
r = run({ type = "mine", target = { x = 62.5, y = 60.5 } })
check(r.status == "error" and m6.valid, "a point next to a building takes nothing")
check(r.detail:find("assembling-machine-1", 1, true) and r.detail:find("60.5, 60.5", 1, true),
  "and names the nearest building to aim at: " .. r.detail)

-- ------------- the power guard is checked again right before the removal
-- (the network can change while the character walks and mines)
world = {}
fresh_character()
local p7 = ent("small-electric-pole", "electric-pole", 70.5, 70.5, 0.15, { force = "player", supply = 2.5 })
local t7 = { type = "mine", target = { x = 70.5, y = 70.5 } }
local ok7, err7 = pcall(mine.start, t7)
check(ok7, "a pole that feeds nothing passes the start check: " .. tostring(err7))
-- meanwhile a machine is built that only this pole powers
local m7 = ent("assembling-machine-1", "assembling-machine", 72.5, 70.5, 1.4, { force = "player", buffer = 100 })
local r7
for _ = 1, 2000 do
  game.tick = game.tick + 1
  r7 = mine.tick(t7)
  if r7 then break end
end
check(r7 and r7.status == "failed" and p7.valid and m7.valid,
  "a pole that became essential meanwhile is kept: " .. tostring(r7 and r7.detail))
check(r7 and r7.detail:find("deconstruct", 1, true) and r7.detail:find("allow_power_cut", 1, true),
  "and the refusal points to deconstruct's allow_power_cut")

-- --------- the removal and the done result come in the same tick (a cancel
-- in between would record a removed building as cancelled)
world = {}
fresh_character()
local b8 = ent("transport-belt", "transport-belt", 80.5, 80.5, 0.5, { force = "player" })
local removed_at
local orig_mine = b8.mine
b8.mine = function(spec) removed_at = game.tick; return orig_mine(spec) end
local t8 = { type = "mine", target = { x = 80.5, y = 80.5 } }
mine.start(t8)
local r8, done_at
for _ = 1, 2000 do
  game.tick = game.tick + 1
  r8 = mine.tick(t8)
  if r8 then done_at = game.tick break end
end
check(r8 and r8.status == "done" and removed_at ~= nil and done_at == removed_at,
  "the job is done in the tick the building is removed (" .. tostring(removed_at) .. " vs " .. tostring(done_at) .. ")")

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
end
print("all ok")
os.exit(0)
