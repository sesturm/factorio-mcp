-- Power early warning: signals that the grid is heading for a collapse,
-- before machines report no-power. Read by alerts.lua (a POWER part on the
-- ambient ALERTS line when a signal is raised or cleared) and by get_state
-- (the active ones, so status/look_around show them).
--
-- Signals, per surface and force:
--   fuel-low        burner generators (boilers, reactors) down to their last
--                   fuel item while still burning — the supply is not
--                   keeping up. Inserter-fed boilers normally hold ~5 coal.
--                   Ones that are already out are no-fuel (map_warnings).
--   fuel-balance    a mined fuel the generators burn (coal): the force's whole
--                   production of it is below its whole consumption (every
--                   use, not only generators) over ten minutes.
--   death-spiral    electric drills on a mined fuel are short of power while
--                   generators burning that fuel run low (fuel-low), ones that
--                   would burn it are out, or its balance is in deficit
--                   (fuel-balance): less power mines less coal, which makes
--                   less power.
--   near-capacity   fueled generators of a network deliver >= 90% of what
--                   the ones with steam/fuel can (five-second average): the
--                   next load tips it.
--   accumulators-low  accumulators under 20% charge and draining.
--
-- Sparse by design: a signal is raised only after its condition held for
-- ENTER_TICKS and cleared only after its clear condition held for EXIT_TICKS
-- (with a hysteresis band between the two), and consumers report
-- transitions, not levels. Samples are taken on demand (when an agent calls)
-- at most every SAMPLE_TICKS and kept in storage, so the latch survives a
-- save/load. Only entities on ground the force has explored or charted are
-- read (fog of war, as the ALERTS counts). A reading that fails is neither
-- raise nor clear: it keeps an active signal and restarts both delays.
local compat = require("scripts.compat")
local vision = require("scripts.vision")

local M = {}

M.SAMPLE_TICKS = 60
M.ENTER_TICKS = 120
M.EXIT_TICKS = 1800

local FUEL_LOW_ITEMS = 1       -- low: at most this many fuel items left
local FUEL_LOW_SHARE = 0.1     -- ... in at least this share of one generator kind
local BALANCE_MARGIN = 0.05    -- deficit must exceed 5% of use ...
local BALANCE_MIN = 10         -- ... and 10 items per ten minutes
local CAP_HIGH, CAP_OK = 0.9, 0.8
local ACC_LOW, ACC_OK = 0.2, 0.3

M.ORDER = { "death-spiral", "fuel-low", "fuel-balance", "near-capacity", "accumulators-low" }

local BURNER_GENERATORS = { "boiler", "reactor", "burner-generator" }
local FUELED_GENERATORS = { "generator", "burner-generator", "fusion-generator" }

local function pct(x) return math.floor(x * 100 + 0.5) end

local function mw(j_per_tick)
  local kw = j_per_tick * 60 / 1000
  if kw >= 1000 then return string.format("%.1f MW", kw / 1000) end
  return string.format("%d kW", math.floor(kw + 0.5))
end

local function plural(n, word)
  if n == 1 then return n .. " " .. word end
  return n .. " " .. word .. "s"
end

-- resource name -> item names it yields; prototypes don't change at runtime.
local mined_cache
local function mined_items()
  if mined_cache then return mined_cache end
  local out = {}
  pcall(function()
    for name, p in pairs(prototypes.get_entity_filtered({ { filter = "type", type = "resource" } })) do
      local mp = p.mineable_properties
      for _, prod in ipairs((mp and mp.products) or {}) do
        if prod.type == "item" then
          out[name] = out[name] or {}
          out[name][prod.name] = true
        end
      end
    end
  end)
  mined_cache = out
  return out
end

local function burning_name(b)
  local cb = b.currently_burning
  if type(cb) ~= "table" then return nil end
  local n = cb.name
  if type(n) == "table" then n = n.name end
  return type(n) == "string" and n or nil
end

local function known(surface, force, filter)
  filter.force = force
  return vision.filter_known(surface.find_entities_filtered(filter), surface, force)
end

