-- production_stats: the force's item AND fluid production/consumption on the
-- character's surface over a time window — the same data a player sees in
-- the production statistics window (force-wide, so no fog of war applies).
--
-- params: { window = "5s"|"1m"|"10m"|"1h"|"10h"|"50h"|"250h"|"1000h" (default "1m"),
--           names = {"iron-plate", "water", ...}?  (default: everything seen),
--           kind = "both"|"item"|"fluid"|"electric" (default "both"),
--           top = n? (default 20, max 200),
--           buckets = n? (electric only: timeline steps, default 10, max 30) }
-- Rates are per minute, computed from the window's total count. kind
-- "electric" reads the electric networks' statistics instead (power in kW
-- averaged over the window, per entity name, summed over the surface's
-- networks) and adds a timeline, oldest first, so an outage shows when it
-- started.
local companion = require("scripts.companion")
local slices = require("scripts.slices")

local M = {}

local WINDOWS = {
  ["5s"] = { index = "five_seconds", minutes = 5 / 60 },
  ["1m"] = { index = "one_minute", minutes = 1 },
  ["10m"] = { index = "ten_minutes", minutes = 10 },
  ["1h"] = { index = "one_hour", minutes = 60 },
  ["10h"] = { index = "ten_hours", minutes = 600 },
  ["50h"] = { index = "fifty_hours", minutes = 3000 },
  ["250h"] = { index = "two_hundred_fifty_hours", minutes = 15000 },
  ["1000h"] = { index = "one_thousand_hours", minutes = 60000 },
}

local function round2(v) return math.floor(v * 100 + 0.5) / 100 end

local function window_total(stats, name, category, precision)
  local n = 0
  pcall(function()
    n = stats.get_flow_count({ name = name, category = category, precision_index = precision, count = true })
  end)
  return n
end

