-- Offline tests for the partial result of stopped jobs (#69): a job that
-- already started and ends with anything but `done` names what it changed
-- before it ended, wherever the task framework makes the detail (cancel by
-- id, cancel all, replace, a tick that raises, the step-out guard). External
-- behaviour only: the stored job result. Stub runners model the game's
-- timing: the cancel arrives between two ticks, after some work and before
-- the rest. Run: lua tests/mod/tasks_partial_test.lua
local here = (arg and arg[0] or "."):match("^(.*)/[^/]+$") or "."
package.path = here .. "/../../mod/factorio-mcp/?.lua;" .. package.path

local failures = 0
local function check(cond, what)
  if cond then print("ok   " .. what) else failures = failures + 1 print("FAIL " .. what) end
end
local function has(s, sub) return type(s) == "string" and string.find(s, sub, 1, true) ~= nil end

-- ------------------------------------------------------------ module stubs
package.loaded["scripts.companion"] = {
  DEFAULT = "AI",
  set_context = function() end,
  context = function() return "AI" end,
  names = function() return { "AI" } end,
  require_companion = function() return {} end,
  get = function() return nil end,
}
package.loaded["scripts.events"] = { push = function() end }

-- The step-out guard: stands back unless a test sets `guard`.
--   guard = "raise"  -> the guard itself breaks
--   guard = {..}     -> it ends the job with that result
local guard = nil
package.loaded["scripts.actions.step_out"] = {
  guard = function()
    if guard == "raise" then error("ground scan broke", 0) end
    return guard
  end,
  stop = function() end,
  idle = function() end,
  idle_drop = function() end,
  idle_ok = function() end,
  GROUND_UNREADABLE = "couldn't check the ground under me for acid or fire: ",
}

-- A runner that does one unit of work per tick and never ends by itself
-- (the job is stopped from outside), unless the task asks it to:
--   raise_at = n  -> the tick raises once n units are done
--   fail_at = n   -> the runner ends the job itself with its own result
--   start_raises  -> start begins some work (queues something), then raises
local function make_runner(extra)
  local r = {
    start = function(t)
      t.work = 0
      if t.start_raises then
        t.work = 1
        error("bad input", 0)
      end
    end,
    tick = function(t)
      if t.raise_at and t.work >= t.raise_at then error("tick broke", 0) end
      if t.fail_at and t.work >= t.fail_at then
        return { status = "failed", detail = "runner's own words: stuck after " .. t.work }
      end
      t.work = t.work + 1
      return nil
    end,
  }
  for k, v in pairs(extra or {}) do r[k] = v end
  return r
end

-- reports its work (read-only, totals first); its stop changes the counters
-- (models a cleanup like cancelling queued crafts) and must not change the
-- reported text
local reporting = make_runner({
  progress = function(t)
    if t.work > 0 then return string.format("inserted %d of 10 coal into boiler (2.5, 0.5) %d", t.work, t.work) end
    return nil
  end,
  stop = function(t) t.work = 999 end,
})
local silent = make_runner()                                                  -- no progress hook
local says_nil = make_runner({ progress = function() return nil end })       -- hook knows nothing
local breaks = make_runner({ progress = function() error("progress broke") end }) -- hook raises
local plain = make_runner()

package.loaded["scripts.actions.distribute"] = reporting
package.loaded["scripts.actions.mine"] = silent
package.loaded["scripts.actions.craft"] = says_nil
package.loaded["scripts.actions.repair"] = breaks
package.loaded["scripts.actions.walk"] = plain
package.loaded["scripts.belts"] = { measure = plain }
local build = { place = plain, rotate = plain, set_recipe = plain, set_splitter = plain }
package.loaded["scripts.actions.build"] = build
package.loaded["scripts.actions.transfer"] = { insert = plain, extract = plain }
package.loaded["scripts.actions.configure"] = { set_chest_limit = plain, set_logistic_request = plain,
  set_inserter_filter = plain, set_train_stop = plain }
for _, m in ipairs({ "follow", "refuel", "drive", "build_plan", "deconstruct", "fight", "defend", "build_blueprint",
  "wait_until", "say", "pickup", "vehicle_service" }) do
  package.loaded["scripts.actions." .. m] = plain
end

_G.storage = { tasks = { next_id = 1, records = {}, by_companion = {}, failed_chains = {} } }
_G.game = { tick = 100 }
_G.defines = { shooting = { not_shooting = 0 } }

local tasks = require("scripts.tasks")

local function detail_of(id)
  local rec = storage.tasks.records[id]
  return rec and rec.status, rec and rec.detail
end
local function tick(n)
  for _ = 1, n do
    game.tick = game.tick + 1
    tasks.on_tick()
  end
end
local function clear_lane()
  tasks.cancel({ all = true })
  guard = nil
end
-- a running job after `n` units of work (the cancel comes between two ticks)
local function running(task, n)
  local id = tasks.enqueue({ task = task }).task_id
  tick(n)
  return id
end

local BEFORE = "cancelled while running; before that: inserted 2 of 10 coal into boiler (2.5, 0.5) 2"

-- ---------------------------------------------------- cancel, reporting runner
do
  local id = running({ type = "distribute" }, 2)
  tasks.cancel({ task_id = id })
  local st, d = detail_of(id)
  check(st == "cancelled" and d == BEFORE, "cancel by id: names what it did before (" .. tostring(d) .. ")")
  clear_lane()
end

do
  local id = running({ type = "distribute" }, 2)
  tasks.cancel({ all = true })
  local st, d = detail_of(id)
  check(st == "cancelled" and d == BEFORE, "cancel all: names what it did before (" .. tostring(d) .. ")")
end

do
  local id = running({ type = "distribute" }, 2)
  local new = tasks.enqueue({ task = { type = "say" }, replace = true })
  local st, d = detail_of(id)
  check(st == "cancelled" and d == BEFORE, "replace: the replaced job names what it did before (" .. tostring(d) .. ")")
  check(storage.tasks.records[new.task_id] == nil, "replace: the new job is queued, not cancelled")
  clear_lane()
end

-- read before stop: the stub's stop sets the counter to 999
do
  local id = running({ type = "distribute" }, 2)
  tasks.cancel({ task_id = id })
  local _, d = detail_of(id)
  check(not has(d, "999") and has(d, "inserted 2 of 10"), "progress is read before stop (" .. tostring(d) .. ")")
end

-- ------------------------------------------- cancel, runner that can't tell
for _, case in ipairs({
  { type = "mine", why = "no progress hook" },
  { type = "craft", why = "progress returns nil" },
  { type = "repair", why = "progress raises" },
}) do
  for _, how in ipairs({ "id", "all", "replace" }) do
    local id = running({ type = case.type }, 2)
    if how == "id" then tasks.cancel({ task_id = id })
    elseif how == "all" then tasks.cancel({ all = true })
    else tasks.enqueue({ task = { type = "say" }, replace = true }) end
    local st, d = detail_of(id)
    local want = "cancelled while running; what it already did is not reported for " .. case.type
      .. " — check the game"
    check(st == "cancelled" and d == want, "cancel " .. how .. ", " .. case.why .. ": says it is unknown ("
      .. tostring(d) .. ")")
    clear_lane()
  end
end

-- ------------------------------------------------------- "changes nothing"
local NOTHING = { "walk_to", "follow_player", "wait_until", "say", "measure_belt" }
for _, ty in ipairs(NOTHING) do
  local id = running({ type = ty }, 2)
  tasks.cancel({ task_id = id })
  local st, d = detail_of(id)
  check(st == "cancelled" and d == "cancelled while running", ty .. ": cancelled while running (" .. tostring(d) .. ")")
  check(tasks.changes_nothing(ty) == true, ty .. ": marked as changing nothing")
end

-- the marker list itself: exactly these five; every other runner (and a
-- future one) changes the game
do
  local others = { "mine", "place", "rotate", "set_recipe", "set_splitter", "craft", "insert", "extract", "distribute",
    "keep_fueled", "drive_to", "defend_area", "build_plan", "build_blueprint", "deconstruct", "fight", "pick_up",
    "repair", "service_vehicle", "set_chest_limit", "set_logistic_request", "set_inserter_filter", "set_train_stop" }
  local wrong = {}
  for _, ty in ipairs(others) do
    if tasks.changes_nothing(ty) then wrong[#wrong + 1] = ty end
  end
  check(#wrong == 0, "marker: every other runner changes the game (" .. table.concat(wrong, ", ") .. ")")
  check(tasks.changes_nothing("some_future_job") == false, "marker: an unmarked new runner changes the game")
  -- an unmarked runner without a hook: cancelled like any other game-changer
  local id = running({ type = "set_train_stop" }, 1)
  tasks.cancel({ task_id = id })
  local _, d = detail_of(id)
  check(d == "cancelled while running; what it already did is not reported for set_train_stop — check the game",
    "marker: an unmarked runner without a hook is reported as unknown (" .. tostring(d) .. ")")
end

-- ------------------------------------------------------------ queued jobs
do
  local a = running({ type = "distribute" }, 1)
  local q1 = tasks.enqueue({ task = { type = "mine" } }).task_id
  local q2 = tasks.enqueue({ task = { type = "walk_to" } }).task_id
  tasks.cancel({ task_id = q1 })
  local st, d = detail_of(q1)
  check(st == "cancelled" and d == "cancelled before it started", "queued, cancel by id: before it started ("
    .. tostring(d) .. ")")
  tasks.cancel({ all = true })
  st, d = detail_of(q2)
  check(st == "cancelled" and d == "cancelled before it started", "queued, cancel all: before it started ("
    .. tostring(d) .. ")")
  local _, da = detail_of(a)
  check(has(da, "before that: inserted 1 of 10"), "cancel all: the running one still names its work")

  running({ type = "distribute" }, 1)
  local q3 = tasks.enqueue({ task = { type = "craft" } }).task_id
  tasks.enqueue({ task = { type = "say" }, replace = true })
  st, d = detail_of(q3)
  check(st == "cancelled" and d == "cancelled before it started", "queued, replace: before it started ("
    .. tostring(d) .. ")")
  clear_lane()
end

-- chain-skipped jobs keep their detail
do
  local a = tasks.enqueue({ task = { type = "distribute", fail_at = 1 }, chain = "c1" }).task_id
  local b = tasks.enqueue({ task = { type = "mine" }, chain = "c1" }).task_id
  tick(3)
  local st, d = detail_of(b)
  check(st == "cancelled" and d == "skipped: an earlier step of the same plan failed",
    "chain skip: keeps its detail (" .. tostring(d) .. ")")
  local sa, da = detail_of(a)
  check(sa == "failed" and da == "runner's own words: stuck after 1", "runner's own failed result is unchanged ("
    .. tostring(da) .. ")")
  clear_lane()
end

-- -------------------------------------------------- framework-made failures
do -- start raises: the job counts as not started; its stop undoes what start
   -- began in the same tick, and the detail is the bare error
  local task = { type = "distribute", start_raises = true }
  local id = tasks.enqueue({ task = task }).task_id
  tick(1)
  local st, d = detail_of(id)
  check(st == "failed" and d == "bad input", "start raised: the bare error, no partial-result wording ("
    .. tostring(d) .. ")")
  check(task.work == 999, "start raised: the runner's stop ran in the same tick")
end

do -- a tick that raises after two units of work
  local id = running({ type = "distribute", raise_at = 2 }, 3)
  local st, d = detail_of(id)
  check(st == "failed" and d == "tick broke; before that: inserted 2 of 10 coal into boiler (2.5, 0.5) 2",
    "tick raised: error plus partial result (" .. tostring(d) .. ")")
end

do
  local id = running({ type = "mine", raise_at = 2 }, 3)
  local st, d = detail_of(id)
  check(st == "failed" and d == "tick broke; what it already did is not reported for mine — check the game",
    "tick raised, no hook: error plus unknown (" .. tostring(d) .. ")")
end

do
  local id = running({ type = "walk_to", raise_at = 2 }, 3)
  local st, d = detail_of(id)
  check(st == "failed" and d == "tick broke", "tick raised, changes nothing: just the error (" .. tostring(d) .. ")")
end

do -- the guard itself breaks after two units of work
  local id = running({ type = "distribute" }, 2)
  guard = "raise"
  tick(1)
  local st, d = detail_of(id)
  check(st == "failed" and d == "couldn't check the ground under me for acid or fire: ground scan broke; "
    .. "before that: inserted 2 of 10 coal into boiler (2.5, 0.5) 2",
    "guard error: error plus partial result (" .. tostring(d) .. ")")
  guard = nil
end

do
  local id = running({ type = "craft" }, 2)
  guard = "raise"
  tick(1)
  local st, d = detail_of(id)
  check(st == "failed" and d == "couldn't check the ground under me for acid or fire: ground scan broke; "
    .. "what it already did is not reported for craft — check the game",
    "guard error, hook returns nil: error plus unknown (" .. tostring(d) .. ")")
  guard = nil
end

do -- the guard's own stop uses the same wording
  local id = running({ type = "distribute" }, 2)
  guard = { status = "failed", detail = "standing in spitter acid at (0.5, 0.5); couldn't walk out within 5 s" }
  tick(1)
  local _, d = detail_of(id)
  check(d == "standing in spitter acid at (0.5, 0.5); couldn't walk out within 5 s; before that: inserted 2 of 10 "
    .. "coal into boiler (2.5, 0.5) 2", "guard stop: hazard plus partial result (" .. tostring(d) .. ")")
  guard = nil
end

do
  local id = running({ type = "mine" }, 2)
  guard = { status = "failed", detail = "standing in spitter acid at (0.5, 0.5); couldn't walk out within 5 s" }
  tick(1)
  local _, d = detail_of(id)
  check(d == "standing in spitter acid at (0.5, 0.5); couldn't walk out within 5 s; what it already did is not "
    .. "reported for mine — check the game", "guard stop, no hook: hazard plus unknown (" .. tostring(d) .. ")")
  guard = nil
end

do
  local id = running({ type = "walk_to" }, 2)
  guard = { status = "failed", detail = "standing in spitter acid at (0.5, 0.5); couldn't walk out within 5 s" }
  tick(1)
  local _, d = detail_of(id)
  check(d == "standing in spitter acid at (0.5, 0.5); couldn't walk out within 5 s",
    "guard stop, changes nothing: just the hazard (" .. tostring(d) .. ")")
  guard = nil
end

print(failures == 0 and "\nALL TESTS PASSED" or ("\n" .. failures .. " FAILURES"))
os.exit(failures == 0 and 0 or 1)
