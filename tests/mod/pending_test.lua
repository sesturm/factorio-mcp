-- Offline tests for scripts/pending.lua (#62): "reply pending" notes per
-- character, written by rpc.dispatch in the same request as the action,
-- removed by ack_pending, reported (with live job state) and cleared by
-- take_pending. Runs the real rpc.lua and tasks.lua with stubbed runners.
-- Run: lua tests/mod/pending_test.lua
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end

-- ------------------------------------------------------------ module stubs
local ctx
local refuse = false
package.loaded["scripts.companion"] = {
  DEFAULT = "AI",
  set_context = function(n) ctx = n end,
  context = function() return ctx end,
  names = function() return { "AI" } end,
  require_companion = function() return {} end,
  get = function() return nil end,
  touch = function(name, session)
    if refuse then error("this MCP session does not hold character '" .. tostring(name) .. "'") end
  end,
}
package.loaded["scripts.events"] = { push = function() end }
local alert_calls = 0
package.loaded["scripts.alerts"] = {
  line = function() alert_calls = alert_calls + 1 return "ALERTS: test" end,
}
-- runners: tick finishes with task.outcome (or stays running with task.hold)
local runner = {
  start = function(t) end,
  tick = function(t) if t.hold then return nil end return { status = t.outcome or "done", detail = "did it" } end,
}
runner.place, runner.rotate, runner.set_recipe, runner.set_splitter = runner, runner, runner, runner
runner.insert, runner.extract = runner, runner
runner.set_chest_limit, runner.set_logistic_request = runner, runner
runner.set_inserter_filter, runner.set_train_stop = runner, runner
package.loaded["scripts.belts"] = { measure = runner, trace = function() end }
for _, m in ipairs({ "walk", "follow", "mine", "build", "craft", "transfer", "refuel", "drive", "build_plan",
  "deconstruct", "fight", "defend", "build_blueprint", "wait_until", "say", "pickup", "vehicle_service",
  "configure", "distribute" }) do
  package.loaded["scripts.actions." .. m] = runner
end

_G.storage = { tasks = { next_id = 1, records = {}, by_companion = {}, failed_chains = {} },
  rpc_outbox = { next_id = 1, by_id = {} } }
_G.game = { tick = 600 }
_G.defines = { shooting = { not_shooting = 0 } }
_G.script = { active_mods = { ["factorio-mcp"] = "0.4.0" } }

-- params arrive as JSON strings; the test hands dispatch prepared tables
local PARAMS, n_params = {}, 0
local function P(t)
  n_params = n_params + 1
  local key = "p" .. n_params
  PARAMS[key] = t
  return key
end
local function to_json(v)
  if type(v) == "string" then return '"' .. v:gsub('"', '\\"') .. '"' end
  if type(v) ~= "table" then return tostring(v) end
  local p = {}
  for k, x in pairs(v) do p[#p + 1] = '"' .. tostring(k) .. '":' .. to_json(x) end
  return "{" .. table.concat(p, ",") .. "}"
end
_G.helpers = { table_to_json = to_json, json_to_table = function(s) return PARAMS[s] end }
local reply
_G.rcon = { print = function(s) reply = s end }

local state = require("scripts.state")
state.init()
check(type(storage.pending) == "table" and type(storage.pending.by_companion) == "table",
  "state.init declares storage.pending")

local rpc = require("scripts.rpc")
local tasks = require("scripts.tasks")
local pending = require("scripts.pending")
rpc.register("enqueue", tasks.enqueue)
rpc.register("cancel", tasks.cancel)
rpc.register("say", function() return { said = true } end)
rpc.register("boom", function() error("the game refused") end)
rpc.register("get_state", function() return { x = 1 } end)
rpc.register("take_pending", function(p) return pending.take(ctx, p.exclude, tasks.state) end)
rpc.register("ack_pending", function(p) return pending.ack(ctx, p.ids) end)

local function call(method, params, who)
  params.companion = who or "agent"
  params.session = "s1"
  reply = nil
  rpc.dispatch(method, P(params))
  return reply
end
local function notes(who)
  local c = storage.pending.by_companion[who or "agent"]
  return c and c.notes or {}
end
local function note(id, who)
  for _, n in ipairs(notes(who)) do if n.id == id then return n end end
end
-- the server's cycle: read the report, show it, then ack what it showed
local function take(who, exclude)
  local r = pending.take(who or "agent", exclude, tasks.state)
  local ids = {}
  for _, n in ipairs(r.notes) do ids[#ids + 1] = n.id end
  pending.ack(who or "agent", ids, r.dropped)
  return r
end

-- ------------------------------------------------ written with the action
do
  local r = call("enqueue", { task = { type = "walk_to", hold = true }, request_id = "r1",
    pending = { id = "n1", tool = "walk_to", args = "x=10, y=20" } })
  check(r and r:find('"ok":true', 1, true), "enqueue with a note answers normally")
  local n = note("n1")
  check(n ~= nil and n.tool == "walk_to" and n.args == "x=10, y=20", "the note is written in the enqueue request")
  check(n and #n.jobs == 1 and n.jobs[1] == 1, "the note holds the job number the same request created")
end

do -- a direct action writes the note too and records that it was carried out
  call("say", { text = "hi", pending = { id = "n2", tool = "say", args = 'text="hi"' } })
  local n = note("n2")
  check(n ~= nil and #n.jobs == 0, "a direct action writes a note without jobs")
  check(n and n.done[1] == "say", "and records that the game carried it out")
end

do -- a refused action records the refusal
  call("boom", { pending = { id = "n3", tool = "rotate_entity", args = "x=1" } })
  local n = note("n3")
  check(n ~= nil and n.errors[1] and n.errors[1].method == "boom"
    and n.errors[1].error:find("the game refused", 1, true), "a handler error is recorded on the note")
  check(reply:find('"ok":false', 1, true), "and the reply is still the error")
end

do -- read-only calls and calls without a note write nothing
  local before = #notes()
  call("get_state", {})
  call("enqueue", { task = { type = "walk_to", hold = true } })
  check(#notes() == before, "a call without a pending note writes none")
end

do -- a session that does not hold the character writes no note
  refuse = true
  call("say", { pending = { id = "intruder", tool = "say" } })
  refuse = false
  check(note("intruder") == nil, "a refused session writes no note")
end

do -- a repeated enqueue (same request_id after a lost reply) adds no second job
  call("enqueue", { task = { type = "walk_to", hold = true }, request_id = "r1",
    pending = { id = "n1", tool = "walk_to" } })
  check(#note("n1").jobs == 1, "a duplicate enqueue does not duplicate the job number")
end

do -- several requests of one call (run_plan) gather their jobs on one note
  call("enqueue", { task = { type = "walk_to" }, pending = { id = "plan", tool = "run_plan", args = "steps=[2]" } })
  call("enqueue", { task = { type = "walk_to" }, pending = { id = "plan", tool = "run_plan", args = "steps=[2]" } })
  local n = note("plan")
  check(n and #n.jobs == 2, "two enqueues of one call share one note")
end

do -- the arguments are cut like the server cuts them (ARGS_MAX)
  call("say", { pending = { id = "long", tool = "say", args = string.rep("a", 500) } })
  check(#note("long").args == pending.ARGS_MAX, "args are cut to ARGS_MAX")
  check(pending.ARGS_MAX == 200 and pending.MAX_NOTES == 20, "limits match the server (200 chars, 20 notes)")
end

-- ---------------------------------------------------------------- ack
do
  local r = call("ack_pending", { ids = { "long", "n2" } })
  check(note("long") == nil and note("n2") == nil, "ack removes the acknowledged notes")
  check(note("n1") ~= nil and note("n3") ~= nil, "and leaves the others")
  check(r and r:find('"removed":2', 1, true), "ack says how many it removed")
  local before = alert_calls
  call("ack_pending", { ids = { "nothing" } })
  check(alert_calls == before and not reply:find('"alerts"', 1, true),
    "ack (sent after the reply's ALERTS were drained) does not consume the digest")
  check(not note("nothing"), "acking an unknown id is harmless")
end

-- -------------------------------------------------------------- report
do
  tasks.on_tick() -- job 1 (n1, held) starts running
  local r = take("agent", { "n3" })
  local by = {}
  for _, n in ipairs(r.notes) do by[n.id] = n end
  check(by.n1 and by.n1.jobs[1].id == 1 and by.n1.jobs[1].status == "running", "the report gives the live job state")
  check(by.plan and #by.plan.jobs == 2 and by.plan.jobs[1].status == "queued", "queued jobs report as queued")
  check(by.n3 == nil and note("n3") ~= nil, "an excluded (still in flight) note is neither reported nor cleared")
  check(note("n1") == nil and note("plan") == nil, "reported notes are cleared by the ack that follows")
  local again = take("agent", { "n3" })
  check(#again.notes == 0, "each note is reported exactly once")
  check(by.n1.age_s ~= nil and by.n1.tool == "walk_to" and by.n1.args == "x=10, y=20", "tool, args and age come along")
end

do -- finished, failed and forgotten jobs
  call("enqueue", { task = { type = "walk_to", outcome = "failed" }, pending = { id = "f", tool = "mine" } })
  ctx = "agent"
  tasks.cancel({ all = true }) -- clear the held job ahead of it
  ctx = nil
  call("enqueue", { task = { type = "walk_to", outcome = "failed" }, pending = { id = "f", tool = "mine" } })
  for _ = 1, 4 do tasks.on_tick() end
  local n = note("f")
  storage.tasks.records[n.jobs[1]] = nil -- pruned after 5 minutes
  local r = take("agent", { "n3" })
  local jobs = r.notes[1].jobs
  check(jobs[1].status == "unknown", "a forgotten job reports as unknown, not as done")
  check(jobs[2].status == "failed" and jobs[2].detail == "did it", "a failed job reports failed with its reason")
end

-- --------------------------------------------- replace and cancel counts
do
  call("enqueue", { task = { type = "walk_to", hold = true } })
  call("enqueue", { task = { type = "walk_to", hold = true } })
  call("enqueue", { task = { type = "walk_to", hold = true }, replace = true,
    pending = { id = "rep", tool = "walk_to", args = "replace=true" } })
  check(note("rep").cancelled == 2, "replace=true records how many jobs it cancelled")
  -- the reply was lost: the same request again answers with the first attempt's count
  call("enqueue", { task = { type = "walk_to", hold = true } })
  local r1 = call("enqueue", { task = { type = "walk_to", hold = true }, replace = true, request_id = "rr1",
    pending = { id = "rep2", tool = "walk_to", args = "replace=true" } })
  local r2 = call("enqueue", { task = { type = "walk_to", hold = true }, replace = true, request_id = "rr1",
    pending = { id = "rep2", tool = "walk_to", args = "replace=true" } })
  check(r1:find('"replaced":2', 1, true) and r2:find('"replaced":2', 1, true) and r2:find('"duplicate":true', 1, true),
    "a replayed enqueue carries the replaced count of the first attempt")
  check(note("rep2").cancelled == 2 and note("rep2").jobs_total == 1, "the note counts that replace once")
  call("cancel", { all = true, pending = { id = "ca", tool = "distribute_items", args = "replace=true" } })
  check(note("ca").cancelled == 1 and #note("ca").jobs == 0, "a cancel-all records its count (no job)")
end

-- ------------------------------------------------------- cap and owners
do
  take("agent", {})
  for i = 1, 23 do call("say", { pending = { id = "c" .. i, tool = "say" } }) end
  check(#notes() == 20, "at most 20 notes per character")
  check(note("c1") == nil and note("c4") ~= nil, "the oldest are dropped")
  call("say", { pending = { id = "other", tool = "say" } }, "bob")
  local r = take("agent", {})
  check(r.dropped == 3 and #r.notes == 20, "the report says how many were dropped")
  check(r.notes[1].id == "c4" and r.notes[20].id == "c23", "oldest first")
  check(take("agent", {}).dropped == 0, "the dropped count is reported once")
  local b = take("bob", {})
  check(#b.notes == 1 and b.notes[1].id == "other", "notes are kept per character")
end

do -- through rpc: take_pending only reads; the ack after the reply clears
  call("say", { pending = { id = "mine", tool = "say" } })
  local r = call("take_pending", {})
  check(r:find('"id":"mine"', 1, true), "take_pending over rpc returns the caller's notes")
  check(#notes() == 1, "take_pending alone clears nothing (a lost report is shown again)")
  call("take_pending", {})
  check(#notes() == 1, "reading twice still clears nothing")
  call("ack_pending", { ids = { "mine" } })
  check(#notes() == 0, "the ack clears them")
end

do -- the dropped count goes down by what was reported, not by later drops
  for i = 1, 22 do call("say", { pending = { id = "d" .. i, tool = "say" } }) end
  local r = pending.take("agent", {}, tasks.state)
  check(r.dropped == 2, "two dropped")
  for i = 23, 24 do call("say", { pending = { id = "d" .. i, tool = "say" } }) end
  pending.ack("agent", {}, r.dropped)
  check(storage.pending.by_companion.agent.dropped == 2, "drops after the report stay counted for the next one")
  pending.ack("agent", {}, 99)
  check(storage.pending.by_companion.agent.dropped == 0, "never below zero")
  take("agent", {})
end

do -- cuts never split a UTF-8 character (the reply must stay valid JSON)
  call("say", { pending = { id = "utf", tool = "say", args = string.rep("\195\164", 150) } })
  local a = note("utf").args
  check(#a == 200 and a:sub(-2) == "\195\164", "a 2-byte character at the edge is kept whole or left out")
  call("say", { pending = { id = "utf3", tool = "say", args = "x" .. string.rep("\226\130\172", 100) } })
  local b = note("utf3").args
  check(#b == 199 and b:sub(-3) == "\226\130\172", "a 3-byte character is not split")
  take("agent", {})
end

do -- the report gives live states for the first REPORT_JOBS jobs, the rest by number
  for _ = 1, 13 do
    call("enqueue", { task = { type = "walk_to", hold = true }, pending = { id = "big", tool = "run_plan" } })
  end
  local r = pending.take("agent", {}, tasks.state)
  local n = r.notes[1]
  check(pending.REPORT_JOBS == 10 and #n.jobs == 10 and n.jobs[10].status == "queued",
    "at most REPORT_JOBS (10) jobs with their state")
  check(#n.more_ids == 3 and n.jobs_total == 13, "the other job numbers come along without state")
  take("agent", {})
end

do -- results that say the game refused or did nothing are recorded as such
  rpc.register("place_blueprint_ghosts", function(p) return { placed = p.n } end)
  rpc.register("route_rail", function() return { refused = "the line is blocked", placed = 0 } end)
  rpc.register("order_deconstruction", function() return { marked = 0 } end)
  rpc.register("cancel_deconstruction", function() return { cancelled = 0 } end)
  call("place_blueprint_ghosts", { n = 0, pending = { id = "g0", tool = "build_blueprint" } })
  call("place_blueprint_ghosts", { n = 4, pending = { id = "g4", tool = "build_blueprint" } })
  call("route_rail", { pending = { id = "rr", tool = "route_rail" } })
  call("order_deconstruction", { pending = { id = "od", tool = "deconstruct" } })
  call("cancel_deconstruction", { pending = { id = "cd", tool = "cancel_deconstruction" } })
  check(#note("g0").done == 0 and note("g0").nothing[1] == "place_blueprint_ghosts", "0 placed = nothing done")
  check(note("g4").done[1] == "place_blueprint_ghosts" and #note("g4").nothing == 0, "4 placed = carried out")
  check(note("rr").refused[1].method == "route_rail" and note("rr").refused[1].reason == "the line is blocked"
    and #note("rr").done == 0, "a refused result is recorded with its reason")
  check(note("od").nothing[1] == "order_deconstruction", "0 marked = nothing done")
  check(note("cd").nothing[1] == "cancel_deconstruction", "0 unmarked = nothing done")
  -- order_deconstruction always answers with a refused LIST (entities the game
  -- would not mark): that is not a refusal of the request
  rpc.register("order_deconstruction", function() return { marked = 3, refused = {} } end)
  call("order_deconstruction", { pending = { id = "od3", tool = "deconstruct" } })
  check(note("od3").done[1] == "order_deconstruction" and #note("od3").refused == 0,
    "marked 3 with an empty refused list = carried out")
  local r = pending.take("agent", {}, tasks.state)
  local seen = false
  for _, n in ipairs(r.notes) do if n.id == "rr" then seen = n.refused ~= nil and n.nothing ~= nil end end
  check(seen, "the report carries refused and nothing")
  take("agent", {})
end

do -- a re-sent enqueue (same request_id, answered as duplicate) counts once, also past MAX_JOBS
  for i = 1, 51 do
    call("enqueue", { task = { type = "walk_to", hold = true }, request_id = "cap" .. i,
      pending = { id = "cap", tool = "run_plan" } })
  end
  local n = note("cap")
  check(#n.jobs == pending.MAX_JOBS and n.jobs_total == 51, "51 jobs: 50 numbers kept, 51 counted")
  call("enqueue", { task = { type = "walk_to", hold = true }, request_id = "cap51",
    pending = { id = "cap", tool = "run_plan" } })
  check(n.jobs_total == 51, "the duplicate reply of job 51 is not counted again")
  call("enqueue", { task = { type = "walk_to", hold = true }, request_id = "cap2",
    pending = { id = "cap", tool = "run_plan" } })
  check(n.jobs_total == 51 and #n.jobs == 50, "nor one of the first 50")
  call("cancel", { pending = { id = "cap-clean", tool = "job_cancel" } })
  take("agent", {})
end

do -- ghost placements: marked trees are an effect, blocked/failed parts make it partial
  rpc.register("place_blueprint_ghosts", function(p)
    return { placed = p.placed, already = 0, blocked = p.blocked or {}, trees_marked = p.trees or 0 }
  end)
  rpc.register("route_rail", function(p) return { placed = p.placed, failed = p.failed or {}, trees_marked = 0 } end)
  rpc.register("order_deconstruction", function(p)
    return { marked = p.marked, refused = p.refused or {}, missed = {}, kept = {}, unexplored = p.unexplored or 0 }
  end)
  call("place_blueprint_ghosts", { placed = 0, trees = 2, pending = { id = "gt", tool = "build_blueprint" } })
  check(#note("gt").nothing == 0 and note("gt").done[1] == "place_blueprint_ghosts",
    "0 placed but 2 trees marked = carried out (not 'nothing')")
  local blocked = {}
  for i = 1, 8 do blocked[i] = "belt at (" .. i .. ", 0)" end
  call("place_blueprint_ghosts", { placed = 3, blocked = blocked, pending = { id = "gp", tool = "build_blueprint" } })
  local p = note("gp").partial and note("gp").partial[1]
  check(p and p.method == "place_blueprint_ghosts" and p.count == 3 and p.missed == 8 and #p.examples == 5
    and p.examples[1] == "belt at (1, 0)", "3 placed, 8 blocked = partial with the count and 5 examples")
  check(#note("gp").done == 0 and #note("gp").nothing == 0, "a partial result is neither done nor nothing")
  call("place_blueprint_ghosts", { placed = 0, blocked = { "x" }, pending = { id = "gb", tool = "build_blueprint" } })
  check(note("gb").nothing[1] == "place_blueprint_ghosts", "everything blocked = nothing")
  call("route_rail", { placed = 4, failed = { "rail at (1, 1)" }, pending = { id = "rf", tool = "route_rail" } })
  local q = note("rf").partial and note("rf").partial[1]
  check(q and q.count == 4 and q.missed == 1 and q.examples[1] == "rail at (1, 1)", "route_rail failed = partial")
  call("order_deconstruction", { marked = 2, refused = { "chest at (1, 1)" }, unexplored = 3,
    pending = { id = "op", tool = "deconstruct" } })
  local o = note("op").partial and note("op").partial[1]
  check(o and o.count == 2 and o.missed == 4 and o.what == "marked", "marked 2, 1 refused + 3 unexplored = partial")
  rpc.register("order_deconstruction", function(p)
    return { marked = p.marked, refused = {}, missed = {}, kept = {}, unexplored = 0, truncated = p.truncated or 0 }
  end)
  call("order_deconstruction", { marked = 1000, truncated = 1, pending = { id = "otr", tool = "deconstruct" } })
  local ot = note("otr").partial and note("otr").partial[1]
  check(ot and ot.count == 1000 and ot.missed == 1 and #note("otr").done == 0,
    "marked 1000, 1 beyond the target limit (truncated) = partial")
  call("order_deconstruction", { marked = 5, pending = { id = "ook", tool = "deconstruct" } })
  check(note("ook").done[1] == "order_deconstruction" and #note("ook").partial == 0, "untruncated = done")
  rpc.register("cancel_deconstruction", function(p)
    return { cancelled = p.n, missed = p.missed or {}, unexplored = p.unexplored or 0, truncated = p.truncated or 0 }
  end)
  call("cancel_deconstruction", { n = 1, missed = { "(5, 5): nothing marked" }, unexplored = 1, truncated = 2,
    pending = { id = "cmx", tool = "cancel_deconstruction" } })
  local cm = note("cmx").partial and note("cmx").partial[1]
  check(cm and cm.count == 1 and cm.missed == 4 and cm.what == "unmarked" and cm.examples[1] == "(5, 5): nothing marked",
    "unmarked 1, 1 missed + 1 unexplored + 2 truncated = partial")
  call("cancel_deconstruction", { n = 3, pending = { id = "cok", tool = "cancel_deconstruction" } })
  check(note("cok").done[1] == "cancel_deconstruction" and #note("cok").partial == 0, "a clean cancel = done")
  local r = pending.take("agent", {}, tasks.state)
  local seen = false
  for _, n in ipairs(r.notes) do if n.id == "gp" then seen = n.partial ~= nil and #n.partial == 1 end end
  check(seen, "the report carries partial")
  take("agent", {})
end

do -- a malformed note payload is ignored, the action still runs
  local r = call("say", { pending = { tool = "say" } })
  check(r:find('"said":true', 1, true) and #notes() == 0, "a note without id is ignored; the action runs")
end

if failures > 0 then
  print(failures .. " FAILED")
  os.exit(1)
end
print("all pending tests passed")
os.exit(0)
