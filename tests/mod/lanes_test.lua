-- Offline tests for scripts/lanes.lua (predict_lane): which lane an inserter,
-- a drill or a side-loading belt fills. Every case runs in all four belt
-- directions; the expected lanes are the ones measured in a 2.1 game (left /
-- right relative to travel do not change when the whole layout is rotated).
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

local function proto(name, type, w, h, extra)
  local p = { name = name, type = type, tile_width = w, tile_height = h }
  for k, v in pairs(extra or {}) do p[k] = v end
  return p
end
local P = {
  ["transport-belt"] = proto("transport-belt", "transport-belt", 1, 1),
  ["underground-belt"] = proto("underground-belt", "underground-belt", 1, 1),
  splitter = proto("splitter", "splitter", 2, 1),
  ["burner-inserter"] = proto("burner-inserter", "inserter", 1, 1, { inserter_drop_position = { 0, 1.2 } }),
  ["long-handed-inserter"] = proto("long-handed-inserter", "inserter", 1, 1, { inserter_drop_position = { 0, 2.2 } }),
  ["burner-mining-drill"] = proto("burner-mining-drill", "mining-drill", 2, 2, { vector_to_place_result = { -0.35, -1.3 } }),
  ["electric-mining-drill"] = proto("electric-mining-drill", "mining-drill", 3, 3, { vector_to_place_result = { 0, -1.85 } }),
  ["steel-chest"] = proto("steel-chest", "container", 1, 1),
}
local items = {}
for n, p in pairs(P) do items[n] = { name = n, place_result = p } end
_G.prototypes = { item = items, entity = P }

