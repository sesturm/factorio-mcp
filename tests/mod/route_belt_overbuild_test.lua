-- Offline tests (#16): route_belt never builds over a belt that is not part
-- of its own line — built belts of any force, belt ghosts, and belts queued in
-- build jobs (any character's) — never pours a foreign belt into the route or
-- the route into one unless asked, passes under foreign belts with
-- undergrounds, and says why when there is no way.
-- Runs scripts/route/api.lua + scan.lua against a small stub world.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

local BELT = { name = "transport-belt", type = "transport-belt" }
local UG = { name = "underground-belt", type = "underground-belt", max_underground_distance = 5 }
_G.defines = { build_check_type = { blueprint_ghost = 1 } }
_G.game = { tick = 0 }
_G.prototypes = {
  entity = { ["transport-belt"] = BELT, ["underground-belt"] = UG },
  item = { ["transport-belt"] = { place_result = BELT }, ["underground-belt"] = { place_result = UG },
    ["iron-plate"] = {} },
}
_G.storage = { tasks = { by_companion = {} } }

-- ------------------------------------------------------------ stub world
local FORCE = { name = "player", recipes = { ["transport-belt"] = { enabled = true }, ["underground-belt"] = { enabled = true } } }
local OTHER = { name = "other" }
local ents = {}
local function solid_at(x, y)
  for _, e in ipairs(ents) do
    if e.valid and e.type ~= "entity-ghost" and math.floor(e.position.x) == x and math.floor(e.position.y) == y then return e end
  end
end
local function add_belt(x, y, dir16, force, name, ug_type)
  local e = { valid = true, name = name or "transport-belt", type = (name == "underground-belt") and "underground-belt"
    or "transport-belt", position = { x = x + 0.5, y = y + 0.5 }, direction = dir16, force = force or FORCE,
    belt_to_ground_type = ug_type }
  ents[#ents + 1] = e
  return e
end
local function add_ghost(x, y, dir16)
  local e = { valid = true, name = "entity-ghost", type = "entity-ghost", ghost_name = "transport-belt",
    ghost_type = "transport-belt", position = { x = x + 0.5, y = y + 0.5 }, direction = dir16, force = FORCE }
  ents[#ents + 1] = e
  return e
end
local bodies, unknown_chunk
local function reset()
  ents = {}
  storage.tasks.by_companion = {}
  for k in pairs(bodies) do bodies[k] = nil end
  for k in pairs(unknown_chunk) do unknown_chunk[k] = nil end
end

local function in_area(e, a)
  local x, y = e.position.x, e.position.y
  return x > a[1][1] and x < a[2][1] and y > a[1][2] and y < a[2][2]
end
local function list_ok(v, t)
  if t == nil then return true end
  if type(t) == "string" then return v == t end
  for _, w in ipairs(t) do if w == v then return true end end
  return false
end
local surface = {
  find_entities_filtered = function(f)
    local out = {}
    for _, e in ipairs(ents) do
      local ok = e.valid and (f.force == nil or f.force == e.force)
      if ok and f.type then ok = list_ok(e.type, f.type) end
      if ok and f.ghost_type then ok = e.type == "entity-ghost" and list_ok(e.ghost_type, f.ghost_type) end
      if ok and f.area then
        local a = f.area
        if a.left_top then a = { { a.left_top.x, a.left_top.y }, { a.right_bottom.x, a.right_bottom.y } } end
        ok = in_area(e, a)
      end
      if ok and f.position then
        local p = f.position
        local px, py = p.x or p[1], p.y or p[2]
        local r = f.radius or 0.5
        ok = (e.position.x - px) ^ 2 + (e.position.y - py) ^ 2 <= r * r
      end
      if ok then
        out[#out + 1] = e
        if f.limit and #out >= f.limit then break end
      end
    end
    return out
  end,
  count_entities_filtered = function() return 0 end,
  -- like the real blueprint_ghost check, a ghost does not stop a placement
  can_place_entity = function(t)
    local p = t.position
    return solid_at(math.floor(p[1] or p.x), math.floor(p[2] or p.y)) == nil
  end,
}
local char = { valid = true, surface = surface, force = FORCE, position = { x = 0, y = 0 } }
char.get_item_count = function() return 100 end

-- bodies[name]: another character's body (false = dead, no body); default: same surface and force as ours
bodies = {}
package.loaded["scripts.companion"] = { require_companion = function() return char end,
  get = function(name)
    local b = bodies[name]
    if b == false then return nil end
    return b or char
  end,
  context = function() return "Me" end }
-- unknown_chunk["cx,cy"] = true: that 32x32 chunk is unexplored
unknown_chunk = {}
package.loaded["scripts.vision"] = { is_known = function(_, _, p)
    return not unknown_chunk[math.floor((p.x or p[1]) / 32) .. "," .. math.floor((p.y or p[2]) / 32)]
  end, require_known = function() end }
local api = require("scripts.route.api")
local scan = require("scripts.route.scan")

do -- one shared list of belt types (scripts/belt_types.lua), lane splitters included
  local shared = require("scripts.belt_types")
  local has_ls = false
  for _, t in ipairs(scan.BELT_TYPES) do if t == "lane-splitter" then has_ls = true end end
  check(scan.BELT_TYPES == shared.LIST and has_ls and shared.SET["lane-splitter"],
    "belt types: route scan uses the shared list, lane splitters included")
end

local function route(from, to, extra)
  local p = { from = from, to = to, margin = 3 }
  for k, v in pairs(extra or {}) do p[k] = v end
  return pcall(api.route_belt, p)
end
local function on_any(r, tiles)
  for _, s in ipairs(r.steps) do
    for _, t in ipairs(tiles) do
      if math.floor(s.x) == t[1] and math.floor(s.y) == t[2] then return true end
    end
  end
  return false
end
local function column(x, y1, y2)
  local t = {}
  for y = y1, y2 do t[#t + 1] = { x, y } end
  return t
end
local function has(list, pat)
  for _, e in ipairs(list or {}) do if e:find(pat) then return true end end
  return false
end

-- 1. a built belt line across the way: passed underneath, never built over
do
  reset()
  for y = -8, 8 do add_belt(5, y, 8) end
  local ok, r = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 })
  check(ok, "a belt line across: routed" .. (ok and "" or (" — " .. tostring(r))))
  if ok then
    check(not on_any(r, column(5, -8, 8)), "no step on the foreign belt")
    check(r.underground_pairs == 1, "it passes under the line with one underground pair")
    check(has(r.effects, "passes under 1 belt tile"), "the report says it passes under a belt")
  end
  local ok2, r2 = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 }, { allow_underground = false })
  check(not ok2 and tostring(r2):find("never builds over") and tostring(r2):find("transport%-belt at %(5%.5")
    and tostring(r2):find("underground"),
    "without undergrounds: refused, naming the belt it won't build over and the underground option")
end

-- 2. a ghost line across the way counts like a built one
do
  reset()
  for y = -8, 8 do add_ghost(5, y, 8) end
  local ok, r = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 })
  check(ok and not on_any(r, column(5, -8, 8)), "a ghost belt line: never built over")
  local ok2, r2 = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 }, { allow_underground = false })
  check(not ok2 and tostring(r2):find("ghost"), "without undergrounds: the refusal names the ghost")
