-- Background watch: one slow walk over the force's own buildings per surface
-- that feeds the ALERTS digest (scripts/alerts.lua: how many machines have
-- which problem) and the power early warnings (scripts/power_watch.lua).
--
-- It used to happen inside the agents' calls: every reply carries the ALERTS
-- line, so any call, even reading the chat, went over every building of the
-- surface at once and froze the game for that long. Now a pass costs
-- BUDGET us per tick and publishes its numbers when it is complete; the calls
-- only read the last complete pass.
local vision = require("scripts.vision")
local analyze = require("scripts.analyze")
local power_watch = require("scripts.power_watch")
local slices = require("scripts.slices")

local M = {}

M.BUDGET = 400            -- us per tick, on top of the scan budget
M.PASS_EVERY_TICKS = 120  -- at most one pass per surface in this time
M.WANTED_TICKS = 60 * 60  -- a surface nobody asked about for this long is left alone

-- Types that never have a problem status: most of a factory's entities, so
-- they are not even fetched. Anything not listed here is looked at.
local NEVER = {}
for _, t in ipairs({ "transport-belt", "underground-belt", "splitter", "pipe", "pipe-to-ground", "wall", "gate",
  "straight-rail", "half-diagonal-rail", "curved-rail-a", "curved-rail-b", "legacy-straight-rail",
  "legacy-curved-rail", "elevated-straight-rail", "elevated-half-diagonal-rail", "elevated-curved-rail-a",
  "elevated-curved-rail-b", "rail-ramp", "rail-support", "rail-signal", "rail-chain-signal", "container",
  "logistic-container", "temporary-container", "solar-panel", "entity-ghost", "tile-ghost", "item-request-proxy",
  "character", "character-corpse", "corpse", "rail-remnants", "construction-robot", "logistic-robot", "combat-robot",
  "tree", "resource", "simple-entity", "cliff", "fish", "unit", "unit-spawner", "fire", "stream", "projectile",
  "artillery-projectile", "beam", "sticker", "explosion", "smoke-with-trigger", "particle-source", "item-entity",
  "deconstructible-tile-proxy", "highlight-box", "speech-bubble", "arrow", "spider-leg", "lightning",
  "rocket-silo-rocket", "rocket-silo-rocket-shadow", "cargo-pod", "plant", "asteroid", "segment",
  "segmented-unit" }) do
  NEVER[t] = true
end

-- Same on every machine (from the prototypes), so a plain local may cache it.
local types_cache
local function watched_types()
  if not types_cache then
    local set, list = {}, {}
    for _, p in pairs(prototypes.entity) do
      local t = p.type
      if not NEVER[t] and not set[t] then
        set[t] = true
        list[#list + 1] = t
      end
    end
    table.sort(list)
    types_cache = list
  end
  return types_cache
end

local problem_cache
local function problem_names()
  if not problem_cache then
    problem_cache = {}
    for value, name in pairs(analyze.status_names()) do
      if analyze.PROBLEM_STATUSES[name] and not analyze.WORKING[name] then problem_cache[value] = name end
    end
  end
  return problem_cache
end

local LIST_OF = {}
for _, t in ipairs(power_watch.BURNER_GENERATORS) do LIST_OF[t] = { "burners" } end
for _, t in ipairs(power_watch.FUELED_GENERATORS) do
  LIST_OF[t] = LIST_OF[t] or {}
  table.insert(LIST_OF[t], "generators")
end
LIST_OF["mining-drill"] = { "drills" }
LIST_OF["accumulator"] = { "accumulators" }

local function pass(surface, force, job)
  local acc = job:state("acc", function()
    return { counts = {}, burners = {}, generators = {}, drills = {}, accumulators = {}, poles = {} }
  end)
  local counts, problem = acc.counts, problem_names()
  local known = vision.known_fn(surface, force)
  job:sweep("own", { surface = surface, filter = { force = force, type = watched_types() }, chunk_ok = known, cost = 2,
    visit = function(e)
      local t = e.type
      if t == "electric-pole" then
        local id = e.electric_network_id
        if id and not acc.poles[id] then acc.poles[id] = e end
        return
      end
      local ok, st = pcall(function() return e.status end) -- can raise on some types
      local name = ok and st and problem[st]
      if name then counts[name] = (counts[name] or 0) + 1 end
      local into = LIST_OF[t]
      if into then
        for _, k in ipairs(into) do
          local list = acc[k]
          list[#list + 1] = e
        end
      end
    end })
  job:once("power", 800, function()
    pcall(power_watch.sample, surface, force, acc) -- a failed reading must not hold the counts back
  end)
  return counts
end

local function key(surface, force) return surface.index .. "/" .. force.name end

-- The last complete pass over this surface ({counts, tick}), or nil before
-- the first one is through; keeps the surface on the watch list.
function M.latest(surface, force)
  storage.watch = storage.watch or {}
  local k = key(surface, force)
  local w = storage.watch[k]
  if not w then
    w = { surface = surface, force = force }
    storage.watch[k] = w
  end
  w.wanted = game.tick
  return w.counts and w or nil
end

local function run(w, budget)
  w.mem = w.mem or {}
  if not w.started then w.started = game.tick end
  local status, result = slices.run(w.mem, budget, function(job) return pass(w.surface, w.force, job) end)
  if status == "yield" then return false end
  if status == "ok" then w.counts, w.tick = result, game.tick end
  w.mem, w.last, w.started = nil, w.started, nil -- after an error: try again next round
  return true
end

-- A whole pass right now (tests; far too slow for a call).
function M.refresh(surface, force)
  M.latest(surface, force)
  local w = storage.watch[key(surface, force)]
  w.mem, w.started = nil, nil
  run(w, nil)
end

function M.on_tick()
  local all = storage.watch
  if not all then return end
  local now = game.tick
  -- the pass under way first, else the surface that waited longest
  local best, best_k
  for k, w in pairs(all) do
    if not (w.surface.valid and w.force.valid) then
      all[k] = nil
    elseif w.mem then
      best, best_k = w, k
      break
    elseif now - (w.wanted or 0) <= M.WANTED_TICKS and now - (w.last or -math.huge) >= M.PASS_EVERY_TICKS
      and (not best or (w.last or -1) < (best.last or -1)) then
      best, best_k = w, k
    end
  end
  if best_k then run(best, M.BUDGET) end
end

-- Another mod version: start over with fresh passes.
function M.reset() storage.watch = nil end

return M
