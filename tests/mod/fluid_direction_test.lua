-- Offline tests for the direction of assembling machines with fluid recipes
-- (issue #24). The engine ignores the direction of an assembling machine that
-- has no fluid recipe: create_entity without one leaves it facing north, and
-- set_recipe afterwards does not turn it. build_plan, place and set_recipe
-- apply the wanted direction once the recipe is set and report a deviation.
-- The stub machine below mimics that engine behaviour (checked in a live game).
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.defines = {
  direction = { north = 0, east = 4, south = 8, west = 12 },
  build_check_type = { manual = "manual" },
}

local RECIPES = {
  ["rocket-fuel"] = { name = "rocket-fuel", enabled = true,
    ingredients = { { type = "item", name = "solid-fuel", amount = 10 }, { type = "fluid", name = "light-oil", amount = 10 } },
    products = { { type = "item", name = "rocket-fuel", amount = 1 } } },
  ["processing-unit"] = { name = "processing-unit", enabled = true,
    ingredients = { { type = "item", name = "electronic-circuit", amount = 20 }, { type = "fluid", name = "sulfuric-acid", amount = 5 } },
    products = { { type = "item", name = "processing-unit", amount = 1 } } },
  ["iron-gear-wheel"] = { name = "iron-gear-wheel", enabled = true,
    ingredients = { { type = "item", name = "iron-plate", amount = 2 } },
    products = { { type = "item", name = "iron-gear-wheel", amount = 1 } } },
}

local function has_fluid(r)
  for _, list in ipairs({ r and r.ingredients or {}, r and r.products or {} }) do
    for _, x in ipairs(list) do if x.type == "fluid" then return true end end
  end
  return false
end

-- fluid input of an assembling machine 2 sits on the side it faces
local INPUT_SIDE = { [0] = { 0, -2 }, [4] = { 2, 0 }, [8] = { 0, 2 }, [12] = { -2, 0 } }

-- An assembling machine as the engine treats it: its direction only sticks
-- while it has a fluid recipe.
local function machine(spec)
  local raw = { name = spec.name, type = "assembling-machine", valid = true,
    position = { x = spec.position.x, y = spec.position.y }, recipe = nil, dir = 0 }
  if spec.recipe and has_fluid(RECIPES[spec.recipe]) then raw.recipe = spec.recipe; raw.dir = spec.direction or 0 end
  if spec.recipe and not raw.recipe then raw.recipe = spec.recipe end
  local e = {}
  function raw.set_recipe(name)
    raw.recipe = name
    return {}
  end
  function raw.get_recipe() return raw.recipe and RECIPES[raw.recipe] or nil end
  function raw.fluid_input()
    local off = INPUT_SIDE[raw.dir]
    return { x = raw.position.x + off[1], y = raw.position.y + off[2] }
  end
  return setmetatable(e, {
    __index = function(_, k) if k == "direction" then return raw.dir end return raw[k] end,
    __newindex = function(_, k, v)
      if k == "direction" then
        if has_fluid(RECIPES[raw.recipe]) then raw.dir = v end -- silently ignored otherwise, like the engine
      else raw[k] = v end
    end,
  })
end

-- ---------------------------------------------------------------- stubs
local c
local found -- entity set_recipe finds
local function fresh_character()
  return {
    force = { recipes = RECIPES },
    build_distance = 10, reach_distance = 10,
    crafting_queue_size = 0,
    surface = {
      can_place_entity = function() return true end,
      create_entity = function(spec) local e = machine(spec); found = e; return e end,
    },
    get_item_count = function() return 10 end,
    remove_item = function() end,
    begin_crafting = function() return 0 end,
  }
end

package.loaded["scripts.companion"] = {
  require_companion = function() return c end,
  get = function() return c end,
}
package.loaded["scripts.placement"] = {
  occupant = function() return nil, 0 end,
  check_direction = function() return nil end,
  snap = function(_, pos) return pos end,
  footprint = function() return { { 0, 0 }, { 1, 1 } } end,
  explain = function() return "stub explanation" end,
  clear_natural = function() return "ok" end,
  character_in_way = function() return nil end, -- nobody else in the footprint
}
package.loaded["scripts.items"] = {
  parse = function(s) return s:match("^(.-)@") or s, "normal" end,
  count = function() return 10 end,
  spec = function(name, n) return { name = name, count = n } end,
  give = function() return 0 end,
}
package.loaded["scripts.actions.approach"] = {
  ensure = function() return "ok" end,
  step_aside = function() return "ok" end,
  find_entity_near = function() return found end,
}
package.loaded["scripts.belts"] = { underground_note = function() return "stub", true end }
package.loaded["scripts.actions.craft"] = { cancel_queue = function() end }
package.loaded["scripts.provenance"] = { record = function() end }
package.loaded["scripts.compat"] = { ug_partner = function() return nil end }
_G.prototypes = {
  item = { ["assembling-machine-2"] = { place_result = { name = "assembling-machine-2" } } },
  entity = { ["assembling-machine-2"] = {} },
}

local build_plan = require("scripts.actions.build_plan")
local build = require("scripts.actions.build")

local function run_plan(steps)
  c = fresh_character()
  local task = { steps = steps, auto_craft = false }
  build_plan.start(task)
  local res, placed = nil, {}
  local orig = c.surface.create_entity
  c.surface.create_entity = function(spec) local e = orig(spec); placed[#placed + 1] = e; return e end
  for _ = 1, 50 do
    res = build_plan.tick(task)
    if res then break end
  end
  return res, placed
end

-- ------------------------------------------------- build_plan, fluid recipes
local res, placed = run_plan({
  { item = "assembling-machine-2", position = { x = 0.5, y = 0.5 }, direction = 4, recipe = "rocket-fuel" },
  { item = "assembling-machine-2", position = { x = 4.5, y = 0.5 }, direction = 8, recipe = "processing-unit" },
})
check(res and res.status == "done", "build_plan: plan with fluid recipes is done (" .. tostring(res and res.detail) .. ")")
check(placed[1] and placed[1].direction == 4, "build_plan: rocket-fuel machine faces east as planned")
check(placed[2] and placed[2].direction == 8, "build_plan: processing-unit machine faces south as planned")
local p1, p2 = placed[1].fluid_input(), placed[2].fluid_input()
check(p1.x == 2.5 and p1.y == 0.5, "build_plan: east machine has its fluid input on the east side")
check(p2.x == 4.5 and p2.y == 2.5, "build_plan: south machine has its fluid input on the south side")
check(res and not res.detail:find("north"), "build_plan: no deviation reported when the direction holds")

-- ----------------------------------------- build_plan, solid recipe: a note
res, placed = run_plan({
  { item = "assembling-machine-2", position = { x = 0.5, y = 0.5 }, direction = 4, recipe = "iron-gear-wheel" },
})
check(res and res.status == "done", "build_plan: a solid recipe facing east still counts as placed")
check(placed[1].direction == 0, "build_plan: (engine) a machine without a fluid recipe stays north")
check(res and res.detail:find("faces north", 1, true) ~= nil,
  "build_plan: reports that the machine without a fluid recipe faces north (" .. tostring(res and res.detail) .. ")")

-- --------------------------- build_plan: direction that still doesn't hold
local stubborn_res
do
  c = fresh_character()
  local task = { steps = { { item = "assembling-machine-2", position = { x = 0.5, y = 0.5 }, direction = 8,
    recipe = "rocket-fuel" } }, auto_craft = false }
  build_plan.start(task)
  c.surface.create_entity = function(spec)
    -- a machine that refuses any turn, even with a fluid recipe
    local e = machine({ name = spec.name, position = spec.position })
    local mt = getmetatable(e)
    local old = mt.__newindex
    mt.__newindex = function(t, k, v) if k ~= "direction" then old(t, k, v) end end
    return e
  end
  for _ = 1, 50 do stubborn_res = build_plan.tick(task) if stubborn_res then break end end
end
check(stubborn_res and stubborn_res.detail:find("faces north, not south", 1, true) ~= nil,
  "build_plan: a fluid machine that still faces the wrong way is reported as a failed step ("
  .. tostring(stubborn_res and stubborn_res.detail) .. ")")

-- ------------------------------------------------------------------ place
c = fresh_character()
local task = { item = "assembling-machine-2", position = { x = 0.5, y = 0.5 }, direction = 8, recipe = "processing-unit" }
build.place.start(task)
local r = build.place.tick(task)
check(r and r.status == "done" and found.direction == 8, "place: fluid-recipe machine faces south (" .. tostring(r and r.detail) .. ")")
check(r and r.detail:find("facing south", 1, true) ~= nil, "place: detail names the real direction")

c = fresh_character()
task = { item = "assembling-machine-2", position = { x = 0.5, y = 0.5 }, direction = 4 }
build.place.start(task)
r = build.place.tick(task)
check(r and r.status == "done" and found.direction == 0, "place: no recipe → engine leaves it north")
check(r and not r.detail:find("facing east", 1, true) and r.detail:find("faces north", 1, true) ~= nil,
  "place: detail doesn't claim east and says it faces north (" .. tostring(r and r.detail) .. ")")

-- ------------------------------------------------- set_recipe with direction
c = fresh_character()
found = machine({ name = "assembling-machine-2", position = { x = 0.5, y = 0.5 } })
task = { target = { x = 0.5, y = 0.5 }, recipe = "rocket-fuel", direction = 4 }
build.set_recipe.start(task)
r = build.set_recipe.tick(task)
check(r and r.status == "done" and found.direction == 4,
  "set_recipe: direction turns the machine once the fluid recipe is set (" .. tostring(r and r.detail) .. ")")
check(r and r.detail:find("facing east", 1, true) ~= nil, "set_recipe: detail names the direction")

c = fresh_character()
found = machine({ name = "assembling-machine-2", position = { x = 0.5, y = 0.5 } })
task = { target = { x = 0.5, y = 0.5 }, recipe = "iron-gear-wheel", direction = 8 }
build.set_recipe.start(task)
r = build.set_recipe.tick(task)
check(r and r.status == "done" and found.direction == 0 and r.detail:find("faces north", 1, true) ~= nil,
  "set_recipe: a solid recipe can't take a direction — done, with a note (" .. tostring(r and r.detail) .. ")")

c = fresh_character()
found = machine({ name = "assembling-machine-2", position = { x = 0.5, y = 0.5 } })
task = { target = { x = 0.5, y = 0.5 }, recipe = "rocket-fuel" }
build.set_recipe.start(task)
r = build.set_recipe.tick(task)
check(r and r.status == "done" and found.direction == 0, "set_recipe: without direction the machine isn't turned")

-- ------------- build_plan: no inserts into a machine that faces the wrong way
local inserted_into_stubborn = 0
do
  c = fresh_character()
  _G.prototypes.item["rocket-fuel"] = {}
  local task = { steps = { { item = "assembling-machine-2", position = { x = 0.5, y = 0.5 }, direction = 8,
    recipe = "rocket-fuel", insert = { ["rocket-fuel"] = 5 } } }, auto_craft = false }
  build_plan.start(task)
  c.surface.create_entity = function(spec)
    local e = machine({ name = spec.name, position = spec.position })
    local mt = getmetatable(e)
    local old = mt.__newindex
    mt.__newindex = function(t, k, v) if k ~= "direction" then old(t, k, v) end end
    rawset(e, "insert", function(st) inserted_into_stubborn = inserted_into_stubborn + st.count return st.count end)
    return e
  end
  for _ = 1, 50 do stubborn_res = build_plan.tick(task) if stubborn_res then break end end
end
check(inserted_into_stubborn == 0, "build_plan: nothing is inserted into a fluid machine facing the wrong way")
check(stubborn_res and stubborn_res.detail:find("not inserted", 1, true) ~= nil,
  "build_plan: the step says the items were not inserted (" .. tostring(stubborn_res and stubborn_res.detail) .. ")")

-- ---------- set_recipe: a hard direction failure still reports the leftovers
do
  c = fresh_character()
  found = machine({ name = "assembling-machine-2", position = { x = 0.5, y = 0.5 } })
  local mt = getmetatable(found)
  local old = mt.__newindex
  rawset(found, "set_recipe", function(name)
    old(found, "recipe", name)
    return { { name = "iron-plate", count = 7 } }
  end)
  mt.__newindex = function(t, k, v) if k ~= "direction" then old(t, k, v) end end
  local t2 = { target = { x = 0.5, y = 0.5 }, recipe = "rocket-fuel", direction = 4 }
  build.set_recipe.start(t2)
  local r2 = build.set_recipe.tick(t2)
  check(r2 and r2.status == "failed" and r2.detail:find("took 7 leftover items", 1, true) ~= nil,
    "set_recipe: the failed direction result keeps the leftover report (" .. tostring(r2 and r2.detail) .. ")")
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
