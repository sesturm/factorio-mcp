-- Offline tests for map_warnings: the whole-charted-ground warning sweep.
-- Uses the REAL scripts.analyze classification (exported) and a stubbed
-- vision filter; entity stubs carry a status number from a fake enum.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

_G.storage = {}
local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

local S = { normal = 1, working = 2, no_power = 3, not_plugged_in_electric_network = 4,
  no_fuel = 5, full_output = 6, waiting_for_source_items = 7, no_recipe = 8,
  no_minable_resources = 9 }
local status_names = {}
for n, v in pairs(S) do status_names[v] = n end
_G.defines = { entity_status = S }

-- analyze.lua is loaded for real (it only needs these at load time).
package.loaded["scripts.companion"] = { require_companion = function() return {} end }
package.loaded["scripts.vision"] = {}
package.loaded["scripts.perceive"] = {}
local analyze = require("scripts.analyze")
check(analyze.PROBLEM_STATUSES.no_power and not analyze.PROBLEM_STATUSES.waiting_for_source_items,
  "map_warnings: analyze exports the shared problem classification")
local names = analyze.status_names()
check(names[S.no_power] == "no_power", "map_warnings: analyze exports the status name map")

local character = {
  position = { x = 0, y = 0 },
  surface = { name = "nauvis", index = 1 },
  force = { name = "player" },
}
package.loaded["scripts.companion"] = {
  require_companion = function() return character end,
  get = function() return character end,
}

local found -- what the surface query returns
character.surface.count_entities_filtered = function() return #found end
character.surface.get_chunks = function() local n = 0
  return function() n = n + 1 if n == 1 then return { x = 0, y = 0 } elseif n == 2 then return { x = -4, y = 0 }
    elseif n == 3 then return { x = -4, y = -4 } elseif n == 4 then return { x = 0, y = -4 } end end
end
character.surface.find_entities_filtered = function(filter)
  check(filter.force == character.force, "map_warnings: queries its own force")
  return found
end
package.loaded["scripts.vision"] = {
  known_fn = function() return function(cx, cy) return not (cx == 3 and cy == 3) end end, -- chunk (3, 3) is in the fog
}

local warnings = require("scripts.warnings")

local function ent(name, type, status, x, y, extra)
  local e = { valid = true, name = name, type = type or "assembling-machine",
    status = status, position = { x = x, y = y } }
  for k, v in pairs(extra or {}) do e[k] = v end
  return e
end

-- grouping, classification, ordering, positions
found = {
  ent("assembling-machine-1", nil, S.no_power, 10, 0),
  ent("assembling-machine-1", nil, S.no_power, 2, 0),
  ent("burner-inserter", "inserter", S.not_plugged_in_electric_network, 5, 5),
  ent("burner-mining-drill", "mining-drill", S.no_fuel, -3, 0),
  ent("electric-mining-drill", "mining-drill", S.no_minable_resources, -2, -2), -- dead: ore gone
  ent("transport-belt", "transport-belt", S.normal, 1, 1),          -- healthy: skipped
  ent("inserter", "inserter", S.waiting_for_source_items, 1, 1),     -- idle, no warning icon: skipped
  ent("agent-7", "character", S.no_power, 0, 0),                     -- characters: skipped
  ent("stone-furnace", nil, S.no_power, 99, 99),  -- uncharted: skipped
  ent("steel-furnace", nil, S.full_output, -1, 4),
}
local r = warnings.map_warnings({})
check(r.with_problems == 6 and r.entities_checked == 8,
  "map_warnings: 6 problem machines of 8 checked; healthy, characters and fog excluded")
check(#r.groups == 6 and r.groups[6].idle == true and r.groups[6].problem == "waiting_for_source_items",
  "map_warnings: idle inserters get their own trailing section, never a problem group")
do
  local dead
  for _, g in ipairs(r.groups) do
    if g.problem == "no_minable_resources" then dead = g end
  end
  check(dead and dead.count == 1 and dead.entities[1].x == -2 and dead.entities[1].y == -2,
    "map_warnings: a drill on depleted ore is a warning group — the map screen's decomposition candidate")
end
check(r.groups[1].problem == "no_power" and r.groups[1].count == 2 and r.groups[1].idle == nil,
  "map_warnings: problem groups sorted by count, no_power first")
check(r.groups[1].by_name["assembling-machine-1"] == 2 and #r.groups[1].entities == 2,
  "map_warnings: by_name breakdown and entity list per group")
check(r.groups[1].entities[1].x == 2 and r.groups[1].entities[2].x == 10,
  "map_warnings: entities nearest-first within a group")
local fog_free = true
for _, g in ipairs(r.groups) do
  for _, e in ipairs(g.entities) do
    if e.x == 99 and e.y == 99 then fog_free = false end
  end
end
check(fog_free, "map_warnings: nothing from uncharted ground is reported")