-- real entities on the ground (for the cases that read the map)
local ground = {}
local surface = {
  find_entities_filtered = function(f)
    local out = {}
    local a = f.area
    local types
    if f.type then
      types = {}
      for _, t in ipairs(type(f.type) == "table" and f.type or { f.type }) do types[t] = true end
    end
    for _, e in ipairs(ground) do
      local x, y = e.position.x, e.position.y
      local inside
      if types then -- an area search
        inside = x >= a[1][1] and x <= a[2][1] and y >= a[1][2] and y <= a[2][2]
      else -- a tile lookup
        inside = math.floor(x) == math.floor(a[1][1]) and math.floor(y) == math.floor(a[1][2])
      end
      if inside and (not types or types[e.type]) then out[#out + 1] = e end
    end
    return out
  end,
}
local char = { valid = true, surface = surface, force = {}, position = { x = 0, y = 0 } }
package.loaded["scripts.companion"] = { require_companion = function() return char end, get = function() return char end }
-- perception: entities flagged `hidden` stand where the force cannot perceive
-- them (unknown ground, or a foreign force out of sight)
package.loaded["scripts.vision"] = { require_known = function() end, is_known = function() return true end,
  filter_perceivable = function(es)
    local out = {}
    for _, e in ipairs(es) do if not e.hidden then out[#out + 1] = e end end
    return out
  end }

local lanes = require("scripts.lanes")

-- layouts are written for a belt moving EAST along y = 0 (tile centres at
-- .5); rot turns them so the belt moves in direction d
local function rot(dx, dy, k) for _ = 1, k do dx, dy = -dy, dx end return dx, dy end
local function frame(d)
  local k = math.floor((d - 4) / 4) % 4
  local O = { x = 100.5, y = 100.5 }
  local steps = {}
  local F = {}
  function F.pos(dx, dy) local a, b = rot(dx, dy, k) return { x = O.x + a, y = O.y + b } end
  function F.add(item, dx, dy, dir, ug)
    steps[#steps + 1] = { item = item, position = F.pos(dx, dy), direction = (dir + 4 * k) % 16, underground_type = ug }
  end
  function F.belts(x1, x2) for x = x1, x2 do F.add("transport-belt", x, 0, 4) end end
  function F.run(dx, dy) return lanes.predict({ position = F.pos(dx, dy), planned = steps }) end
  function F.dry() return lanes.predict({ planned = steps }) end
  F.steps = steps
  return F
end

local function first(r) return r.results and r.results[1] or {} end

local function each_dir(what, build, test)
  for _, d in ipairs({ 0, 4, 8, 12 }) do
    local F = frame(d)
    local ok, r = pcall(function() return build(F) end)
    if not ok then check(false, what .. " d=" .. d .. " (error: " .. tostring(r) .. ")")
    else check(test(r, d), what .. " d=" .. d) end
  end
end

-- inserters (direction = the side they pick up from; facing north = picks north, drops south)
each_dir("inserter from the left side fills the far (right) lane", function(F)
  F.belts(-2, 3) F.add("burner-inserter", 0, -1, 0) return F.run(0, -1)
end, function(r) local x = first(r) return x.lane == "right" and x.text:find("far lane", 1, true) ~= nil end)

each_dir("inserter from the right side fills the far (left) lane", function(F)
  F.belts(-2, 3) F.add("burner-inserter", 0, 1, 8) return F.run(0, 1)
end, function(r) return first(r).lane == "left" end)

each_dir("long-handed inserter from the left side fills the far lane", function(F)
  F.belts(-2, 3) F.add("long-handed-inserter", 0, -2, 0) return F.run(0, -2)
end, function(r) return first(r).lane == "right" end)

each_dir("inserter dropping along the belt from behind fills the right lane", function(F)
  F.belts(0, 3) F.add("burner-inserter", -1, 0, 12) return F.run(-1, 0)
end, function(r) local x = first(r) return x.lane == "right" and x.text:find("in line", 1, true) ~= nil end)

each_dir("inserter dropping against the belt from in front fills the right lane", function(F)
  F.belts(-3, 0) F.add("burner-inserter", 1, 0, 4) return F.run(1, 0)
end, function(r) return first(r).lane == "right" end)

each_dir("inserter onto a curve fills the inner lane", function(F)
  F.add("transport-belt", 0, 1, 0) F.belts(0, 3) F.add("burner-inserter", 0, -1, 0) return F.run(0, -1)
end, function(r) local x = first(r) return x.lane == "right" and x.text:find("curve", 1, true) ~= nil end)

-- mining drills: the drop point is short of the belt's centre -> near lane
each_dir("burner drill on the left side fills the near (left) lane", function(F)
  F.belts(-2, 3) F.add("burner-mining-drill", 0, -1.5, 8) return F.run(0, -1.5)
end, function(r) local x = first(r) return x.lane == "left" and x.text:find("near lane", 1, true) ~= nil end)

each_dir("electric drill on the right side fills the near (right) lane", function(F)
  F.belts(-2, 3) F.add("electric-mining-drill", 0, 2, 0) return F.run(0, 2)
end, function(r) return first(r).lane == "right" end)

each_dir("electric drill on the left side fills the near (left) lane", function(F)
  F.belts(-2, 3) F.add("electric-mining-drill", 0, -2, 8) return F.run(0, -2)
end, function(r) return first(r).lane == "left" end)

each_dir("drill outputting along the belt from behind fills the right lane", function(F)
  F.belts(0, 3) F.add("electric-mining-drill", -2, 0, 4) return F.run(-2, 0)
end, function(r) return first(r).lane == "right" end)

each_dir("drill beside the belt line (output not on a belt) is reported, not guessed", function(F)
  F.belts(-2, 3) F.add("electric-mining-drill", 0, -2, 4) return F.run(0, -2)
end, function(r) return #r.results == 0 and (r.notes[1] or ""):find("not a belt", 1, true) ~= nil end)

-- side-loading: A comes from the left side (north of an east-moving belt) moving toward the belt
each_dir("side-load onto a fed straight belt: both lanes onto the near lane", function(F)
  F.belts(-2, 3) F.add("transport-belt", 0, -1, 8) return F.run(0, -1)
end, function(r) local x = first(r) return x.how == "side-load" and x.left == "left" and x.right == "left" end)

each_dir("side-load from the right side lands on the right lane", function(F)
  F.belts(-2, 3) F.add("transport-belt", 0, 1, 0) return F.run(0, 1)
end, function(r) local x = first(r) return x.how == "side-load" and x.left == "right" and x.right == "right" end)

each_dir("only input from a side: the belt curves, lanes keep their side", function(F)
  F.belts(0, 3) F.add("transport-belt", 0, -1, 8) return F.run(0, -1)
end, function(r) local x = first(r) return x.how == "curve" and x.left == "left" and x.right == "right" end)

each_dir("inputs from both sides and none behind: both side-load", function(F)
  F.belts(0, 3) F.add("transport-belt", 0, -1, 8) F.add("transport-belt", 0, 1, 0) return F.run(0, -1)
end, function(r) local x = first(r) return x.how == "side-load" and x.left == "left" end)

each_dir("side-load into an underground entrance: only the lane on the open back half gets in", function(F)
  F.add("underground-belt", 0, 0, 4, "input") F.add("underground-belt", 3, 0, 4, "output")
  F.add("transport-belt", 0, -1, 8) return F.run(0, -1)
end, function(r) local x = first(r) return x.how == "underground" and x.right == "left" and x.left == false end)

each_dir("side-load into an underground exit: only the lane on the open front half gets in", function(F)
  F.add("underground-belt", -3, 0, 4, "input") F.add("underground-belt", 0, 0, 4, "output")
  F.add("transport-belt", 0, -1, 8) return F.run(0, -1)
end, function(r) local x = first(r) return x.how == "underground" and x.left == "left" and x.right == false end)

each_dir("belt into a splitter from behind keeps both lanes", function(F)
  F.add("transport-belt", -1, 0, 4) F.add("splitter", 0, 0.5, 4) return F.run(-1, 0)
end, function(r) local x = first(r) return x.how == "straight" and x.left == "left" and x.right == "right" end)

each_dir("belt into the side of a splitter is not connected", function(F)
  F.add("splitter", 0, 0.5, 4) F.add("transport-belt", 0, -1, 8) return F.run(0, -1)
end, function(r) local x = first(r) return x.how == "blocked" and x.text:find("only from behind", 1, true) ~= nil end)

each_dir("belt from behind into an underground entrance keeps both lanes", function(F)
  F.add("transport-belt", -1, 0, 4) F.add("underground-belt", 0, 0, 4, "input") return F.run(-1, 0)
end, function(r) local x = first(r) return x.how == "straight" and x.right == "right" end)

-- a belt tile lists what fills it
each_dir("a belt's feeders are listed with their lanes", function(F)
  F.belts(-2, 3) F.add("burner-inserter", 0, -1, 0) F.add("transport-belt", 1, 1, 0) return F.run(0, 0)
end, function(r)
  local ins, side
  for _, x in ipairs(r.results) do
    if x.feeds_here and x.kind == "inserter" then ins = x end
    if x.feeds_here and x.how == "side-load" then side = x end
  end
  return ins and ins.lane == "right" and side == nil
end)

each_dir("a side-loading belt is listed among a belt's feeders", function(F)
  F.belts(-2, 3) F.add("transport-belt", 1, 1, 0) return F.run(1, 0)
end, function(r)
  for _, x in ipairs(r.results) do if x.feeds_here and x.how == "side-load" and x.left == "right" then return true end end
  return false
end)

-- the dry run: every planned dropper and lane-changing hand-over, no straight runs
each_dir("dry run lists planned inserters, drills and side-loads", function(F)
  F.belts(-2, 3) F.add("burner-inserter", 0, -1, 0) F.add("electric-mining-drill", 2, 2, 0)
  F.add("transport-belt", -1, -1, 8) return F.dry()
end, function(r)
  local kinds = {}
  for _, x in ipairs(r.results) do kinds[x.how or x.kind] = (kinds[x.how or x.kind] or 0) + 1 end
  return #r.results == 3 and kinds.inserter == 1 and kinds["mining-drill"] == 1 and kinds["side-load"] == 1
end)

-- a later step on the same tile replaces an earlier one (as on the ground)
each_dir("a planned inserter replaced by a later step is no feeder", function(F)
  F.belts(-2, 3) F.add("burner-inserter", 0, -1, 0) F.add("steel-chest", 0, -1, 0) return F.run(0, 0)
end, function(r)
  for _, x in ipairs(r.results) do if x.kind == "inserter" then return false end end
  return true
end)

each_dir("the dry run leaves replaced steps out and says so", function(F)
  F.belts(-2, 3) F.add("burner-inserter", 0, -1, 0) F.add("steel-chest", 0, -1, 0)
  F.add("burner-inserter", 1, -1, 0) return F.dry()
end, function(r)
  local note = table.concat(r.notes, " | ")
  return #r.results == 1 and note:find("step 7", 1, true) ~= nil and note:find("step 8", 1, true) ~= nil
end)

-- more answers than fit: the reply says how many were left out
each_dir("results past the limit are counted as omitted", function(F)
  F.belts(0, 69)
  for x = 0, 69 do F.add("burner-inserter", x, -1, 0) end
  return F.dry()
end, function(r) return #r.results == 60 and r.omitted == 10 end)

-- real entities: the drop point comes from the entity, the belt from the map
do
  local belt = { valid = true, name = "transport-belt", type = "transport-belt", direction = 4, position = { x = 10.5, y = 10.5 } }
  local back = { valid = true, name = "transport-belt", type = "transport-belt", direction = 4, position = { x = 9.5, y = 10.5 } }
  local ins = { valid = true, name = "inserter", type = "inserter", direction = 8, position = { x = 10.5, y = 11.5 },
    drop_position = { x = 10.5, y = 10.3 } }
  ground = { belt, back, ins }
  local r = lanes.predict({ position = { x = 10.5, y = 11.5 } })
  check(first(r).lane == "left" and first(r).side == "left lane (north side)",
    "real inserter south of an east belt fills the left (north) lane")
  r = lanes.predict({ position = { x = 10.5, y = 10.5 } })
  local found
  for _, x in ipairs(r.results) do if x.feeds_here and x.lane == "left" then found = true end end
  check(found, "real belt lists the real inserter feeding its north lane")
  -- a planned belt over the ground: the planned side-load makes the real belt a target
  r = lanes.predict({ position = { x = 10.5, y = 9.5 }, planned = { { item = "transport-belt", position = { x = 10.5, y = 9.5 }, direction = 8 } } })
  check(first(r).how == "side-load" and first(r).left == "left", "planned belt side-loading onto a real belt")
  ground = {}
end

-- real entities the force cannot perceive are neither feeders nor targets
do
  local belt = { valid = true, name = "transport-belt", type = "transport-belt", direction = 4, position = { x = 20.5, y = 20.5 } }
  local back = { valid = true, name = "transport-belt", type = "transport-belt", direction = 4, position = { x = 19.5, y = 20.5 } }
  local ins = { valid = true, name = "inserter", type = "inserter", direction = 8, position = { x = 20.5, y = 21.5 },
    drop_position = { x = 20.5, y = 20.3 }, hidden = true }
  ground = { belt, back, ins }
  local r = lanes.predict({ position = { x = 20.5, y = 20.5 } })
  local found
  for _, x in ipairs(r.results) do if x.feeds_here and x.kind == "inserter" then found = true end end
  check(not found, "an imperceptible real inserter is not listed as a feeder")
  belt.hidden, ins.hidden = true, nil
  local ok, err = pcall(lanes.predict, { position = { x = 20.5, y = 20.5 } })
  check(not ok and tostring(err):find("nothing to predict", 1, true) ~= nil, "an imperceptible real belt is not read")
  ground = {}
end

local ok, err = pcall(lanes.predict, { position = { x = 500.5, y = 500.5 } })
check(not ok and tostring(err):find("nothing to predict", 1, true) ~= nil, "empty tile: a clear error")

os.exit(failures == 0 and 0 or 1)