-- Raw readings: { [signal] = { raw = bool, clear = bool, detail = string? } },
-- or { failed = true } when the signal could not be read.
local function measure(surface, force, st)
  local out = {}

  -- burner generators and their fuel
  local fuels = {}
  local kinds = {} -- name -> { fueled = n, low = n, low_fuels = { item = true } }
  local empty = {} -- name -> { n = generators with no fuel at all, cats = their fuel categories }
  local scan_ok = pcall(function()
    for _, e in ipairs(known(surface, force, { type = BURNER_GENERATORS })) do
      local okb, b = pcall(function() return e.burner end)
      if okb and b then
        local n = 0
        local has = {}
        for _, it in ipairs(b.inventory.get_contents()) do
          n = n + (it.count or 0)
          fuels[it.name] = true
          has[it.name] = true
        end
        local cb = burning_name(b)
        if cb then
          fuels[cb] = true
          has[cb] = true
        end
        local burning = (b.remaining_burning_fuel or 0) > 0
        if n > 0 or burning then
          local k = kinds[e.name] or { fueled = 0, low = 0, low_fuels = {} }
          kinds[e.name] = k
          k.fueled = k.fueled + 1
          -- an idle generator holding its last item is not using it up
          if burning and n <= FUEL_LOW_ITEMS then
            k.low = k.low + 1
            for item in pairs(has) do k.low_fuels[item] = true end
          end
        else
          local x = empty[e.name]
          if not x then
            local okc, cats = pcall(function() return b.fuel_categories end)
            x = { n = 0, cats = okc and cats or {} }
            empty[e.name] = x
          end
          x.n = x.n + 1
        end
      end
    end
  end)
  local low_parts, fuel_raw = {}, false
  local low_by_fuel = {} -- item -> { generator kinds over the fuel-low share that run low on it }
  local names = {}
  for name in pairs(kinds) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local k = kinds[name]
    if k.low > 0 then
      low_parts[#low_parts + 1] = string.format("%d of %d %s", k.low, k.fueled, name .. (k.fueled == 1 and "" or "s"))
      if k.low >= math.max(1, math.ceil(k.fueled * FUEL_LOW_SHARE)) then
        fuel_raw = true
        for item in pairs(k.low_fuels) do
          low_by_fuel[item] = low_by_fuel[item] or {}
          table.insert(low_by_fuel[item], name .. "s")
        end
      end
    end
  end
  if scan_ok then
    out["fuel-low"] = {
      raw = fuel_raw,
      clear = not fuel_raw,
      detail = fuel_raw and (table.concat(low_parts, "; ") .. " down to their last fuel item") or nil,
    }
  else
    out["fuel-low"] = { failed = true }
  end

  -- balance of the mined fuels the generators burn
  local mined = mined_items()
  local mined_fuels = {}
  for _, items in pairs(mined) do
    for item in pairs(items) do
      if fuels[item] then mined_fuels[item] = true end
    end
  end
  local bal_raw, bal_clear, bal_detail = false, true, nil
  local deficit_fuels = {} -- item -> true when its deficit raises fuel-balance
  local bal_ok = scan_ok and pcall(function()
    local stats = force.get_item_production_statistics(surface)
    local prec = defines.flow_precision_index.ten_minutes
    local list = {}
    for item in pairs(mined_fuels) do list[#list + 1] = item end
    table.sort(list)
    local parts = {}
    for _, item in ipairs(list) do
      local made = stats.get_flow_count({ name = item, category = "input", precision_index = prec, count = true }) or 0
      local used = stats.get_flow_count({ name = item, category = "output", precision_index = prec, count = true }) or 0
      local deficit = used - made
      if used > 0 and deficit >= math.max(BALANCE_MIN, used * BALANCE_MARGIN) then
        bal_raw = true
        deficit_fuels[item] = true
        parts[#parts + 1] = string.format("%s %d mined vs %d used in 10 min (%+d/min)",
          item, math.floor(made + 0.5), math.floor(used + 0.5), -math.floor(deficit / 10 + 0.5))
      end
      if deficit > 0 then bal_clear = false end
    end
    if #parts > 0 then bal_detail = table.concat(parts, "; ") end
  end)
  out["fuel-balance"] = bal_ok and { raw = bal_raw, clear = bal_clear and not bal_raw, detail = bal_detail }
    or { failed = true }

  -- death spiral: electric drills on a fuel short of power while the
  -- generators burning that fuel run low on it, it is used faster than
  -- mined, or the generators that would burn it are already out (the
  -- spiral's end: hand-feeding is the way out). Judged per fuel.
  local enames = {}
  for name in pairs(empty) do enames[#enames + 1] = name end
  table.sort(enames)
  -- the empty generators that would burn this item
  local function out_for(item)
    local parts = {}
    local okp, proto = pcall(function() return prototypes.item[item] end)
    if not (okp and proto) then return parts end
    local okv, v = pcall(function() return proto.fuel_value end)
    if not (okv and type(v) == "number" and v > 0) then return parts end
    for _, name in ipairs(enames) do
      if compat.burner_accepts(empty[name].cats, proto) then
        parts[#parts + 1] = plural(empty[name].n, name) .. (empty[name].n == 1 and " is" or " are")
      end
    end
    return parts
  end
  -- a fuel that is short: generators run low on it, its balance is in
  -- deficit, or empty generators would burn it
  local function is_short(item)
    return low_by_fuel[item] ~= nil or deficit_fuels[item] or #out_for(item) > 0
  end
  local spiral_raw, spiral_detail = false, nil
  local spiral_ok = scan_ok and bal_ok
  if spiral_ok and (fuel_raw or bal_raw or #enames > 0) then
    spiral_ok = pcall(function()
      local starving, total, fuel = 0, 0, nil
      for _, e in ipairs(known(surface, force, { type = "mining-drill" })) do
        local okt, target = pcall(function() return e.mining_target end)
        local yields = okt and target and mined[target.name]
        local hit
        for item in pairs(yields or {}) do
          if is_short(item) then hit = item end
        end
        if hit and e.burner == nil then
          total = total + 1
          local s = e.status
          if s == defines.entity_status.low_power or s == defines.entity_status.no_power then
            starving = starving + 1
            fuel = fuel or hit
          end
        end
      end
      if starving > 0 then
        spiral_raw = true
        local why
        if low_by_fuel[fuel] then
          why = "the " .. table.concat(low_by_fuel[fuel], "/") .. " run low on it"
        elseif #out_for(fuel) > 0 then
          why = table.concat(out_for(fuel), " and ") .. " out of fuel"
        else
          why = "it is used faster than mined"
        end
        spiral_detail = string.format("%s of %d on %s short of power while %s; "
          .. "less power mines less fuel: hand-feed the boilers or cut load",
          plural(starving, "electric drill"), total, fuel, why)
      end
    end)
  end
  out["death-spiral"] = spiral_ok and { raw = spiral_raw, clear = not spiral_raw, detail = spiral_detail }
    or { failed = true }

  -- fueled generators at their capacity, per electric network
  local cap_raw, cap_clear, cap_detail = false, true, nil
  local cap_ok = pcall(function()
    -- Generators without steam or fuel can't deliver: they are left out of
    -- the capacity (else idle turbines hide an overload of the engines).
    local starved = { [defines.entity_status.no_input_fluid or -1] = true, [defines.entity_status.no_fuel or -1] = true }
    local nets = {} -- id -> { cap = J/tick, names = {}, idle = n }
    for _, g in ipairs(known(surface, force, { type = FUELED_GENERATORS })) do
      local okid, id = pcall(function() return g.electric_network_id end)
      local okc, j = pcall(function() return g.prototype.get_max_energy_production(g.quality) end)
      if okid and id and okc and j and j > 0 then
        local n = nets[id] or { cap = 0, names = {}, idle = 0 }
        nets[id] = n
        n.names[g.name] = true
        local oks, st = pcall(function() return g.status end)
        if oks and starved[st] then n.idle = n.idle + 1 else n.cap = n.cap + j end
      end
    end
    if next(nets) == nil then return end
    local poles = {}
    for _, p in ipairs(surface.find_entities_filtered({ force = force, type = "electric-pole" })) do
      local okid, id = pcall(function() return p.electric_network_id end)
      if okid and id and nets[id] and not poles[id] then poles[id] = p end
    end
    local worst
    for id, n in pairs(nets) do
      local p = poles[id]
      if p then
        local stats = p.electric_network_statistics
        local prod = 0
        for name in pairs(n.names) do
          prod = prod + (stats.get_flow_count({ name = name, category = "output",
            precision_index = defines.flow_precision_index.five_seconds, count = false }) or 0)
        end
        local ratio = n.cap > 0 and prod / n.cap or 0
        if not worst or ratio > worst.ratio then
          worst = { ratio = ratio, prod = prod, cap = n.cap, names = n.names, idle = n.idle }
        end
      end
    end
    if not worst then return end
    if worst.ratio >= CAP_HIGH then
      cap_raw = true
      local gn = {}
      for name in pairs(worst.names) do gn[#gn + 1] = name end
      table.sort(gn)
      cap_detail = string.format("%s deliver %s of %s (%d%%)%s: %s",
        table.concat(gn, "/"), mw(worst.prod), mw(worst.cap), pct(worst.ratio),
        worst.idle > 0 and string.format(" with %d without steam or fuel", worst.idle) or "",
        worst.ratio >= 0.99 and "no headroom left (more load means a power shortage)" or "the next load tips the grid")
    end
    cap_clear = worst.ratio < CAP_OK
  end)
  out["near-capacity"] = cap_ok and { raw = cap_raw, clear = cap_clear and not cap_raw, detail = cap_detail }
    or { failed = true }

  -- accumulators
  local acc_raw, acc_clear, acc_detail = false, true, nil
  local acc_ok = pcall(function()
    local energy, size, n = 0, 0, 0
    for _, a in ipairs(known(surface, force, { type = "accumulator" })) do
      energy = energy + (a.energy or 0)
      size = size + (a.electric_buffer_size or 0)
      n = n + 1
    end
    local prev = st.acc_energy
    st.acc_energy = size > 0 and energy or nil
    if size <= 0 then return end
    local frac = energy / size
    local falling = prev ~= nil and energy < prev
    if frac < ACC_LOW and falling then
      acc_raw = true
      acc_detail = string.format("%s at %d%% charge and draining", plural(n, "accumulator"), pct(frac))
    end
    acc_clear = frac >= ACC_OK
  end)
  out["accumulators-low"] = acc_ok and { raw = acc_raw, clear = acc_clear and not acc_raw, detail = acc_detail }
    or { failed = true }

  return out
end

local function state(surface, force)
  storage.power_watch = storage.power_watch or {}
  local key = surface.index .. "/" .. force.name
  local st = storage.power_watch[key]
  if type(st) ~= "table" then
    st = { signals = {} }
    storage.power_watch[key] = st
  end
  return st
end

local function sample(surface, force)
  local st = state(surface, force)
  if st.tick and game.tick - st.tick < M.SAMPLE_TICKS then return st end
  st.tick = game.tick
  local readings = measure(surface, force, st)
  for _, sig in ipairs(M.ORDER) do
    local r = readings[sig]
    local s = st.signals[sig] or { active = false }
    st.signals[sig] = s
    if r.failed then
      -- unknown: neither a raise nor a clear; both delays start over
      s.since_true, s.since_clear = nil, nil
    else
      if r.raw then
        s.since_true = s.since_true or game.tick
        s.detail = r.detail or s.detail
      else
        s.since_true = nil
      end
      if r.clear then s.since_clear = s.since_clear or game.tick else s.since_clear = nil end
    end
    if not s.active and s.since_true and game.tick - s.since_true >= M.ENTER_TICKS then
      s.active = true
    elseif s.active and s.since_clear and game.tick - s.since_clear >= M.EXIT_TICKS then
      s.active = false
      s.detail = nil
    end
  end
  return st
end

-- The active signals in report order: { { signal = name, detail = text } }.
-- Never raises; on an internal error it returns what it knew before.
function M.active(surface, force)
  local out = {}
  pcall(function()
    local st = state(surface, force)
    pcall(sample, surface, force)
    for _, sig in ipairs(M.ORDER) do
      local s = st.signals[sig]
      if s and s.active then out[#out + 1] = { signal = sig, detail = s.detail or "" } end
    end
  end)
  return out
end

return M
