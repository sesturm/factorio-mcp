-- Offline tests for scripts/route/core.lua on ASCII grids.
-- Run: lua tests/mod/route_test.lua
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path
local core = require("scripts.route.core")

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

-- Legend: . free   # blocked   T tree (soft)   x inserter/drill tile (touch)
--         > < ^ v  foreign belt facing east/west/north/south (occupies, feeds next tile)
--         u foreign underground-belt (direction unknown)
--         h / k foreign underground-belt facing east (horizontal axis) / south (vertical axis)
--         p foreign pipe (connects to 4 neighbours), empty
--         w / c  foreign pipe holding water / crude-oil
--         S start  G goal
local DIRS = { [">"] = 1, ["<"] = 3, ["^"] = 0, ["v"] = 2 }
local function grid(rows)
  local g = { H = #rows, W = #rows[1], blocked = {}, soft = {}, feed = {}, touch = {}, belt = {}, ug = {}, ug_dir = {},
    fluid_src = {}, fluid_src_fluid = {} }
  local FLUIDS = { p = false, w = "water", c = "crude-oil" }
  local S, G
  for y, row in ipairs(rows) do
    for x = 1, #row do
      local ch = row:sub(x, x)
      local i = (y - 1) * g.W + (x - 1)
      if ch == "#" then g.blocked[i] = true
      elseif ch == "T" then g.soft[i] = true
      elseif ch == "x" then g.touch[i] = true
      elseif DIRS[ch] then
        g.belt[i] = true
        local n = core.neighbour(g, i, DIRS[ch])
        if n then g.feed[n] = true end
      elseif ch == "u" then g.belt[i] = true; g.ug[i] = "underground-belt"
      elseif ch == "h" then g.belt[i] = true; g.ug[i] = "underground-belt"; g.ug_dir[i] = 1
      elseif ch == "k" then g.belt[i] = true; g.ug[i] = "underground-belt"; g.ug_dir[i] = 2
      elseif FLUIDS[ch] ~= nil then
        g.blocked[i] = true
        for d = 0, 3 do
          local n = core.neighbour(g, i, d)
          if n then
            g.fluid_src[n] = g.fluid_src[n] or {}; table.insert(g.fluid_src[n], i)
            g.fluid_src_fluid[n] = g.fluid_src_fluid[n] or {}; table.insert(g.fluid_src_fluid[n], FLUIDS[ch])
          end
        end
      elseif ch == "S" then S = i
      elseif ch == "G" then G = i end
    end
  end
  return g, S, G
end

local function route(rows, extra)
  local g, S, G = grid(rows)
  local opts = { kind = "belt", starts = { { tile = S } }, goal_tiles = { [G] = true }, endpoint = { [S] = true, [G] = true },
    allow_ug = true, ug_name = "underground-belt", ug_max = 5 }
  for k, v in pairs(extra or {}) do opts[k] = v end
  if opts.kind == "pipe" then opts.ug_name = "pipe-to-ground"; opts.ug_max = extra.ug_max or 10 end
  local path, stats = core.search(g, opts)
  local pl = path and core.placements(g, path, opts.kind)
  return pl, stats, g
end

local function count(pl, kind)
  local n = 0
  for _, p in ipairs(pl or {}) do if p.kind == kind then n = n + 1 end end
  return n
end

