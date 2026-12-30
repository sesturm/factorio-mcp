-- Single RPC entry point for the MCP server (see docs/PROTOCOL.md).
-- Params arrive as a JSON string; the response is printed to the RCON
-- connection as a {ok, data|error} JSON envelope. Envelopes larger than
-- CHUNK_SIZE are stored in storage.rpc_outbox and streamed back part by part
-- via get_chunk.
--
-- Scoping: every method except the UNSCOPED ones acts as ONE character and
-- requires {companion = <name>, session = <token>} from a live binding (see
-- companion.bind). The binding check is a safety mechanism against two MCP
-- instances driving one character — not coordination policy.
local companion = require("scripts.companion")
local alerts = require("scripts.alerts")
local pending = require("scripts.pending")
local slices = require("scripts.slices")
slices.companion = companion

local M = {}

M.handlers = {}

local CHUNK_SIZE = 3400
local OUTBOX_TTL_TICKS = 5 * 60 * 60 -- stored chunked responses expire after 5 minutes

local UNSCOPED = { ping = true, echo = true, get_chunk = true, bind = true }

-- "__factorio-mcp__/scripts/x.lua:12: message" -> "message"
function M.clean_error(err)
  local msg = tostring(err)
  return (msg:gsub("^__[%w%-_]+__/[%w%-_/%.]+:%d+: ", ""))
end

function M.register(name, fn)
  M.handlers[name] = fn
end

-- A query that may read thousands of entities: fn(params, job) does its loops
-- through the job (scripts/slices.lua). A client that sends async = true gets
-- {pending_scan = id} when the answer needs more than this tick and collects
-- it with scan_result; any other caller gets the whole answer at once, as
-- before (and the freeze that comes with it).
function M.register_sliced(name, fn)
  slices.handlers[name] = fn
  M.handlers[name] = fn
end

-- never_chunk: get_chunk replies must always arrive whole.
local function respond(tbl, never_chunk)
  local json = helpers.table_to_json(tbl)
  if never_chunk or #json <= CHUNK_SIZE then
    rcon.print(json)
    return
  end
  local parts = {}
  for i = 1, #json, CHUNK_SIZE do
    parts[#parts + 1] = string.sub(json, i, i + CHUNK_SIZE - 1)
  end
  local box = storage.rpc_outbox
  local id = box.next_id
  box.next_id = id + 1
  box.by_id[id] = { parts = parts, created_tick = game.tick }
  rcon.print(helpers.table_to_json({ ok = true, chunked = true, id = id, parts = #parts, data = parts[1] }))
end

local function prune_outbox()
  local box = storage.rpc_outbox
  for id, entry in pairs(box.by_id) do
    if game.tick - entry.created_tick > OUTBOX_TTL_TICKS then box.by_id[id] = nil end
  end
end

function M.dispatch(method, params_json)
  prune_outbox()
  local handler = M.handlers[method]
  if not handler then
    respond({ ok = false, error = "unknown method: " .. tostring(method) })
    return
  end
  local params = {}
  if params_json ~= nil and params_json ~= "" then
    local decoded = helpers.json_to_table(params_json)
    if type(decoded) ~= "table" then
      respond({ ok = false, error = "params must be a JSON object string" })
      return
    end
    params = decoded
  end
  -- Ambient alerts (see scripts/alerts.lua): every scoped response except
  -- heartbeat carries the one-line digest of what changed in the force's
  -- warning counts. heartbeat is a transport keepalive the agent never
  -- sees — and updating the delta baseline there would silently swallow the
  -- very alerts this exists to surface.
  -- Only a session that holds the character gets (and consumes) its digest.
  -- ack_pending is sent after the reply's ALERTS were shown: like heartbeat
  -- it must not consume (and so hide) the next delta.
  local alert_line, held
  local scoped = not UNSCOPED[method] and method ~= "heartbeat" and method ~= "ack_pending"
  -- A tool call that changes the game sends its "reply pending" note with
  -- each action request; it is written here, in the same request as the
  -- action (scripts/pending.lua). Bookkeeping never blocks the action.
  local note = (not UNSCOPED[method]) and type(params.pending) == "table" and params.pending or nil
  local ok, result = pcall(function()
    if not UNSCOPED[method] then
      companion.touch(params.companion, params.session)
      held = true
      companion.set_context(params.companion)
      if note then pcall(pending.before, params.companion, note) end
    end
    local r
    if params.async == true and slices.handlers[method] then
      params.async, params.session, params.pending = nil, nil, nil
      r = M.scan_reply(slices.start(params.companion, method, params))
    else
      r = handler(params)
    end
    if note then pcall(pending.after, params.companion, note, method, r) end
    -- "not ready yet" is transport the agent never sees: like heartbeat it
    -- must not consume the digest
    if scoped and not (type(r) == "table" and r.pending_scan) then
      companion.set_context(params.companion) -- a slice ran under its own context
      alert_line = alerts.line(params.companion)
    end
    return r
  end)
  companion.set_context(nil)
  if ok then
    local env = { ok = true, data = result or {} }
    if alert_line then env.alerts = alert_line end
    respond(env, method == "get_chunk")
  else
    local env = { ok = false, error = M.clean_error(result) }
    if note and held then pcall(pending.failed, params.companion, note, method, env.error) end
    if scoped and held then
      pcall(function()
        companion.set_context(params.companion)
        alert_line = alerts.line(params.companion)
      end)
      if alert_line then env.alerts = alert_line end
    end
    respond(env)
  end
end

-- What a scan's record answers: the result, its error, or "not ready yet".
function M.scan_reply(rec)
  if not rec.status then return { pending_scan = rec.id } end
  if rec.status == "error" then error(rec.error, 0) end
  return rec.result
end

-- scan_result {id}: collect a sliced query's answer. The answer stays for a
-- minute, so a reply lost on the way can be asked for again.
M.register("scan_result", function(params)
  local rec = slices.get(params.companion, params.id)
  if not rec then error("unknown scan " .. tostring(params.id) .. " — run the query again") end
  slices.poll(rec)
  return M.scan_reply(rec)
end)

-- Built-in transport helpers; everything else registers from control.lua.

M.register("get_chunk", function(params)
  local id = tonumber(params.id)
  local entry = id and storage.rpc_outbox.by_id[id]
  if not entry then
    error("unknown chunk id " .. tostring(params.id)
      .. " — chunked responses expire after 5 minutes, re-run the original call")
  end
  local part = tonumber(params.part)
  local data = part and entry.parts[part]
  if not data then
    error("chunk " .. id .. " has " .. #entry.parts .. " parts; there is no part " .. tostring(params.part))
  end
  return { data = data }
end)

M.register("echo", function(params)
  local size = math.floor(math.min(tonumber(params.size) or 0, 200000))
  return { data = string.rep("x", math.max(size, 0)) }
end)

return M