end

-- 3. a belt queued in another character's build job counts too (the case in #16)
do
  reset()
  local steps = {}
  for y = -8, 8 do steps[#steps + 1] = { item = "transport-belt", position = { x = 5.5, y = y + 0.5 }, direction = 8 } end
  storage.tasks.by_companion.Other = { queue = { { id = 7, type = "build_plan", steps = steps } } }
  local ok, r = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 })
  check(ok and not on_any(r, column(5, -8, 8)), "a queued belt line: never built over")
  local ok2, r2 = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 }, { allow_underground = false })
  check(not ok2 and tostring(r2):find("job #7"), "without undergrounds: the refusal names the queued job")
  -- steps a running build_plan already placed are not counted again
  storage.tasks.by_companion.Other = { active = { id = 8, type = "build_plan", steps = steps, _index = #steps + 1 },
    queue = {} }
  local ok3, r3 = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 }, { allow_underground = false })
  check(ok3 and r3.length == 11, "a finished build job's steps no longer block")
  -- a queued single place job too
  storage.tasks.by_companion.Other = { queue = { { id = 9, type = "place", item = "transport-belt",
    position = { x = 3, y = 0 }, direction = 4 } } }
  local ok4, r4 = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 })
  check(ok4 and not on_any(r4, { { 3, 0 } }), "a queued place job's belt: never built over")
  -- replace=true cancels the caller's own queue first: its queued belts don't count, other characters' still do
  storage.tasks.by_companion.Me = { queue = { { id = 10, type = "build_plan", steps = steps } } }
  local ok5 = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 }, { allow_underground = false })
  check(not ok5, "own queued belts count without replace")
  local ok6, r6 = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 },
    { allow_underground = false, replace_queue = true })
  check(ok6 and on_any(r6, { { 3, 0 } }) == false, "replace_queue: own queued belts are ignored, another's place job is not")
