-- Offline tests for set_recipe clear (build.lua): a player can clear a
-- machine's recipe in the GUI (e.g. to idle a cracking plant); the tool
-- couldn't — "" or "none" came back as "unknown recipe". clear = true now
-- removes the recipe and hands what was inside back to the character.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.defines = { direction = { north = 0, east = 4, south = 8, west = 12 } }

local c = { force = { recipes = {
  ["iron-gear-wheel"] = { enabled = true },
  ["light-oil-cracking"] = { enabled = true },
} } }
local given = {}
local overflow = 0 -- how many of each given stack don't fit
local target -- the entity find_entity_near hands back, per case
local recorded

package.loaded["scripts.companion"] = {
  require_companion = function() return c end,
  get = function() return c end,
}
package.loaded["scripts.placement"] = {}
package.loaded["scripts.items"] = {
  give = function(_, stack)
    given[#given + 1] = stack
    return math.min(overflow, stack.count)
  end,
}
package.loaded["scripts.actions.approach"] = {
  ensure = function() return "ok" end,
  find_entity_near = function() return target, nil end,
}
package.loaded["scripts.actions.build_plan"] = {}
package.loaded["scripts.belts"] = {}
package.loaded["scripts.provenance"] = { record = function(_, what) recorded = what end }
_G.prototypes = { item = {}, entity = {} }

local build = require("scripts.actions.build")

local function machine(name, recipe, contents, fixed)
  local m = { name = name, type = "assembling-machine", valid = true,
    position = { x = 10.5, y = -3.5 }, prototype = { fixed_recipe = fixed }, calls = {} }
  m.get_recipe = function() return recipe and { name = recipe } or nil end
  -- the engine binds methods to their entity: e.set_recipe(nil) carries no self
  m.set_recipe = function(r)
    m.calls[#m.calls + 1] = { r }
    recipe = r
    return contents or {}
  end
  return m
end

local function run(task)
  given, recorded = {}, nil
  task.target = task.target or { x = 10.5, y = -3.5 }
  build.set_recipe.start(task)
  return build.set_recipe.tick(task)
end

-- clearing an assembler: recipe gone, ingredients and products come back
do
  target = machine("assembling-machine-2", "iron-gear-wheel",
    { { name = "iron-plate", count = 7, quality = "normal" }, { name = "iron-gear-wheel", count = 3 } })
  local r = run({ clear = true })
  check(r.status == "done", "clearing an assembler's recipe succeeds")
  check(#target.calls == 1 and target.calls[1][1] == nil, "the engine is asked to set no recipe")
  check(target.get_recipe() == nil, "the assembler has no recipe afterwards")
  check(#given == 2 and given[1].name == "iron-plate" and given[1].count == 7 and given[2].count == 3,
    "ingredients and products go back to the character")
  check(r.detail:find("was iron-gear-wheel", 1, true) and r.detail:find("took 10 leftover", 1, true),
    "the result names the old recipe and the items taken ('" .. r.detail .. "')")
  check(recorded == "cleared recipe iron-gear-wheel", "the change is recorded in provenance")
end

-- clearing a chemical plant (also an assembling-machine to the engine)
do
  target = machine("chemical-plant", "light-oil-cracking", {})
  local r = run({ clear = true })
  check(r.status == "done" and target.get_recipe() == nil, "clearing a chemical plant's recipe succeeds")
  check(r.detail:find("leftover", 1, true) == nil, "nothing inside: no leftover note ('" .. r.detail .. "')")
end

-- overflow spills, as with a recipe change
do
  target = machine("assembling-machine-1", "iron-gear-wheel", { { name = "iron-plate", count = 5 } })
  overflow = 2
  local r = run({ clear = true })
  overflow = 0
  check(r.detail:find("took 3 leftover", 1, true) and r.detail:find("2 didn't fit", 1, true),
    "overflow is reported as on the ground ('" .. r.detail .. "')")
end

-- already empty: done, no engine call
do
  target = machine("assembling-machine-1", nil)
  local r = run({ clear = true })
  check(r.status == "done" and #target.calls == 0 and r.detail:find("no recipe", 1, true),
    "a machine without a recipe is already cleared ('" .. r.detail .. "')")
end

-- fixed recipes stay
do
  target = machine("rocket-silo", "rocket-part", {}, "rocket-part")
  local r = run({ clear = true })
  check(r.status == "failed" and #target.calls == 0 and r.detail:find("fixed", 1, true),
    "a fixed recipe can't be removed ('" .. r.detail .. "')")
end

-- furnaces keep their own explanation
do
  target = machine("stone-furnace", nil)
  target.type = "furnace"
  local r = run({ clear = true })
  check(r.status == "failed" and r.detail:find("furnace", 1, true), "a furnace is refused as before")
end

-- argument checks
do
  local ok, err = pcall(build.set_recipe.start, { target = { x = 0, y = 0 } })
  check(not ok and tostring(err):find("clear = true", 1, true), "no recipe and no clear: the error points at clear")
  ok, err = pcall(build.set_recipe.start, { target = { x = 0, y = 0 }, recipe = "iron-gear-wheel", clear = true })
  check(not ok and tostring(err):find("not both", 1, true), "recipe and clear together are refused")
end

-- setting a recipe still works and returns leftovers
do
  target = machine("assembling-machine-2", "light-oil-cracking", { { name = "copper-plate", count = 4 } })
  local r = run({ recipe = "iron-gear-wheel" })
  check(r.status == "done" and target.calls[1][1] == "iron-gear-wheel" and r.detail:find("took 4 leftover", 1, true),
    "setting a recipe is unchanged ('" .. r.detail .. "')")
end

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
else
  print("all set_recipe tests passed")
  os.exit(0)
end
