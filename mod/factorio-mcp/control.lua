-- factorio-mcp game side. The MCP server calls the single remote interface
-- factorio_mcp.rpc(method, params_json) over RCON (see docs/PROTOCOL.md).
local state = require("scripts.state")
local rpc = require("scripts.rpc")
local chat = require("scripts.chat")
local companion = require("scripts.companion")
local tasks = require("scripts.tasks")
local perceive = require("scripts.perceive")
local inspect = require("scripts.inspect")
local analyze = require("scripts.analyze")
local overview = require("scripts.overview")
local research = require("scripts.research")
local walk = require("scripts.actions.walk")
local drive = require("scripts.actions.drive")
local equipment = require("scripts.equipment")
local spatial = require("scripts.spatial")
local blueprint = require("scripts.blueprint")
local trains = require("scripts.trains")
local events = require("scripts.events")
local vision = require("scripts.vision")
local stats = require("scripts.stats")
local route = require("scripts.route.api")
local rail_route = require("scripts.rail_route")
local follow = require("scripts.follow")
local status = require("scripts.status")
local warnings = require("scripts.warnings")
local alerts = require("scripts.alerts")
local combat = require("scripts.combat")
local robot_orders = require("scripts.robot_orders")
local resources = require("scripts.resources")
local enemies = require("scripts.enemies")
local logistics = require("scripts.logistics")
local find_items = require("scripts.find_items")
local rail_trace = require("scripts.rail_trace")
local rail_signal = require("scripts.rail_signal")
local distribute = require("scripts.actions.distribute")
local pending = require("scripts.pending")
local slices = require("scripts.slices")
local watch = require("scripts.watch")

local PROTOCOL_VERSION = 6

rpc.register("ping", function()
  return {
    protocol_version = PROTOCOL_VERSION,
    mod_version = script.active_mods["factorio-mcp"],
    factorio_version = script.active_mods["base"],
    space_age = script.active_mods["space-age"] ~= nil,
    tick = game.tick,
    characters = companion.binding_summary(),
  }
end)

-- binding / body. heartbeat is a scoped no-op: every scoped call refreshes
-- the session lease, and the MCP server calls this while idle.
rpc.register("bind", companion.bind)
rpc.register("heartbeat", function() return { tick = game.tick } end)
rpc.register("unbind", companion.unbind)
rpc.register("respawn", companion.spawn)
rpc.register("retire", function()
  tasks.cancel({ all = true })
  storage.tasks.by_companion[companion.context()] = nil
  storage.pending.by_companion[companion.context()] = nil
  return companion.retire()
end)

-- /alerts-threshold: the ALERTS digest's delta thresholds, tunable at runtime
-- by server admins (RCON or in-game console) without a mod release.
do
  local function handler(e)
    local msg = alerts.on_command(e) or "alerts-threshold: no output"
    print(msg) -- console/RCON
    if e and e.player_index then
      pcall(function() game.get_player(e.player_index).print(msg) end)
    end
  end
  local desc = "show or set ALERTS digest delta thresholds: no args = show; N = default for all; " ..
    "<category> N (or 'reset') = one category"
  if not pcall(commands.add_command, "alerts-threshold", desc, handler, { allowed_for_players = false }) then
    commands.add_command("alerts-threshold", desc, handler) -- older API: no admin flag
  end
end

-- chat / events
rpc.register("get_chat", chat.get)
rpc.register("say", chat.say)
rpc.register("get_events", events.get)

-- perception (instant)
rpc.register_sliced("get_state", perceive.get_state)
rpc.register("check_inventory", perceive.check_inventory)
rpc.register("inspect", inspect.inspect)
rpc.register_sliced("analyze_factory", analyze.analyze_factory)
rpc.register_sliced("factory_overview", overview.factory_overview)
rpc.register_sliced("area_report", overview.area_report)
rpc.register_sliced("map_warnings", warnings.map_warnings)
rpc.register("alerts", combat.alerts)
rpc.register_sliced("battle_report", combat.report)
rpc.register_sliced("scan_area", spatial.scan_area)
rpc.register("can_place", spatial.can_place)
rpc.register_sliced("layout_context", spatial.layout_context)
rpc.register_sliced("map_overview", spatial.map_overview)
rpc.register("set_status", status.set)
rpc.register_sliced("trace_belt", require("scripts.belts").trace)
rpc.register("predict_lane", require("scripts.lanes").predict)
rpc.register_sliced("find_buildable_area", spatial.find_buildable_area)
rpc.register("describe_prototype", spatial.describe_prototype)
rpc.register_sliced("production_stats", stats.production_stats)
rpc.register("list_trains", trains.list_trains)
rpc.register("import_blueprint", blueprint.import)
rpc.register("list_blueprints", blueprint.list)
rpc.register("read_blueprint", blueprint.read)
rpc.register("export_blueprint", blueprint.export)
rpc.register("place_blueprint_ghosts", blueprint.place_ghosts)
rpc.register("order_deconstruction", robot_orders.order)
rpc.register("cancel_deconstruction", robot_orders.cancel)
rpc.register_sliced("route_belt", route.route_belt)
rpc.register_sliced("route_pipe", route.route_pipe)
rpc.register("route_rail", rail_route.route_rail)
-- read-only queries (0.3.5)
rpc.register_sliced("resource_report", resources.resource_report)
rpc.register_sliced("enemy_overview", enemies.enemy_overview)
rpc.register("logistic_network", logistics.logistic_network)
rpc.register_sliced("find_items", find_items.find_items)
rpc.register("trace_rail", rail_trace.trace_rail)
rpc.register("plan_rail_signal", rail_signal.plan_rail_signal) -- 0.3.7
rpc.register("plan_distribution", distribute.plan) -- 0.4.0