end

-- 4. endpoints on a belt: refused with the explicit way to join it
do
  reset()
  add_belt(0, 0, 4)
  add_belt(10, 0, 4)
  local ok, r = route({ x = 0, y = 0 }, { x = 8, y = 3 })
  check(not ok and tostring(r):find("start tile") and tostring(r):find('port="belt"'),
    "start on a belt: refused, pointing to port=\"belt\"")
  local ok2, r2 = route({ x = 2, y = 3 }, { x = 10, y = 0 })
  check(not ok2 and tostring(r2):find("goal tile") and tostring(r2):find('port="belt"'),
    "goal on a belt: refused, pointing to port=\"belt\"")
  local ok3, r3 = route({ x = 0, y = 0, port = "belt" }, { x = 10, y = 0, port = "belt" })
  check(ok3, "port=belt at both ends: continues one and joins the other" .. (ok3 and "" or (" — " .. tostring(r3))))
  if ok3 then check(not on_any(r3, { { 0, 0 }, { 10, 0 } }), "the joined belts themselves are not rebuilt") end
end

-- 5. a belt that outputs into the start or goal tile would merge into the route
do
  reset()
  add_belt(0, 0, 4) -- outputs into (1, 0)
  local ok, r = route({ x = 1, y = 0 }, { x = 8, y = 0 })
  check(not ok and tostring(r):find("outputs into the start tile"), "start fed by a belt: refused")
  local ok2, r2 = route({ x = 0, y = 0, port = "belt" }, { x = 8, y = 0 })
  check(ok2 and has(r2.effects, "continues"), "port=belt on that belt: continues it")
  reset()
  add_belt(9, 0, 12) -- faces west, outputs into (8, 0)
  local ok3, r3 = route({ x = 1, y = 0 }, { x = 8, y = 0 })
  check(not ok3 and tostring(r3):find("outputs into the goal tile"), "goal fed by a belt: refused")
end

-- 6. continuing a belt whose output tile already holds the next belt of its line
do
  reset()
  add_belt(0, 0, 4)
  add_belt(1, 0, 4)
  local ok, r = route({ x = 0, y = 0, port = "belt" }, { x = 8, y = 3 })
  check(not ok and tostring(r):find("already outputs into"), "continuing mid-line: refused, the line goes on")
end

-- 7. a free goal direction never points into a foreign belt; an explicit one is reported
do
  reset()
  add_belt(9, 0, 8) -- east of the goal tile, facing south
  local ok, r = route({ x = 1, y = 0 }, { x = 8, y = 0 })
  check(ok and r.finish.direction ~= "east", "free goal direction: the last belt does not feed the foreign belt")
  local ok2, r2 = route({ x = 1, y = 0, direction = 4 }, { x = 8, y = 0, direction = 4 })
  check(ok2 and has(r2.warnings, "outputs into transport%-belt at %(9%.5"),
    "explicit goal direction into a belt: routed with a warning")