-- a clean factory
found = { ent("transport-belt", "transport-belt", S.normal, 0, 0) }
r = warnings.map_warnings({})
check(r.with_problems == 0 and (r.groups == nil or #r.groups == 0),
  "map_warnings: a healthy factory reports no groups")

-- the per-group cap
found = {}
for i = 1, 65 do
  found[#found + 1] = ent("assembling-machine-1", nil, S.no_recipe, i, 0)
end
for i = 1, 25 do
  found[#found + 1] = ent("inserter", "inserter", S.waiting_for_source_items, -i, 0)
end
r = warnings.map_warnings({})
check(#r.groups[1].entities == 60 and r.groups[1].more == 5 and r.groups[1].count == 65,
  "map_warnings: at most 60 positions per group, the rest counted in more")
check(r.groups[#r.groups].idle == true and #r.groups[#r.groups].entities == 20 and r.groups[#r.groups].more == 5,
  "map_warnings: the idle section caps at 20 positions, the rest counted in more, and stays last")

-- 0.3.7: summary / paging / area parameters; none of them changes the default reply
found = {}
for i = 1, 65 do
  found[#found + 1] = ent("assembling-machine-1", nil, S.no_power, i, 0)
end
for i = 1, 3 do
  found[#found + 1] = ent("burner-mining-drill", "mining-drill", S.no_fuel, -100 - i, 0)
end
for i = 1, 25 do
  found[#found + 1] = ent("inserter", "inserter", S.waiting_for_source_items, -i, 0)
end
r = warnings.map_warnings({})
check(r.group == nil and r.others == nil and r.limit == nil and r.cell == nil and r.area == nil,
  "map_warnings: no parameters, no new reply fields (backwards compatible)")

r = warnings.map_warnings({ limit = 0 })
check(r.with_problems == 68 and #r.groups == 3 and #r.groups[1].entities == 0 and r.groups[1].more == 65
  and r.groups[1].count == 65 and r.groups[1].by_name["assembling-machine-1"] == 65 and r.limit == 0,
  "map_warnings: limit 0 is the summary — counts and names, no positions, more counts them")
check(r.groups[3].idle == true and #r.groups[3].entities == 0 and r.groups[3].more == 25,
  "map_warnings: the summary keeps the idle section last, without positions")

r = warnings.map_warnings({ group = "no_power", offset = 60, limit = 10 })
check(#r.groups == 1 and r.groups[1].problem == "no_power" and r.group == "no_power",
  "map_warnings: group= returns only that group")
check(#r.groups[1].entities == 5 and r.groups[1].entities[1].x == 61 and r.groups[1].offset == 60
  and r.groups[1].more == nil,
  "map_warnings: offset pages past the default cap of 60, nearest-first order kept")
check(r.others.no_fuel == 3 and r.others.waiting_for_source_items == 25 and r.others.no_power == nil,
  "map_warnings: the other groups ride along as counts")
r = warnings.map_warnings({ group = "no_power", limit = 200 })
check(#r.groups[1].entities == 65 and r.groups[1].more == nil,
  "map_warnings: a group's limit may exceed the default cap")
r = warnings.map_warnings({ group = "no_power", limit = 9999 })
check(#r.groups[1].entities == 65 and r.limit == 500, "map_warnings: limit is clamped to 500")
r = warnings.map_warnings({ group = "no_such_problem" })
check(#r.groups == 0 and r.others.no_power == 65, "map_warnings: an unknown group is empty, others still counted")

r = warnings.map_warnings({ x = -102, y = 0, radius = 5 })
check(r.with_problems == 3 and #r.groups == 1 and r.groups[1].problem == "no_fuel"
  and r.area and r.area.radius == 5,
  "map_warnings: the area filter keeps only machines inside it and echoes the area")
check(r.groups[1].entities[1].x == -102 or r.groups[1].entities[1].x == -102.0,
  "map_warnings: inside an area, distances count from its centre")
r = warnings.map_warnings({ x1 = 0, y1 = -1, x2 = 10.5, y2 = 1 })
check(r.with_problems == 10 and r.area.shape == "rect", "map_warnings: rectangle filter")

r = warnings.map_warnings({ cell = 32, limit = 0 })
local np = r.groups[1]
check(r.cell == 32 and np.cells and #np.cells == 3 and np.cells[1].count == 32 and np.cells[2].count == 31 and np.cells[3].count == 2
  and np.cells[1].x1 == 32 and np.cells[1].x2 == 64,
  "map_warnings: cell= counts each group per map square, busiest first")
check(r.groups[2].cells[1].count == 3 and r.groups[2].cells[1].x1 == -128,
  "map_warnings: squares are floor-aligned on negative coordinates")
local ok, err = pcall(warnings.map_warnings, { cell = 2 })
check(not ok and tostring(err):find("cell must be"), "map_warnings: absurd cell sizes are refused")

found = { ent("car", "car", S.no_fuel, 31.96875, 0.5) }
r = warnings.map_warnings({ cell = 32 })
local q = r.groups[1].cells[1]
check(q.x1 == 0 and q.x2 == 32 and r.groups[1].entities[1].x == 32,
  "map_warnings: squares use the raw position, not the rounded display value")
local e1 = r.groups[1].entities[1]
check(e1._x == nil and e1._y == nil and e1._d == nil, "map_warnings: helper fields stay out of the reply")

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