local function collect(stats, kind, precision, minutes, wanted, out)
  -- each read of these builds the whole table: once, not once per name
  local input_counts, output_counts = stats.input_counts, stats.output_counts
  local names = {}
  if wanted then
    for _, n in ipairs(wanted) do names[#names + 1] = n end
  else
    local seen = {}
    for n in pairs(input_counts) do if not seen[n] then seen[n] = true; names[#names + 1] = n end end
    for n in pairs(output_counts) do if not seen[n] then seen[n] = true; names[#names + 1] = n end end
  end
  for _, name in ipairs(names) do
    local produced = window_total(stats, name, "input", precision)
    local consumed = window_total(stats, name, "output", precision)
    local total_p = input_counts[name] or 0
    local total_c = output_counts[name] or 0
    if wanted or produced > 0 or consumed > 0 or total_p > 0 or total_c > 0 then
      out[#out + 1] = {
        name = name,
        kind = kind,
        produced_per_min = round2(produced / minutes),
        consumed_per_min = round2(consumed / minutes),
        net_per_min = round2((produced - consumed) / minutes),
        produced_all_time = math.floor(total_p),
        consumed_all_time = math.floor(total_c),
      }
    end
  end
end

-- The engine records no production for script mining (LuaEntity.mine) or for
-- crafting by a character without a player, while it does for a real
-- player's hand-mining and hand-crafting. Record those flows explicitly so
-- the statistics match what a player would see.
function M.record_produced(character, name, count)
  if not (character and character.valid) or count <= 0 then return end
  pcall(function()
    character.force.get_item_production_statistics(character.surface).on_flow(name, count)
  end)
end

local SAMPLES = 300 -- samples per precision window (index 1 = newest)
local function kw(j_per_tick) return math.floor(j_per_tick * 60 / 1000 + 0.5) end

local function electric(c, wname, w, precision, params, job)
  local wanted
  if type(params.names) == "table" and #params.names > 0 then
    wanted = {}
    for _, n in ipairs(params.names) do
      if not prototypes.entity[n] then error("no entity called '" .. tostring(n) .. "'") end
      wanted[n] = true
    end
  end
  local buckets = math.floor(math.max(1, math.min(tonumber(params.buckets) or 10, 30)))
  local acc = job:state("acc", function() return { nets = {}, order = {}, per = {}, tl = {} } end)
  local nets, order = acc.nets, acc.order
  job:sweep("poles", { surface = c.surface, filter = { force = c.force, type = "electric-pole" }, cost = 6, visit = function(p)
    local ok, id = pcall(function() return p.electric_network_id end)
    if ok and id and not nets[id] then
      nets[id] = p
      order[#order + 1] = id
    end
  end })
  local per = acc.per -- name -> { produced = J/tick, consumed = J/tick }
  local tl = acc.tl
  -- what to read: every {network, name, category, field}
  local reads = job:once("reads", 100 + 20 * #order, function()
  local reads = {}
  table.sort(order)
  for b = 1, buckets do tl[b] = { produced = 0, consumed = 0, n = 0 } end
  for b = 1, buckets do
    local n = 0
    for i = 1, SAMPLES do
      if math.floor((SAMPLES - i) * buckets / SAMPLES) == b - 1 then n = n + 1 end
    end
    tl[b].n = n
  end
  for _, id in ipairs(order) do
    local ok, st = pcall(function() return nets[id].electric_network_statistics end)
    if ok and st then
      -- input = energy drawn by consumers, output = energy made by producers
      for name in pairs(st.input_counts or {}) do
        if not wanted or wanted[name] then reads[#reads + 1] = { id, name, "input", "consumed" } end
      end
      for name in pairs(st.output_counts or {}) do
        if not wanted or wanted[name] then reads[#reads + 1] = { id, name, "output", "produced" } end
      end
    end
  end
  return reads
  end)
  job:range("read", 1, #reads, 400, function(k)
    local name, category, field = reads[k][2], reads[k][3], reads[k][4]
    local ok, st = pcall(function() return nets[reads[k][1]].electric_network_statistics end)
    if ok and st then
        local row = per[name] or { produced = 0, consumed = 0 }
        per[name] = row
        local total = 0
        pcall(function()
          total = st.get_flow_count({ name = name, category = category, precision_index = precision, count = false })
        end)
        row[field] = row[field] + (total or 0)
        for i = 1, SAMPLES do
          local v = 0
          pcall(function()
            v = st.get_flow_count({ name = name, category = category, precision_index = precision,
              sample_index = i, count = false })
          end)
          local b = math.floor((SAMPLES - i) * buckets / SAMPLES) + 1
          tl[b][field] = tl[b][field] + (v or 0)
        end
    end
  end)
  local rows, tot_p, tot_c = {}, 0, 0
  for name, v in pairs(per) do
    tot_p, tot_c = tot_p + v.produced, tot_c + v.consumed
    -- an entity without flow in this window only shows when asked for
    if wanted or kw(v.produced) > 0 or kw(v.consumed) > 0 then
      rows[#rows + 1] = { name = name, kind = "electric", produced_kw = kw(v.produced), consumed_kw = kw(v.consumed) }
    end
  end
  table.sort(rows, function(a, b)
    local ra = math.max(a.produced_kw, a.consumed_kw)
    local rb = math.max(b.produced_kw, b.consumed_kw)
    if ra ~= rb then return ra > rb end
    return a.name < b.name
  end)
  local top = math.max(1, math.min(tonumber(params.top) or 20, 200))
  local out = {}
  for i = 1, math.min(#rows, top) do out[i] = rows[i] end
  local timeline = {}
  for b = 1, buckets do
    local t = tl[b]
    local n = math.max(t.n, 1)
    timeline[b] = {
      from_min = w.minutes * (buckets - b + 1) / buckets,
      to_min = w.minutes * (buckets - b) / buckets,
      produced_kw = kw(t.produced / n),
      consumed_kw = kw(t.consumed / n),
    }
  end
  return {
    window = wname, surface = c.surface.name, kind = "electric", networks = #order,
    rows = out, total_rows = #rows,
    totals = { produced_kw = kw(tot_p), consumed_kw = kw(tot_c) },
    timeline = timeline,
  }
end

function M.production_stats(params, job)
  job = slices.job(job)
  local c = job:view(companion.require_companion())
  local wname = params.window or "1m"
  local w = WINDOWS[wname]
  if not w then error("window must be one of 5s, 1m, 10m, 1h, 10h, 50h, 250h, 1000h") end
  local precision = defines.flow_precision_index[w.index]
  local kind = params.kind or "both"
  if kind == "electric" then return electric(c, wname, w, precision, params, job) end
  if kind ~= "both" and kind ~= "item" and kind ~= "fluid" then
    error("kind must be one of both, item, fluid, electric")
  end

  local wanted_items, wanted_fluids
  if type(params.names) == "table" and #params.names > 0 then
    wanted_items, wanted_fluids = {}, {}
    for _, n in ipairs(params.names) do
      if prototypes.fluid[n] then
        wanted_fluids[#wanted_fluids + 1] = n
      elseif prototypes.item[n] then
        wanted_items[#wanted_items + 1] = n
      else
        error("no item or fluid called '" .. tostring(n) .. "'")
      end
    end
  end

  local rows = job:state("rows")
  if kind == "both" or kind == "item" then
    job:once("items", 1500, function() collect(c.force.get_item_production_statistics(c.surface), "item", precision, w.minutes, wanted_items, rows) end)
  end
  if kind == "both" or kind == "fluid" then
    job:once("fluids", 300, function() collect(c.force.get_fluid_production_statistics(c.surface), "fluid", precision, w.minutes, wanted_fluids, rows) end)
  end

  table.sort(rows, function(a, b)
    local ra = math.max(a.produced_per_min, a.consumed_per_min)
    local rb = math.max(b.produced_per_min, b.consumed_per_min)
    if ra ~= rb then return ra > rb end
    return a.produced_all_time > b.produced_all_time
  end)
  local top = math.max(1, math.min(tonumber(params.top) or 20, 200))
  local out = {}
  for i = 1, math.min(#rows, top) do out[i] = rows[i] end
  return { window = wname, surface = c.surface.name, rows = out, total_rows = #rows }
end

return M