end

-- 8. undergrounds don't pair with a same-tier foreign underground on the line
do
  reset()
  for y = -8, 8 do add_belt(5, y, 8) end
  add_belt(2, 0, 4, OTHER, "underground-belt", "input") -- would take an exit of ours on row 0 as its partner
  local ok, r = route({ x = 3, y = 0, direction = 4 }, { x = 10, y = 0 }, { margin = 2 })
  check(ok, "a foreign underground entrance behind the start: routed" .. (ok and "" or (" — " .. tostring(r))))
  if ok then
    local bad = false
    for _, s in ipairs(r.steps) do
      if s.item == "underground-belt" and math.floor(s.y) == 0 then bad = true end
    end
    check(not bad, "no own underground on the row of the foreign entrance")
  end
end

-- 9. another force's queued belts and a dead character's queue don't count (#46 review)
do
  reset()
  local steps = {}
  for y = -8, 8 do steps[#steps + 1] = { item = "transport-belt", position = { x = 5.5, y = y + 0.5 }, direction = 8 } end
  storage.tasks.by_companion.Foreign = { queue = { { id = 20, type = "build_plan", steps = steps } } }
  bodies.Foreign = { valid = true, surface = surface, force = OTHER }
  local ok, r = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 }, { allow_underground = false })
  check(ok and r.length == 11, "another force's queued belts don't count" .. (ok and "" or (" — " .. tostring(r))))
  bodies.Foreign = false
  local ok2, r2 = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 }, { allow_underground = false })
  check(ok2 and r2.length == 11, "a dead character's queue (no body) doesn't count")
  bodies.Foreign = nil
  local ok3 = route({ x = 0, y = 0, direction = 4 }, { x = 10, y = 0, direction = 4 }, { allow_underground = false })
  check(not ok3, "the same queue of a living same-force character counts")
  -- only steps near the routing area are collected
  local q = scan.queued_belts(surface, nil, FORCE, { 4, -2, 6, 2 })
  check(#q == 4, "queued_belts keeps only the steps inside the box (got " .. #q .. ")")
end

-- 10. a queued underground on a built one's tile does not hide the built direction (#46 review)
do
  reset()
  add_belt(5, 0, 4, FORCE, "underground-belt", "output")
  storage.tasks.by_companion.Other = { queue = { { id = 30, type = "place", item = "underground-belt",
    position = { x = 5, y = 0 }, direction = 8, underground_type = "input" } } }
  local g = scan.build({ surface = surface, force = FORCE, place_name = "transport-belt" }, 0, -3, 10, 3)
  local i = g.idx(5, 0)
  check(g.ug_dir[i] == 1 and g.belt_who[i].kind == "belt", "the built underground's direction (east) is kept")
end

-- 11. blockers on unexplored ground are not described (#46 review)
do
  reset()
  for y = -8, 8 do add_belt(28, y, 8) end -- explored, in the way
  for y = -8, 8 do add_belt(32, y, 8) end -- next to the start, but in the unexplored chunk east of x = 31
  unknown_chunk["1,-1"] = true
  unknown_chunk["1,0"] = true
  local ok, r = route({ x = 30, y = 0, direction = 12 }, { x = 26, y = 0, direction = 12 }, { allow_underground = false })
  check(not ok and tostring(r):find(" 7 tile%(s%) refused") and tostring(r):find("%(28%.5") and not tostring(r):find("%(32%.5"),
    "a refusal names belts on explored tiles only")
  reset()
  add_belt(32, 0, 12) -- faces west, outputs into the goal tile (31, 0) from the unexplored chunk east of it
  unknown_chunk["1,0"] = true
  local ok2, r2 = route({ x = 24, y = 0 }, { x = 31, y = 0 })
  check(not ok2 and tostring(r2):find("unexplored") and not tostring(r2):find("%(32%.5"),
    "a feeding belt on unexplored ground is not located")
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
