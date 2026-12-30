-- Offline tests for scripts/slices.lua (queries spread over game ticks) and
-- its rpc.lua side: async = true, pending_scan, scan_result.
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

_G.storage = { rpc_outbox = { next_id = 1, by_id = {} } }
_G.game = { tick = 1 }
_G.settings = { global = { ["factorio-mcp-scan-budget"] = { value = 1000 } } }

-- a deep copy after every tick stands for save/load and for a client that
-- joins: whatever a job needs must be in storage, and be plain data
local function saved(v, seen)
  if type(v) == "function" then error("a function in storage") end
  if type(v) ~= "table" then return v end
  if v._entity then return v end -- game objects survive a save
  seen = seen or {}
  if seen[v] then return seen[v] end
  if getmetatable(v) then error("a metatable in storage") end
  local out = {}
  seen[v] = out
  for k, x in pairs(v) do
    if type(k) == "table" then error("a table key in storage") end
    out[k] = saved(x, seen)
  end
  return out
end

-- world: entities with a size, found when their box touches the area
local world = {}
local function add(x, y, half, kind)
  world[#world + 1] = { _entity = true, valid = true, position = { x = x, y = y }, half = half or 0.5, type = kind or "a",
    id = #world + 1 }
end
local queries = 0
local surface = { _entity = true, valid = true, index = 1 }
function surface.find_entities_filtered(f)
  queries = queries + 1
  local out = {}
  for _, e in ipairs(world) do
    local p, ok = e.position, e.valid and (f.type == nil or e.type == f.type)
    if ok and f.area then
      local a, b = f.area[1], f.area[2]
      ok = p.x + e.half > a[1] and p.x - e.half < b[1] and p.y + e.half > a[2] and p.y - e.half < b[2]
    elseif ok and f.position then
      ok = (p.x - f.position.x) ^ 2 + (p.y - f.position.y) ^ 2 <= f.radius * f.radius
    end
    if ok then out[#out + 1] = e end
    if f.limit and #out >= f.limit then break end
  end
  return out
end
function surface.count_entities_filtered(f) return #surface.find_entities_filtered(f) end
local chunks = {}
for cx = -6, 6 do for cy = -6, 6 do chunks[#chunks + 1] = { x = cx, y = cy } end end
function surface.get_chunks()
  local n = 0
  return function() n = n + 1 return chunks[n] end
end

local slices = require("scripts.slices")

-- runs fn in slices of `budget` us with storage saved and loaded in between
local function sliced(budget, fn)
  local mem, runs, worst = {}, 0, 0
  while true do
    runs = runs + 1
    local status, result, spent = slices.run(mem, budget, fn)
    worst = math.max(worst, spent)
    if status ~= "yield" then return status, result, runs, worst end
    mem = saved(mem)
    storage = saved(storage)
    if runs > 10000 then error("never finishes") end
  end
end

-- ------------------------------------------------------------------ loops
do
  local function sum(job)
    local acc = job:state("acc", function() return { n = 0, order = {} } end)
    local list = job:once("list", 10, function() acc.made = (acc.made or 0) + 1 return { 5, 6, 7 } end)
    job:range("r", 1, 100, 10, function(i) acc.n = acc.n + i end)
    job:each("e", 60, function() return list end, function(v, i) acc.order[#acc.order + 1] = v * 10 + i end)
    local nothing = job:once("nil", 1, function() acc.nils = (acc.nils or 0) + 1 return nil end)
    job:range("r2", 1, 20, 100, function() end)
    return { n = acc.n, made = acc.made, order = table.concat(acc.order, ","), nothing = nothing, nils = acc.nils }
  end
  local status, r, runs, worst = sliced(200, sum)
  check(status == "ok" and r.n == 5050, "range: every index exactly once over many slices")
  check(r.made == 1 and r.nils == 1, "once: runs once, also when its result is nil")
  check(r.order == "51,62,73", "each: every item once, in order")
  check(runs > 5 and worst <= 200 + 160, "the budget is kept (" .. runs .. " runs, worst " .. worst .. " us)")
  local whole = sum(slices.job())
  check(whole.n == 5050, "without a job the same code runs to the end at once")
  status, r = sliced(100, function(job) job:range("x", 1, 50, 10, function(i) if i == 40 then error("boom") end end) end)
  check(status == "error" and tostring(r):find("boom"), "an error ends the job as an error")
end

-- ------------------------------------------------------------------ sweep
do
  -- on chunk borders, across them, and close together
  for i = -5, 5 do
    for j = -5, 5 do
      add(i * 32, j * 32, 1.5)
      add(i * 17.3 + 0.5, j * 13.7 + 0.5, 1.5)
    end
  end
  add(100, 0, 0.5, "b")
  local function collect(spec, budget)
    local function fn(job)
      local acc = job:state("acc", function() return { seen = {}, n = 0 } end)
      spec.surface, spec.filter = surface, spec.filter or { type = "a" }
      spec.visit = function(e) acc.seen[e.id] = (acc.seen[e.id] or 0) + 1 acc.n = acc.n + 1 end
      job:sweep("s", spec)
      return acc
    end
    local _, r, runs = sliced(budget or 100, fn)
    return r, runs
  end
  local r, runs = collect({})
  local once = true
  for _, e in ipairs(world) do if e.type == "a" and r.seen[e.id] ~= 1 then once = false end end
  check(r.n == 242 and once and runs > 3, "sweep: the whole surface, every entity exactly once (" .. r.n .. " in " .. runs .. ")")

  -- the same set a single query over the box finds, borders included
  for _, box in ipairs({ { -20, -20, 45, 33 }, { 0, 0, 32, 32 }, { -150, -150, 150, 150 }, { 5, 5, 6, 6 } }) do
    local want = surface.find_entities_filtered({ type = "a", area = { { box[1], box[2] }, { box[3], box[4] } } })
    r = collect({ box = box })
    local same = r.n == #want
    for _, e in ipairs(want) do if r.seen[e.id] ~= 1 then same = false end end
    check(same, string.format("sweep: box (%d, %d)-(%d, %d) finds what one query finds (%d)", box[1], box[2], box[3], box[4], #want))
  end

  local want = surface.find_entities_filtered({ type = "a", position = { x = 3, y = 4 }, radius = 70 })
  r = collect(slices.circle({ x = 3, y = 4 }, 70, {}))
  check(r.n == #want, "circle: the same entities as a {position, radius} query")
  r = collect({ chunk_ok = function(cx) return cx >= 0 end })
  local n = 0
  for _, e in ipairs(world) do if e.type == "a" and e.position.x >= 0 then n = n + 1 end end
  check(r.n == n, "chunk_ok: chunks in the fog are left out")

  -- an entity destroyed between two slices is skipped
  local killed
  local _, left = sliced(60, function(job)
    local acc = job:state("acc", function() return { n = 0 } end)
    if acc.n > 20 and not killed then killed = true for _, e in ipairs(world) do e.valid = false end end
    job:sweep("s", { surface = surface, filter = {}, visit = function() acc.n = acc.n + 1 end })
    return acc
  end)
  check(killed and left.n < 60, "sweep: entities that are gone by now are not visited")
  for _, e in ipairs(world) do e.valid = true end

  -- the empty part of a map costs one look per cell, not one per chunk
  queries = 0
  collect({ filter = { type = "b" } }, 1e9)
  check(queries < 60, "sweep: empty ground is skipped in large cells (" .. queries .. " queries)")
  slices.on_chunk_generated({ surface = surface, position = { x = 20, y = 0 } })
  add(20 * 32 + 5, 5, 0.5, "b")
  check(collect({ filter = { type = "b" } }).n == 2, "a chunk generated later is found too")

  local e, d = slices.nearest(slices.job(), surface, { x = 90, y = 0 }, 200, { type = "b" })
  check(e and e.position.x == 100 and d == 10, "nearest: the closest one and its distance")
  check(slices.nearest(slices.job(), surface, { x = 0, y = 0 }, 50, { type = "b" }) == nil, "nearest: nil beyond the radius")
end

-- -------------------------------------------------------------------- rpc
local ctx, captured_table
_G.rcon = { print = function() end }
_G.helpers = { json_to_table = function(t) return t end }
_G.helpers.table_to_json = function(t) captured_table = t return "{}" end
package.loaded["scripts.companion"] = {
  touch = function(_, session) if session ~= "s1" then error("this MCP session does not hold character") end end,
  set_context = function(n) ctx = n end,
}
local digests = 0
package.loaded["scripts.alerts"] = { line = function() digests = digests + 1 return "ALERTS: x" end }
package.loaded["scripts.pending"] = { before = function() end, after = function() end, failed = function() end }
local rpc = require("scripts.rpc")
rpc.register_sliced("count", function(p, job)
  job = slices.job(job)
  if ctx ~= p.companion then error("context " .. tostring(ctx)) end
  local acc = job:state("acc", function() return { n = 0 } end)
  job:range("r", 1, tonumber(p.n), 100, function() acc.n = acc.n + 1 end)
  if p.fail then error("kaput") end
  return { n = acc.n, who = p.companion }
end)
local function call(method, p)
  p.companion, p.session = p.companion or "ann", p.session or "s1"
  captured_table = nil
  rpc.dispatch(method, p)
  return captured_table
end
local function tick()
  game.tick = game.tick + 1
  slices.on_tick()
  storage = saved(storage)
end

local r = call("count", { n = 5 })
check(r.ok and r.data.n == 5 and r.alerts, "rpc: a plain call answers at once, as before")
r = call("count", { n = 5000 })
check(r.ok and r.data.n == 5000, "rpc: a caller without async gets the whole answer, however long")
tick()
r = call("count", { n = 5, async = true })
check(r.ok and r.data.n == 5, "rpc: an async query that fits the tick answers at once")
tick()
digests = 0
r = call("count", { n = 100, async = true })
local id = r.data.pending_scan
check(r.ok and id and digests == 0 and not r.alerts, "rpc: a longer one is pending, and consumes no ALERTS")
tick()
r = call("scan_result", { id = id })
check(r.ok and r.data.pending_scan == id, "scan_result: not ready yet")
check(not call("scan_result", { id = id, companion = "bob" }).ok, "scan_result: another character can't read it")
local r2 = call("count", { n = 30, async = true, companion = "bob" })
local ticks = 0
for _ = 1, 40 do tick() ticks = ticks + 1 if storage.slices.by_id[id].status then break end end
check(ticks > 5, "a long scan takes several ticks (" .. ticks .. ")")
r = call("scan_result", { id = id })
check(r.ok and r.data.n == 100 and r.data.who == "ann" and r.alerts, "scan_result: the whole answer, with the ALERTS")
check(call("scan_result", { id = id }).data.n == 100, "scan_result: a lost reply can be asked for again")
r = call("scan_result", { id = r2.data.pending_scan, companion = "bob" })
check(r.ok and r.data.n == 30, "a second character's scan ran alongside")
check(#storage.slices.active == 0, "finished scans leave the queue")

r = call("count", { n = 100, async = true, fail = true })
for _ = 1, 30 do tick() end
r = call("scan_result", { id = r.data.pending_scan })
check(not r.ok and r.error:find("kaput"), "an error of the scan is the answer's error")

-- a paused game: no tick goes on with the scan, asking does
r = call("count", { n = 700, async = true })
id = r.data.pending_scan
local asked = 0
repeat r = call("scan_result", { id = id }) asked = asked + 1 until r.data.n or asked > 20
check(r.data.n == 700 and asked > 1, "while the game is paused the scan goes on when it is asked for (" .. asked .. ")")

game.tick = 600 * 20
game.tick = game.tick + 600 * 7
slices.on_tick()
check(not call("scan_result", { id = id }).ok, "an old answer is dropped")
r = call("count", { n = 100, async = true })
slices.reset()
r = call("scan_result", { id = r.data.pending_scan })
check(not r.ok and r.error:find("unknown scan"), "after a mod update the server is told to ask again")

if failures > 0 then
  print("\n" .. failures .. " FAILURES")
  os.exit(1)
end
print("\nall slices checks passed")
os.exit(0)
