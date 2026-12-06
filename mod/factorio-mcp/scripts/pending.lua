-- "Reply pending" notes per character (#62). A tool call that changes the
-- game sends a note {id, tool, args} with each of its action requests;
-- rpc.dispatch writes it in that same request (so an action never runs
-- without its note) and records what the request did: the job number an
-- enqueue created, how many jobs a replace or cancel took down, a direct
-- action the game carried out (or only part of it), or the error it refused
-- with. The MCP server acknowledges the note right before it hands the reply
-- to the agent (ack_pending removes it); a call that was interrupted keeps
-- its note. The next call for the character reads all open notes
-- (take_pending, read only) and puts them at the top of its reply; its own
-- ack then clears the notes it showed, so a report is shown again only when
-- its reply is lost before that ack. Bounded: MAX_NOTES per character,
-- oldest dropped and counted. See docs/PROTOCOL.md.
local M = {}

M.MAX_NOTES = 20 -- per character (the server says the same in its docs)
M.ARGS_MAX = 200 -- argument summary, cut like the server cuts it (tools.py PENDING_ARGS_MAX)
M.TOOL_MAX = 64
M.ID_MAX = 64
M.MAX_JOBS = 50 -- job numbers kept per note; jobs_total counts all
M.REPORT_JOBS = 10 -- jobs per note reported with their state (format.py PENDING_JOBS_SHOWN); the rest by number
M.MAX_DONE = 10
M.MAX_ERRORS = 5
M.ERROR_MAX = 300
M.DETAIL_MAX = 300
M.MAX_EXAMPLES = 5 -- of what a partial placement left out
M.EXAMPLE_MAX = 100

-- At most n bytes, never splitting a UTF-8 character (the reply is JSON).
local function cut(s, n)
  s = tostring(s or "")
  if #s <= n then return s end
  local i = n
  while i > 0 do
    local b = s:byte(i + 1) -- the first byte left out must start a character
    if b < 0x80 or b >= 0xC0 then break end
    i = i - 1
  end
  return s:sub(1, i)
end
M.cut = cut

local function store(name)
  local s = storage.pending
  if not s then
    s = { by_companion = {} }
    storage.pending = s
  end
  local c = s.by_companion[name]
  if not c then
    c = { notes = {}, dropped = 0 }
    s.by_companion[name] = c
  end
  return c
end

local function valid(p)
  return type(p) == "table" and type(p.id) == "string" and p.id ~= "" and #p.id <= M.ID_MAX
end

local function find(name, id)
  local c = store(name)
  for i, n in ipairs(c.notes) do
    if n.id == id then return n, i end
  end
end

-- Before the handler: the note exists from here on, whatever the handler does.
function M.before(name, p)
  if not valid(p) or type(name) ~= "string" then return nil end
  local n = find(name, p.id)
  if n then return n end
  n = { id = p.id, tool = cut(p.tool or "?", M.TOOL_MAX), args = cut(p.args, M.ARGS_MAX), tick = game.tick,
    jobs = {}, jobs_total = 0, cancelled = 0, done = {}, nothing = {}, refused = {}, partial = {}, errors = {} }
  local c = store(name)
  c.notes[#c.notes + 1] = n
  while #c.notes > M.MAX_NOTES do
    table.remove(c.notes, 1)
    c.dropped = c.dropped + 1
  end
  return n
end

local function add_once(list, v, max)
  for _, x in ipairs(list) do
    if x == v then return false end
  end
  if #list < max then list[#list + 1] = v end
  return true
end

-- How much of a placing/marking request the game carried out: the count it
-- did ("placed"/"marked"/"unmarked", ghosts count marked trees too) and what
-- it left out (a list of descriptions, plus counted-only misses: unexplored
-- points, targets beyond the limit (truncated)). nil for methods
-- whose result has no such parts.
local function effect(method, r)
  local function list(v) return type(v) == "table" and v or {} end
  if method == "place_blueprint_ghosts" or method == "route_rail" then
    local misses = method == "route_rail" and list(r.failed) or list(r.blocked)
    return (tonumber(r.placed) or 0), (tonumber(r.trees_marked) or 0), "placed", misses, #misses
  elseif method == "order_deconstruction" then
    local misses = {}
    for _, k in ipairs({ "kept", "refused", "missed" }) do
      for _, s in ipairs(list(r[k])) do misses[#misses + 1] = s end
    end
    return (tonumber(r.marked) or 0), 0, "marked", misses,
      #misses + (tonumber(r.unexplored) or 0) + (tonumber(r.truncated) or 0)
  elseif method == "cancel_deconstruction" then
    local misses = list(r.missed)
    return (tonumber(r.cancelled) or 0), 0, "unmarked", misses,
      #misses + (tonumber(r.unexplored) or 0) + (tonumber(r.truncated) or 0)
  end
end

-- After the handler returned: what this request did.
function M.after(name, p, method, result)
  if not valid(p) then return end
  local n = find(name, p.id)
  if not n then return end
  result = type(result) == "table" and result or {}
  n.nothing, n.refused, n.partial = n.nothing or {}, n.refused or {}, n.partial or {}
  if method == "enqueue" then
    local id = tonumber(result.task_id)
    -- a duplicate is the answer to a re-sent request: its job is counted already
    if id and not result.duplicate then
      local seen = false
      for _, j in ipairs(n.jobs) do
        if j == id then seen = true end
      end
      if not seen then
        n.jobs_total = n.jobs_total + 1
        if #n.jobs < M.MAX_JOBS then n.jobs[#n.jobs + 1] = id end
      end
    end
    if not result.duplicate then -- a duplicate repeats the count the first attempt recorded here
      n.cancelled = n.cancelled + (tonumber(result.replaced) or 0)
    end
    return
  elseif method == "cancel" then
    n.cancelled = n.cancelled + (tonumber(result.cancelled) or 0)
    return
  elseif type(result.refused) == "string" then
    -- the handler answered with a refusal (route_rail ghosts): nothing built.
    -- (order_deconstruction's refused is a list of entities, not this)
    if #n.refused < M.MAX_ERRORS then
      n.refused[#n.refused + 1] = { method = method, reason = cut(result.refused, M.ERROR_MAX) }
    end
    return
  end
  local count, trees, what, misses, missed = effect(method, result)
  if count == nil then
    add_once(n.done, method, M.MAX_DONE)
  elseif count + trees == 0 then
    add_once(n.nothing, method, M.MAX_DONE) -- nothing placed/marked/unmarked
  elseif missed > 0 then
    if #n.partial < M.MAX_ERRORS then
      local ex = {}
      for i = 1, math.min(#misses, M.MAX_EXAMPLES) do ex[i] = cut(misses[i], M.EXAMPLE_MAX) end
      n.partial[#n.partial + 1] = { method = method, what = what, count = count, trees = trees, missed = missed,
        examples = ex }
    end
  else
    add_once(n.done, method, M.MAX_DONE)
  end
end

-- The handler raised: the game refused (most likely nothing happened).
function M.failed(name, p, method, err)
  if not valid(p) then return end
  local n = find(name, p.id)
  if not n then return end
  if #n.errors < M.MAX_ERRORS then
    n.errors[#n.errors + 1] = { method = method, error = cut(err, M.ERROR_MAX) }
  end
end

-- Removes the acknowledged notes; `dropped` = the dropped count the reply
-- showed (later drops stay counted for the next report).
function M.ack(name, ids, dropped)
  local c = store(name)
  c.dropped = math.max(0, c.dropped - math.max(0, math.floor(tonumber(dropped) or 0)))
  local drop = {}
  for _, id in pairs(type(ids) == "table" and ids or {}) do drop[tostring(id)] = true end
  local kept, removed = {}, 0
  for _, n in ipairs(c.notes) do
    if drop[n.id] then removed = removed + 1 else kept[#kept + 1] = n end
  end
  c.notes = kept
  return { removed = removed }
end

-- All open notes of the character except `exclude` (calls the server still
-- has in flight, or reports another of its calls is showing), oldest first,
-- each job with its live state, and the dropped count. Changes nothing: the
-- server acks what it showed. state_fn(id) -> {status, detail, type} | nil.
function M.take(name, exclude, state_fn)
  local c = store(name)
  local skip = {}
  for _, id in pairs(type(exclude) == "table" and exclude or {}) do skip[tostring(id)] = true end
  local out = {}
  for _, n in ipairs(c.notes) do
    if not skip[n.id] then
      local jobs, more = {}, {}
      for i, id in ipairs(n.jobs) do
        if i > M.REPORT_JOBS then
          more[#more + 1] = id
        else
          local ok, st = pcall(state_fn, id)
          if ok and type(st) == "table" then
            jobs[#jobs + 1] = { id = id, status = st.status, type = st.type, detail = cut(st.detail, M.DETAIL_MAX) }
          else
            jobs[#jobs + 1] = { id = id, status = "unknown" }
          end
        end
      end
      out[#out + 1] = { id = n.id, tool = n.tool, args = n.args, age_s = math.floor((game.tick - n.tick) / 60),
        jobs = jobs, more_ids = more, jobs_total = n.jobs_total, cancelled = n.cancelled, done = n.done,
        nothing = n.nothing or {}, refused = n.refused or {}, partial = n.partial or {}, errors = n.errors }
    end
  end
  return { notes = out, dropped = c.dropped }
end

return M