-- 1. straight
do
  local pl = route({ "S.....G" })
  check(pl and #pl == 7 and count(pl, "belt") == 7, "straight: 7 belts")
  check(pl and pl[1].d == 1 and pl[7].d == 1, "straight: all facing east")
end

-- 2. around a wall (undergrounds off)
do
  local pl, _, g = route({
    "..........",
    "S...#....G",
    "....#.....",
    "....#.....",
  }, { allow_ug = false })
  check(pl ~= nil, "wall: routed around without undergrounds")
  check(pl and core.validate_belts(g, pl, 5, "underground-belt") == nil, "wall: validator accepts")
end

-- 3. underground through a solid wall; the wall thickness limit follows the tier's reach
do
  local wall4 = { "S..####..G" }
  local pl = route(wall4)
  check(pl and count(pl, "ug") == 2, "underground: a 4-thick wall is tunnelled (1 pair)")
  local wall5 = { "S..#####..G" }
  check(route(wall5) == nil, "underground: a 5-thick wall is too far for max_distance 5")
  check(route(wall5, { ug_max = 7 }) ~= nil, "underground: fast belts (max 7) get through a 5-thick wall")
  check(route(wall4, { allow_ug = false }) == nil, "underground: disabled -> no route through the wall")
  if pl then
    local ent, ex = pl[3], pl[4]
    check(ent.ug_type == "input" and ex.ug_type == "output" and ent.d == 1 and ex.d == 1,
      "underground: entrance(input) then exit(output), both facing east")
  end
end

-- 4. crossing a foreign belt line: never feed into it, tunnel under it
do
  local pl = route({
    "....v....",
    "S...v...G",
    "....v....",
  }, { allow_ug = true })
  check(pl ~= nil and count(pl, "ug") == 2, "crossing: tunnels under a foreign belt line")
  local ok = true
  local g = grid({ "....v....", "S...v...G", "....v...." })
  for _, p in ipairs(pl or {}) do if g.belt[p.tile] or g.feed[p.tile] then ok = false end end
  check(ok, "crossing: no placement on or fed by the foreign belt")
end

-- 5. inserter / drill tiles are avoided
do
  local pl, _, g = route({ "S.xxx.G", "......." }, { allow_ug = false })
  local ok = pl ~= nil
  for _, p in ipairs(pl or {}) do if g.touch[p.tile] then ok = false end end
  check(ok, "touch: path avoids inserter/drill tiles")
end

-- 6. goal direction constraint
do
  local g, S, G = grid({ "S....", ".....", "....G" })
  local path = core.search(g, { kind = "belt", starts = { { tile = S } }, goal_tiles = { [G] = true },
    goal_dirs = { [G] = { [2] = true } }, endpoint = {}, allow_ug = false })
  local pl = path and core.placements(g, path, "belt")
  check(pl and pl[#pl].d == 2, "goal direction: last belt faces south as required")
end

-- 7. validator catches a belt feeding a non-successor
do
  local g = grid({ "......", "......" })
  local W = g.W
  -- east, east, south, west, north : the last belt points into the first
  local pl = {
    { kind = "belt", tile = 0, d = 1, state = 1 }, { kind = "belt", tile = 1, d = 1, state = 5 },
    { kind = "belt", tile = 2, d = 2, state = 10 }, { kind = "belt", tile = W + 2, d = 3, state = (W + 2) * 4 + 3 },
    { kind = "belt", tile = W + 1, d = 0, state = (W + 1) * 4 },
  }
  local bad = core.validate_belts(g, pl, 5, "underground-belt")
  check(bad ~= nil, "validator: a loop that feeds an earlier belt is rejected")
end

-- 8. pipes keep away from foreign pipes (or pass them underground)
do
  local pl, _, g = route({
    "..........",
    "..........",
    "S...p....G",
    "..........",
    "..........",
  }, { kind = "pipe", allow_ug = false })
  local ok = pl ~= nil
  for _, p in ipairs(pl or {}) do if g.fluid_src[p.tile] then ok = false end end
  check(ok, "pipes: never next to a foreign pipe")
  local plu = route({ "S.#######.G" }, { kind = "pipe", allow_ug = true, ug_max = 10 })
  check(plu and count(plu, "ptg") == 2, "pipes: pipe-to-ground pair through a 7-thick wall")
  if plu then
    local a, b
    for _, p in ipairs(plu) do if p.kind == "ptg" then if not a then a = p else b = p end end end
    check(a.d == 3 and b.d == 1, "pipes: entrance connects back (west), exit connects forward (east)")
  end
end

-- 8b. after a pipe-to-ground exit the pipe goes straight on (the exit only connects through its opening)
do
  local rows = {
    "S.#######...",
    "..#######...",
    "...........G",
  }
  local pl = route(rows, { kind = "pipe", allow_ug = true, ug_max = 10 })
  local ok = pl ~= nil
  for idx, p in ipairs(pl or {}) do
    if p.kind == "ptg" and pl[idx + 1] and pl[idx - 1] and pl[idx - 1].kind == "ptg" then
      -- p is an exit (its entrance precedes it): the next placement must be the tile in front of its opening
      local want = core.neighbour(grid(rows), p.tile, p.d)
      if pl[idx + 1].tile ~= want then ok = false end
    end
  end
  check(ok, "pipes: the tile after a pipe-to-ground exit is straight ahead of its opening")
  if pl then check(pl[#pl].kind == "pipe", "pipes: a route never ends on a pipe-to-ground exit") end
end

-- 8c. (#15) joining a network of the same fluid: start or goal may sit next to it
do
  local pl = route({ "wS.....G" }, { kind = "pipe", allow_ug = false, fluid = "water" })
  check(pl ~= nil and #pl == 7, "pipes: start next to a water pipe routes when the route carries water")
  local none, st = route({ "wS.....G" }, { kind = "pipe", allow_ug = false })
  check(none == nil and st.expansions == 0, "pipes: without a known fluid the start next to a pipe stays refused")
  local plg = route({ "S.....Gw" }, { kind = "pipe", allow_ug = false, fluid = "water" })
  check(plg ~= nil and #plg == 7, "pipes: goal next to a water pipe routes when the route carries water")
  local pls = route({ "S.....G", "wwwwwww" }, { kind = "pipe", allow_ug = false, fluid = "water" })
  check(pls ~= nil and #pls == 7, "pipes: may run alongside its own fluid's network")
end

-- 8d. (#15) a foreign line across the way is passed underground, never touched
do
  local rows = {
    "....c....",
    "....c....",
    "S...c...G",
    "....c....",
    "....c....",
  }
  local pl, st, g = route(rows, { kind = "pipe", allow_ug = true, fluid = "water" })
  check(pl ~= nil and count(pl, "ptg") == 2, "pipes: a crude line across a water route is passed with a pipe-to-ground pair")
  local ok = pl ~= nil
  for _, p in ipairs(pl or {}) do
    local src = g.fluid_src[p.tile]
    if src then
      for k, s in ipairs(src) do
        -- a pipe-to-ground only connects through its opening (p.d)
        local connects = p.kind == "pipe" or s == core.neighbour(g, p.tile, p.d)
        if connects and g.fluid_src_fluid[p.tile][k] ~= "water" then ok = false end
      end
    end
  end
  check(ok, "pipes: no placement connects to the crude line")
  local none, st2 = route(rows, { kind = "pipe", allow_ug = false, fluid = "water" })
  check(none == nil and next(st2.fluid_refused or {}) ~= nil, "pipes: without undergrounds there is no way, and the refusal names the foreign line")
end

-- 8e. (#15) a start between two fluids, or next to an empty line, is refused
do
  local pl, st = route({ "wSc....G" }, { kind = "pipe", allow_ug = true, fluid = "water" })
  check(pl == nil and st.expansions == 0, "pipes: a start touching water and crude would mix them: refused")
  check(st.fluid_refused and next(st.fluid_refused) ~= nil, "pipes: the refused start is reported as a fluid conflict")
  local pl2 = route({ "pS.....G" }, { kind = "pipe", allow_ug = true, fluid = "water" })
  check(pl2 == nil, "pipes: an empty neighbour line counts as unknown fluid: refused")
end

-- 8f. (#15) the pipe validator: a route never puts two pieces on one tile, and
-- no own pipe-to-ground sits inside one of its own underground spans
do
  local g = grid({ "............" })
  local pl = {
    { kind = "pipe", tile = 5, d = 0, state = 20 },
    { kind = "ptg", tile = 4, d = 1, state = 9001 }, { kind = "ptg", tile = 2, d = 3, state = 9001 },
    { kind = "pipe", tile = 1, d = 0, state = 4 },
    { kind = "ptg", tile = 2, d = 3, state = 9002 }, { kind = "ptg", tile = 9, d = 1, state = 9002 },
  }
  local bad, why = core.validate_pipes(g, pl, 10)
  check(bad == 9002 and why and why:find("tile"), "pipe validator: a tile used twice bans the later state")
  local pl2 = {
    { kind = "ptg", tile = 0, d = 3, state = 7001 }, { kind = "ptg", tile = 6, d = 1, state = 7001 },
    { kind = "pipe", tile = 7, d = 0, state = 28 },
    { kind = "ptg", tile = 3, d = 0, state = 7002 }, { kind = "ptg", tile = 15, d = 2, state = 7002 },
  }
  local bad2 = core.validate_pipes(g, pl2, 10)
  check(bad2 == 7001, "pipe validator: an own pipe-to-ground inside an underground span bans that span")
  local ok = route({ "S.#######.G" }, { kind = "pipe", allow_ug = true, ug_max = 10 })
  check(ok and core.validate_pipes(g, ok, 10) == nil, "pipe validator: a clean route passes")
end

-- 9. trees cost extra but are usable (soft)
do
  local pl = route({ "S.TTT.G", "#######" }, { allow_ug = false })
  check(pl ~= nil and #pl == 7, "soft: goes through trees when that's the only way")
end

-- 11. (#16) foreign belts are never overbuilt, never fed into, never feed the route
do
  local none, st = route({ "S...v...G" }, { allow_ug = false })
  check(none == nil and st.belt_refused and next(st.belt_refused) ~= nil,
    "foreign belt: no way without undergrounds, and the refusal counts the belt tiles")
  -- a goal with free direction does not point its last belt into a foreign belt (that would side-load it)
  local pl, _, g = route({ "S...Gv", "......" }, { allow_ug = false })
  local last = pl and pl[#pl]
  local out = last and core.neighbour(g, last.tile, last.d)
  check(last ~= nil and not g.belt[out], "goal: the last belt does not output into a foreign belt")
  -- a required goal direction into a foreign belt is kept (an explicit join)
  local g2, S2, G2 = grid({ "S...Gv" })
  local p2 = core.search(g2, { kind = "belt", starts = { { tile = S2 } }, goal_tiles = { [G2] = true },
    goal_dirs = { [G2] = { [1] = true } }, endpoint = { [S2] = true, [G2] = true }, allow_ug = false })
  check(p2 ~= nil, "goal: an explicit direction into a belt is honoured")
  -- a foreign belt that outputs into the start tile would pour its items into the route
  local fed, st2 = route({ ">S....G" }, { allow_ug = false })
  check(fed == nil and st2.feed_refused and next(st2.feed_refused) ~= nil,
    "start fed by a foreign belt: refused unless the route continues that belt")
  local g3, S3 = grid({ ">S....G" })
  local ok = route({ ">S....G" }, { allow_ug = false, feed_ok = { [S3] = true } })
  check(ok ~= nil, "start fed by the belt it continues (feed_ok): routed")
  local gfed = route({ "S....G<" }, { allow_ug = false })
  check(gfed == nil, "goal fed by a foreign belt: refused (it would side-load into the route)")
end

-- 12. (#16) undergrounds pass under foreign belts but never pair with a foreign underground
do
  -- a same-tier underground on the same axis just behind the entrance could pair with our exit
  local bad, st = route({ "hS.###.G" })
  check(bad == nil and st.ug_refused and st.ug_refused > 0,
    "underground: a same-axis foreign underground near the span is refused")
  -- one on the crossing axis cannot pair with ours
  local okp = route({ "kS.###.G" })
  check(okp ~= nil and count(okp, "ug") == 2, "underground: a crossing-axis foreign underground does not block")
  -- unknown direction stays conservative
  check(route({ "uS.###.G" }) == nil, "underground: a foreign underground of unknown direction is refused")
  -- a same-axis one ahead of the exit, in the same column
  check(route({ "S.###..h", "######G#" }) == nil,
    "underground: a same-axis foreign underground just past the exit is refused")
  check(route({ "S.###..k", "######G#" }) ~= nil, "underground: the same spot on the crossing axis is fine")
  -- validator: a crossing-axis underground ahead of the entrance is not a pairing conflict
  local g = grid({ "..k...." })
  local pl = {
    { kind = "ug", tile = 0, d = 1, ug_type = "input", state = 1 },
    { kind = "ug", tile = 4, d = 1, ug_type = "output", state = 2 },
  }
  check(core.validate_belts(g, pl, 5, "underground-belt") == nil,
    "validator: a crossing-axis underground inside the span is no wrong pairing")
  local gh = grid({ "..h...." })
  check(core.validate_belts(gh, pl, 5, "underground-belt") ~= nil,
    "validator: a same-axis underground inside the span pairs wrongly")
end

-- 10. performance: 150x150, 25% blocked, corner to corner
do
  math.randomseed(7)
  local rows = {}
  for y = 1, 150 do
    local r = {}
    for x = 1, 150 do r[x] = (math.random() < 0.25) and "#" or "." end
    rows[y] = table.concat(r)
  end
  rows[1] = "S" .. rows[1]:sub(2)
  rows[150] = rows[150]:sub(1, 149) .. "G"
  local t = os.clock()
  local pl, stats = route(rows)
  local dt = os.clock() - t
  print(string.format("     150x150 random: %s, %d expansions, %.0f ms", pl and (#pl .. " placements") or "no path",
    stats.expansions, dt * 1000))
  check(pl ~= nil and dt < 2.0, "performance: finds a route on a 150x150 grid in < 2 s")
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
