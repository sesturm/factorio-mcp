-- Sliced queries: a scan does a little work per tick instead of everything
-- in one. A Lua command runs inside a single game tick on the server AND on
-- every client, so a query that reads 20,000 entities in one go freezes the
-- game for everyone who watches.
--
-- A sliced handler is ordinary linear code that takes a job as its second
-- argument and does its heavy loops through it:
--
--   function M.map_warnings(params, job)
--     job = slices.job(job)                  -- nil = run to the end right now
--     local view = job:view(c)               -- surface/force/position at the start
--     local acc = job:state("acc", function() return { n = 0 } end)
--     job:sweep("own", { ... visit = function(e, p) acc.n = acc.n + 1 end })
--     return { n = acc.n }
--   end
--
-- When the tick's budget is used up the job raises a private sentinel; the
-- scheduler catches it and calls the handler again next tick. Everything the
-- job has finished is skipped then, and a loop goes on where it stopped. So:
--   * whatever must survive a tick lives in job:state / job:once, never in a
--     plain local (locals are rebuilt on every run);
--   * never call job:* loops inside a pcall (it would swallow the sentinel).
-- (Factorio has no coroutines, and a function can't be saved anyway.)
--
-- All progress is in `storage`: jobs survive save/load, and a client that
-- joins halfway through a scan gets the same state as everybody else.
--
-- Costs are estimates in microseconds, not measurements: a mod can't read the
-- clock (the result would differ between the machines of a multiplayer game).
local M = {}

M.CHUNK = 32
M.CELL = 4                 -- chunks per side of the coarse cells that find occupied ground
M.DONE_TTL_TICKS = 60 * 60 -- an answer nobody collects is dropped after this
M.MAX_ACTIVE = 128
M.CHECK_EVERY = 16         -- loop items between two looks at the budget
M.MIN_SLICE = 200          -- a job's share of a tick is at least this (us)
local DEFAULT_BUDGET = 3000

local YIELD = {} -- the sentinel; compared by identity, never leaves this file

local floor, huge = math.floor, math.huge

-- ------------------------------------------------------------------- job

local Job = {}
Job.__index = Job

-- mem = the job's saved state; budget in us (nil = unlimited: never yields)
function M.new(mem, budget)
  return setmetatable({ mem = mem or {}, budget = budget or huge, spent = 0 }, Job)
end

-- A handler's job argument, or a run-to-the-end job for a direct call.
function M.job(job)
  if type(job) == "table" and getmetatable(job) == Job then return job end
  return M.new()
end

function Job:spend(us) self.spent = self.spent + us end

function Job:check()
  if self.spent >= self.budget then error(YIELD, 0) end
end

-- Forgets a finished step's state (frees its memory; the step must not run again).
function Job:drop(key) self.mem[key] = nil end

-- A table that keeps its contents between runs; `make` builds it once.
function Job:state(key, make)
  local v = self.mem[key]
  if v == nil then
    v = make and make() or {}
    self.mem[key] = v
  end
  return v
end

-- Runs fn once and remembers its result (any savable value, nil included).
function Job:once(key, us, fn)
  local box = self.mem[key]
  if not box then
    self:check()
    self:spend(us)
    box = { v = fn() }
    self.mem[key] = box
  end
  return box.v
end

-- Where the character stood when the query began: the answer describes one
-- place even when the character walks on, or changes planet, meanwhile.
function Job:view(c)
  local v = self:state("_view", function()
    return { surface = c.surface, force = c.force, position = { x = c.position.x, y = c.position.y } }
  end)
  if not (v.surface.valid ~= false) then error("the surface this query looked at is gone") end
  return v
end

-- fn(i) for i = first..last.
function Job:range(key, first, last, us, fn)
  local st = self:state(key, function() return { i = first } end)
  local every = us >= 50 and 1 or M.CHECK_EVERY
  while st.i <= last do
    local i = st.i
    if (i - first) % every == 0 then self:check() end
    st.i = i + 1
    self.spent = self.spent + us
    fn(i)
  end
end

-- fn(item, i) for every item of the list that `make` returns (built once).
function Job:each(key, us, make, fn)
  local st = self:state(key, function() return { list = make(), i = 1 } end)
  local list = st.list
  if not list then return end
  local n, every = #list, us >= 50 and 1 or M.CHECK_EVERY
  while st.i <= n do
    local i = st.i
    if (i - 1) % every == 0 then self:check() end
    st.i = i + 1
    self.spent = self.spent + us
    fn(list[i], i)
  end
  st.list, st.n = false, n -- finished: free the list
end

-- ----------------------------------------------------- chunks with contents

local function cells_of(surface)
  local all = storage.slice_cells
  if not all then
    all = {}
    storage.slice_cells = all
  end
  local c = all[surface.index]
  if not c then
    c = { set = {}, list = {} }
    all[surface.index] = c
    for ch in surface.get_chunks() do M.add_chunk(surface.index, ch.x, ch.y) end
  end
  return c
end

local function cell_key(gx, gy) return gx .. "," .. gy end

function M.add_chunk(surface_index, cx, cy)
  local c = storage.slice_cells and storage.slice_cells[surface_index]
  if not c then return end -- built from the surface's chunks on first use
  local gx, gy = floor(cx / M.CELL), floor(cy / M.CELL)
  local k = cell_key(gx, gy)
  if not c.set[k] then
    c.set[k] = true
    c.list[#c.list + 1] = { gx, gy }
  end
end

function M.on_chunk_generated(e)
  M.add_chunk(e.surface.index, e.position.x, e.position.y)
end

function M.on_surface_removed(e)
  if storage.slice_cells then storage.slice_cells[e.surface_index] = nil end
end

-- The chunk list for a box {x1, y1, x2, y2} (nil = the whole surface) as a
-- flat array cx1, cy1, cx2, cy2, ... Large areas are narrowed with one cheap
-- "anything here?" count per cell first: most of a map is empty.
local DIRECT_CHUNKS = 36

local function chunk_bounds(box)
  local ax, ay = floor(box[1] / 32), floor(box[2] / 32)
  -- a box ending exactly on a chunk border does not reach into the next chunk
  local bx, by = math.max(ax, math.ceil(box[3] / 32) - 1), math.max(ay, math.ceil(box[4] / 32) - 1)
  return ax, ay, bx, by
end

local function with_area(filter, x1, y1, x2, y2, limit)
  local f = {}
  for k, v in pairs(filter) do f[k] = v end
  f.area = { { x1, y1 }, { x2, y2 } }
  f.limit = limit
  return f
end

local function list_chunks(job, st, surface, filter, box)
  if st.chunks then return end
  local ax, ay, bx, by
  if box then
    ax, ay, bx, by = chunk_bounds(box)
    if (bx - ax + 1) * (by - ay + 1) <= DIRECT_CHUNKS then
      local out = {}
      for cy = ay, by do
        for cx = ax, bx do out[#out + 1] = cx; out[#out + 1] = cy end
      end
      st.chunks = out
      return
    end
  end
  local cells = cells_of(surface).list
  st.found = st.found or {}
  st.ci = st.ci or 1
  local span = M.CELL * 32
  while st.ci <= #cells do
    job:check()
    local cell = cells[st.ci]
    st.ci = st.ci + 1
    local gx, gy = cell[1], cell[2]
    local x0, y0 = gx * M.CELL, gy * M.CELL
    if not box or (x0 <= bx and x0 + M.CELL > ax and y0 <= by and y0 + M.CELL > ay) then
      job:spend(40)
      if surface.count_entities_filtered(with_area(filter, gx * span, gy * span, gx * span + span, gy * span + span, 1)) > 0 then
        for cy = y0, y0 + M.CELL - 1 do
          for cx = x0, x0 + M.CELL - 1 do
            if not box or (cx >= ax and cx <= bx and cy >= ay and cy <= by) then
              st.found[#st.found + 1] = cx
              st.found[#st.found + 1] = cy
            end
          end
        end
      end
    end
  end
  st.chunks, st.found = st.found, nil
end

-- visit(entity, position) for every entity matching spec.filter (without an
-- area), each exactly once:
--   spec.surface, spec.filter
--   spec.box      {x1, y1, x2, y2}: only there (nil = the whole surface)
--   spec.contains fn(position) -> bool: the exact shape inside the box
--   spec.chunk_ok fn(cx, cy) -> bool: false skips a chunk (fog of war)
--   spec.cost     estimated us per entity for visit (default 4)
-- An entity belongs to the chunk of its centre, so one lying across a chunk
-- border is not visited twice; with a box, one reaching in from outside
-- belongs to the nearest chunk inside, as in a single query over the box.
function Job:sweep(key, spec)
  local st = self:state(key)
  if st.done then return end
  local surface, box = spec.surface, spec.box
  list_chunks(self, st, surface, spec.filter, box)
  local chunks = st.chunks
  local cost, contains, visit, chunk_ok = (spec.cost or 4) + 2, spec.contains, spec.visit, spec.chunk_ok
  local ax, ay, bx, by = -huge, -huge, huge, huge
  if box then ax, ay, bx, by = chunk_bounds(box) end
  st.i = st.i or 1
  while st.i <= #chunks do
    local cx, cy = chunks[st.i], chunks[st.i + 1]
    local list = st.list
    if not list then
      self:check()
      self:spend(15)
      if not chunk_ok or box or chunk_ok(cx, cy) then
        local x1, y1, x2, y2 = cx * 32, cy * 32, cx * 32 + 32, cy * 32 + 32
        if box then
          x1, y1, x2, y2 = math.max(x1, box[1]), math.max(y1, box[2]), math.min(x2, box[3]), math.min(y2, box[4])
        end
        list = surface.find_entities_filtered(with_area(spec.filter, x1, y1, x2, y2))
        self:spend(#list)
      else
        list = {}
      end
      st.list, st.j = list, 1
    end
    local n = #list
    while st.j <= n do
      local j = st.j
      if j % M.CHECK_EVERY == 0 then self:check() end
      st.j = j + 1
      local e = list[j]
      if e.valid then
        local p = e.position
        local ox, oy = floor(p.x / 32), floor(p.y / 32)
        -- the chunk this entity counts in: its own, pulled into the box
        local kx = ox < ax and ax or (ox > bx and bx or ox)
        local ky = oy < ay and ay or (oy > by and by or oy)
        if kx == cx and ky == cy and (not contains or contains(p)) and (not chunk_ok or not box or chunk_ok(ox, oy)) then
          self.spent = self.spent + cost
          visit(e, p)
        else
          self.spent = self.spent + 2
        end
      end
    end
    st.list = nil
    st.i = st.i + 2
  end
  st.done, st.chunks = true, nil
end

-- The sweep spec of a circle: entities whose centre is within `radius`, the
-- same ones a {position, radius} query finds.
function M.circle(center, radius, spec)
  local x, y, r2 = center.x, center.y, radius * radius
  spec.box = { x - radius, y - radius, x + radius, y + radius }
  spec.contains = function(p)
    local dx, dy = p.x - x, p.y - y
    return dx * dx + dy * dy <= r2
  end
  return spec
end

-- The entity of `filter` nearest to `center` within `radius` and its distance,
-- or nil: searched in growing rings, so what stands close is found without
-- reading everything in a large circle. ok(entity) may refuse candidates.
-- Runs in one go (call it from a job:each, one centre at a time).
function M.nearest(job, surface, center, radius, filter, ok)
  local r = math.min(16, radius)
  local f = {}
  for k, v in pairs(filter) do f[k] = v end
  f.position, f.radius, f.limit = { x = center.x, y = center.y }, radius, 1
  job:spend(20 + radius * radius * 0.04)
  if surface.count_entities_filtered(f) == 0 then return nil end
  f.limit = nil
  while true do
    f.radius = r
    local list = surface.find_entities_filtered(f)
    job:spend(25 + #list * 5)
    local best, best_d
    for _, e in ipairs(list) do
      if e.valid and (not ok or ok(e)) then
        local p = e.position
        local dx, dy = p.x - center.x, p.y - center.y
        local d = dx * dx + dy * dy
        if not best_d or d < best_d then best, best_d = e, d end
      end
    end
    if best then return best, math.sqrt(best_d) end
    if r >= radius then return nil end
    r = math.min(r * 1.4, radius) -- small steps: the first ring with a hit may hold thousands
  end
end

-- ------------------------------------------------------------- scheduler

M.handlers = {} -- method -> fn(params, job); filled by rpc.lua's register_sliced

local function root()
  local s = storage.slices
  if not s then
    s = { next_id = 1, active = {}, by_id = {}, turn = 0, tick = -1, spent = 0 }
    storage.slices = s
  end
  return s
end

function M.budget()
  local s = settings and settings.global and settings.global["factorio-mcp-scan-budget"]
  return (s and tonumber(s.value)) or DEFAULT_BUDGET
end

-- The us still free in this tick (requests and on_tick share one budget).
local function left(s)
  if s.tick ~= game.tick then s.tick, s.spent = game.tick, 0 end
  return M.budget() - s.spent
end

-- Runs fn(job) with a budget. Returns "yield", "ok" + result, or "error" + message.
function M.run(mem, budget, fn)
  local job = M.new(mem, budget)
  local ok, result = pcall(fn, job)
  if ok then return "ok", result, job.spent end
  if result == YIELD then return "yield", nil, job.spent end
  return "error", result, job.spent
end

M.companion = nil -- set by rpc.lua: scripts/companion.lua (this file requires nothing)

local function step(s, rec, budget)
  local companion = M.companion
  companion.set_context(rec.companion)
  local status, result, spent = M.run(rec.mem, budget, function(job) return M.handlers[rec.method](rec.params, job) end)
  companion.set_context(nil)
  s.spent = s.spent + spent
  if status == "yield" then return false end
  rec.status, rec.mem, rec.params, rec.done_tick = status, nil, nil, game.tick
  if status == "ok" then rec.result = result or {} else rec.error = tostring(result) end
  return true
end

-- Starts a query for `name`. What fits into this tick's budget runs at once,
-- so a small query is answered in the same request. Returns its record.
function M.start(name, method, params)
  local s = root()
  if #s.active >= M.MAX_ACTIVE then error("too many scans are running — try again in a few seconds") end
  local id = s.next_id
  s.next_id = id + 1
  local rec = { id = id, companion = name, method = method, params = params, mem = {}, started = game.tick }
  local free = left(s)
  -- queued behind others: don't jump the line with a full budget
  if free > 0 and step(s, rec, #s.active == 0 and free or math.min(free, M.MIN_SLICE * 2)) then return rec end
  s.active[#s.active + 1] = id
  s.by_id[id] = rec
  return rec
end

function M.get(name, id)
  local rec = root().by_id[tonumber(id) or -1]
  if not rec or rec.companion ~= name then return nil end
  return rec
end

-- Asked for again within the same tick: the game stands still (paused), so
-- no tick will go on with the scan and nobody can notice a pause either.
M.PAUSED_BUDGET = 50000
function M.poll(rec)
  if rec.status then return end
  if rec.polled == game.tick then step(root(), rec, M.PAUSED_BUDGET) end
  rec.polled = game.tick
end

function M.on_tick()
  local s = storage.slices
  if not s then return end
  if game.tick % 600 == 0 then
    for id, rec in pairs(s.by_id) do
      if rec.done_tick and game.tick - rec.done_tick > M.DONE_TTL_TICKS then s.by_id[id] = nil end
    end
  end
  local n = #s.active
  if n == 0 then return end
  local share = math.max(M.MIN_SLICE, left(s) / n)
  local finished = false
  for k = 0, n - 1 do
    local free = left(s)
    if free <= 0 then break end
    local at = (s.turn % n) + 1
    s.turn = at -- the next tick goes on with the one after
    local rec = s.by_id[s.active[at]]
    if rec and not rec.status then
      -- the last ones in line may use what the others left over
      if step(s, rec, k == n - 1 and free or math.min(share, free)) then finished = true end
    end
  end
  if finished then
    local keep = {}
    for _, id in ipairs(s.active) do
      if s.by_id[id] and not s.by_id[id].status then keep[#keep + 1] = id end
    end
    s.active = keep
  end
end

-- A new mod version may shape a job's saved state differently: running scans
-- end with an error, and the MCP server asks again.
function M.reset()
  storage.slices = nil
  storage.slice_cells = nil
end

return M
