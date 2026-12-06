-- Offline tests (#15): route_pipe joins an existing line of the same fluid
-- (start or goal on or next to a pipe), never connects to a foreign fluid,
-- passes foreign lines with pipe-to-ground, and explains a refusal.
-- Runs scripts/route/api.lua + scan.lua against a small stub world.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.defines = { build_check_type = { blueprint_ghost = 1 } }
_G.game = { tick = 0 }
_G.prototypes = {
  entity = {
    pipe = { name = "pipe" },
    ["pipe-to-ground"] = { name = "pipe-to-ground", max_underground_distance = 10, fluidbox_prototypes = { { pipe_connections = {
      { connection_type = "normal" }, { connection_type = "underground", max_underground_distance = 10 } } } } },
  },
  fluid = { water = {}, ["crude-oil"] = {}, ["light-oil"] = {} },
}

-- ------------------------------------------------------------ stub world
local FORCE = { name = "player", recipes = { pipe = { enabled = true }, ["pipe-to-ground"] = { enabled = true } } }
local OTHER = { name = "enemy" }
local ents = {}
local function at(x, y)
  for _, e in ipairs(ents) do
    if e.valid and math.floor(e.position.x) == x and math.floor(e.position.y) == y then return e end
  end
end
local DX, DY = { [0] = 0, 1, 0, -1 }, { [0] = -1, 0, 1, 0 }
local function add_pipe(x, y, fluid, force)
  local e = { valid = true, name = "pipe", type = "pipe", position = { x = x + 0.5, y = y + 0.5 }, force = force or FORCE,
    fluid = fluid, fluids_count = 1 }
  e.get_fluid = function(k) return e.fluid and { name = e.fluid, amount = 50 } or nil end
  e.get_fluid_filter = function(k) return nil end
  e.get_fluid_box_pipe_connections = function(k)
    local out = {}
    for d = 0, 3 do
      local tx, ty = x + DX[d], y + DY[d]
      local t = at(tx, ty)
      out[#out + 1] = { connection_type = "normal", position = { x = x + 0.5, y = y + 0.5 },
        target_position = { x = tx + 0.5, y = ty + 0.5 }, target = (t and t.type == "pipe") and t or nil }
    end
    return out
  end
  ents[#ents + 1] = e
  return e
end
local function add_wall(x, y)
  local e = { valid = true, name = "stone-wall", type = "wall", position = { x = x + 0.5, y = y + 0.5 }, force = FORCE }
  ents[#ents + 1] = e
  return e
end
local function reset() ents = {} end

local function in_area(e, a)
  local x, y = e.position.x, e.position.y
  return x > a[1][1] and x < a[2][1] and y > a[1][2] and y < a[2][2]
end
local function type_ok(e, t)
  if t == nil then return true end
  if type(t) == "string" then return e.type == t end
  for _, v in ipairs(t) do if v == e.type then return true end end
  return false
end
local surface = {
  find_entities_filtered = function(f)
    local out = {}
    for _, e in ipairs(ents) do
      local ok = e.valid and type_ok(e, f.type) and (f.force == nil or f.force == e.force)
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
  can_place_entity = function(t)
    local p = t.position
    return at(math.floor(p[1] or p.x), math.floor(p[2] or p.y)) == nil
  end,
}
local char = { valid = true, surface = surface, force = FORCE, position = { x = 0, y = 0 } }
char.get_item_count = function() return 100 end

package.loaded["scripts.companion"] = { require_companion = function() return char end }
package.loaded["scripts.vision"] = { is_known = function() return true end, require_known = function() end }
local api = require("scripts.route.api")

local function route(from, to, extra)
  local p = { from = from, to = to, margin = 4 }
  for k, v in pairs(extra or {}) do p[k] = v end
  local ok, r = pcall(api.route_pipe, p)
  return ok, r
end
local function touches_foreign(r, fluid)
  -- does any placed pipe sit next to a pipe holding another fluid (or none)?
  for _, s in ipairs(r.steps) do
    if s.item == "pipe" then
      local x, y = math.floor(s.x), math.floor(s.y)
      for d = 0, 3 do
        local n = at(x + DX[d], y + DY[d])
        if n and n.type == "pipe" and n.fluid ~= fluid then return true end
      end
    end
  end
  return false
end

-- 1. start next to an existing water line
do
  reset()
  for y = 0, 4 do add_pipe(0, y, "water") end
  local ok, r = route({ x = 1, y = 2 }, { x = 8, y = 2 })
  check(ok, "start next to a water pipe: routed" .. (ok and "" or (" — " .. tostring(r))))
  if ok then
    check(r.fluid == "water", "the route's fluid is inferred from the line it joins")
    check(r.steps[1].x == 1.5 and r.steps[1].y == 2.5, "the first pipe sits on the requested start tile")
    local joined = false
    for _, e in ipairs(r.effects) do if e:find("joins the existing water line", 1, true) then joined = true end end
    check(joined, "the report says where it joins the water line")
  end
end

-- 2. goal on an existing pipe (the tile of the pipe itself) and start on one
do
  reset()
  for y = 0, 4 do add_pipe(10, y, "water") end
  local ok, r = route({ x = 2, y = 2 }, { x = 10, y = 2 })
  check(ok, "goal on a water pipe: routed" .. (ok and "" or (" — " .. tostring(r))))
  if ok then
    local last = r.steps[#r.steps]
    check(math.floor(last.x) == 9, "the last pipe sits next to the existing pipe")
  end
  add_pipe(0, 2, "water")
  local ok2, r2 = route({ x = 0, y = 2 }, { x = 10, y = 2 })
  check(ok2 and r2.fluid == "water", "start on a pipe and goal on a pipe of the same fluid: routed")
end

-- 3. a foreign line across the way is passed underground
do
  reset()
  add_pipe(0, 2, "water")
  for y = -6, 10 do add_pipe(5, y, "crude-oil") end
  local ok, r = route({ x = 1, y = 2 }, { x = 9, y = 2 }, { margin = 3 })
  check(ok, "a crude line between: routed" .. (ok and "" or (" — " .. tostring(r))))
  if ok then
    local ptg = 0
    for _, s in ipairs(r.steps) do if s.item == "pipe-to-ground" then ptg = ptg + 1 end end
    check(ptg == 2, "it passes the crude line with one pipe-to-ground pair")
    check(not touches_foreign(r, "water"), "no pipe of the route touches the crude line")
  end
  local ok2, r2 = route({ x = 1, y = 2 }, { x = 9, y = 2 }, { margin = 3, allow_underground = false })
  check(not ok2 and tostring(r2):find("crude%-oil") and tostring(r2):find("pipe%-to%-ground"),
    "without undergrounds: refused, naming the crude line and pipe-to-ground")
end

-- 4. refuse when only a mix is possible
do
  reset()
  add_pipe(0, 2, "water")
  add_pipe(10, 2, "crude-oil")
  local ok, r = route({ x = 1, y = 2 }, { x = 9, y = 2 })
  check(not ok and tostring(r):find("mix"), "water at one end, crude at the other: refused as a mix")
  reset()
  add_pipe(0, 2, "water")
  add_pipe(2, 2, "crude-oil")
  local ok2, r2 = route({ x = 1, y = 2 }, { x = 9, y = 2 }, { fluid = "water" })
  check(not ok2 and tostring(r2):find("no usable start") and tostring(r2):find("crude%-oil"),
    "a start between water and crude: refused, naming the crude pipe")
end

-- 5. an empty neighbour line counts as unknown; joining it on its own tile works
do
  reset()
  add_pipe(0, 2, nil)
  local ok, r = route({ x = 1, y = 2 }, { x = 8, y = 2 }, { fluid = "water" })
  check(not ok and tostring(r):find("empty"), "next to an empty pipe: refused (fluid unknown)")
  local ok2 = route({ x = 0, y = 2 }, { x = 8, y = 2 })
  check(ok2, "starting on the empty pipe itself joins it")
end

-- 6. blocked start and search limit say so
do
  reset()
  add_wall(1, 2)
  local ok, r = route({ x = 1, y = 2 }, { x = 8, y = 2 })
  check(not ok and tostring(r):find("not free") and tostring(r):find("stone%-wall"), "a blocked start names what is there")
  reset()
  for x = 3, 6 do for y = -10, 14 do if not (x == 4 and y == 13) then add_wall(x, y) end end end
  local ok2, r2 = route({ x = 1, y = 2 }, { x = 9, y = 2 }, { allow_underground = false, max_expansions = 5 })
  check(not ok2 and tostring(r2):find("search limit"), "a spent search budget says 'search limit reached'")
end

-- 7. a foreign force's pipe as an endpoint is not joined (only own entities are endpoints)
do
  reset()
  add_pipe(0, 2, "water", OTHER)
  local ok = route({ x = 0, y = 2 }, { x = 8, y = 2 })
  check(not ok, "another force's pipe tile is not a usable start")
end

-- 8. several fluids at both ends: the default fluid is one both ends can take
local function add_machine(x, y, boxes)
  -- boxes: { {fluid, dir}, ... }, one connection per box, pointing to dir
  local e = { valid = true, name = "chemical-plant", type = "assembling-machine", position = { x = x + 0.5, y = y + 0.5 },
    force = FORCE, fluids_count = #boxes }
  e.get_fluid = function(k) return nil end
  e.get_fluid_filter = function(k) return boxes[k][1] end
  e.get_fluid_box_pipe_connections = function(k)
    local d = boxes[k][2]
    return { { connection_type = "normal", position = { x = x + 0.5, y = y + 0.5 },
      target_position = { x = x + DX[d] + 0.5, y = y + DY[d] + 0.5 } } }
  end
  ents[#ents + 1] = e
  return e
end
do
  reset()
  add_machine(0, 2, { { "water", 3 }, { "crude-oil", 2 }, { "light-oil", 0 } })
  add_machine(10, 2, { { "crude-oil", 3 }, { "light-oil", 2 } })
  local ok, r = route({ x = 0, y = 2 }, { x = 10, y = 2 })
  check(ok, "first free connection carries water, the goal only crude/light: routed" .. (ok and "" or (" — " .. tostring(r))))
  if ok then check(r.fluid == "crude-oil", "it picks the first fluid both ends share (crude-oil)") end
  local ok2, r2 = route({ x = 0, y = 2 }, { x = 10, y = 2 }, { fluid = "light-oil" })
  check(ok2 and r2.fluid == "light-oil", "fluid= still chooses among the shared fluids")
  local ok3, r3 = route({ x = 0, y = 2 }, { x = 10, y = 2 }, { fluid = "water" })
  check(not ok3 and tostring(r3):find("no free connection for water"), "fluid=water: refused, the goal has no water connection")
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