-- instant actions
rpc.register("start_research", research.start_research)
rpc.register("list_technologies", research.list_technologies)
rpc.register("cancel_research", research.cancel_research)
rpc.register("reorder_research", research.reorder_research)
rpc.register("equip", equipment.equip)
rpc.register("exit_vehicle", drive.exit)
rpc.register("set_train_schedule", trains.set_train_schedule)

-- jobs (multi-tick actions run by tasks.lua)
rpc.register("enqueue", tasks.enqueue)
rpc.register("get_task", tasks.get)
rpc.register("list_tasks", tasks.list)
rpc.register("cancel", tasks.cancel)
-- "reply pending" notes of interrupted tool calls (0.4.0, scripts/pending.lua)
rpc.register("take_pending", function(params)
  return pending.take(companion.context(), params.exclude, tasks.state)
end)
rpc.register("ack_pending", function(params)
  return pending.ack(companion.context(), params.ids, params.dropped)
end)
-- get_chunk and echo are registered inside rpc.lua itself.

remote.add_interface("factorio_mcp", {
  rpc = function(method, params_json)
    rpc.dispatch(method, params_json)
  end,
})

local function initialize()
  state.init()
  slices.reset()
  watch.reset()
  companion.normalize_all()
  pcall(follow.migrate)
  walk.apply_pathfinder_budget()
end

script.on_init(initialize)
script.on_configuration_changed(initialize)
script.on_event(defines.events.on_console_chat, chat.on_console_chat)
-- Periodic housekeeping. script.on_nth_tick keeps ONE handler per interval:
-- a second registration for the same n replaces the first (#78: the combat
-- flush replaced the vision update, so walking explored nothing). So every
-- periodic job goes through every_nth(), which collects the jobs per interval
-- and registers one handler for each, running every job under its own pcall:
-- one failing job must not stop the others.
local nth_jobs = {}
local function every_nth(n, job)
  local list = nth_jobs[n]
  if not list then list = {}; nth_jobs[n] = list end
  list[#list + 1] = job
end
every_nth(120, function() companion.update_map_tag() end)
every_nth(vision.UPDATE_TICKS, function() vision.update(companion.entities()) end)
every_nth(vision.UPDATE_TICKS, function() status.update_labels() end)
every_nth(30, function() events.flush_combat() end)
every_nth(follow.CHECK_TICKS, function(e) follow.on_check(e) end)
for n, list in pairs(nth_jobs) do
  script.on_nth_tick(n, function(e)
    for _, job in ipairs(list) do pcall(job, e) end
  end)
end
script.on_event(defines.events.on_tick, function()
  tasks.on_tick()
  slices.on_tick()
  watch.on_tick()
end)
-- where slices.lua looks for things on a surface
script.on_event(defines.events.on_chunk_generated, slices.on_chunk_generated)
script.on_event({ defines.events.on_surface_deleted, defines.events.on_surface_cleared }, slices.on_surface_removed)
script.on_event(defines.events.on_gui_click, follow.on_gui_click)
script.on_event({ defines.events.on_player_display_resolution_changed, defines.events.on_player_display_scale_changed },
  follow.on_display_changed)
script.on_event(defines.events.on_runtime_mod_setting_changed, function(e)
  if e.setting == "factorio-mcp-pathfinder-budget" then walk.apply_pathfinder_budget() end
end)
follow.register_commands()
script.on_event(defines.events.on_script_path_request_finished, walk.on_path_finished)
-- damage/death handlers check the force inside (2.0 has no "force" event
-- filter preset — it killed control.lua at load): characters get the
-- personal event, other player-force entities the aggregated combat feed
script.on_event(defines.events.on_entity_damaged, events.on_entity_damaged)
script.on_event(defines.events.on_entity_died, events.on_entity_died)
script.on_event(defines.events.on_research_finished, events.on_research_finished)
