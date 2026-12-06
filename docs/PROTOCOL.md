# Protocol v6: MCP server ↔ game mod

`ping` returns `protocol_version: 6`. The MCP server refuses to bind when the versions differ.

## Transport

Every call is one RCON command:

```
/silent-command remote.call("factorio_mcp","rpc","<method>","<params as escaped JSON string>")
```

- **Params:** always a JSON **string**; the server escapes `\` and `"`.
- **Replies:** the mod answers on the same RCON response with `rcon.print(json)`.
- **One reply per command:** the client sends one command, then reads packets until the one carrying that command's id; that packet is the whole reply (Factorio 2.0.77 does not split replies — measured up to 1 MB). It never pipelines. Replies can come back out of order while a player is connected, so Agentic-Factorio's sentinel trick (a no-op sent right after each command, whose reply marks the end) is not used: with a player online it returned empty replies for state-changing calls such as `bind`.
- **Errors:** runtime Lua errors outside the mod's `pcall` come back as `Cannot execute command. Error: …` (the bridge reports it as an invalid envelope).

### Envelope

```jsonc
{ "ok": true, "data": { ... } }
{ "ok": false, "error": "human-readable message" }     // Lua file:line prefixes are stripped
{ "ok": true, "data": { ... }, "alerts": "ALERTS: no-power 38 (+38 since your last call)" }  // optional, 0.2.19+
```

**Chunking:** a reply over 3400 bytes is stored mod-side, and the first part comes back as `{ok, chunked: true, id, parts, data}`. The server then fetches parts 2..N with `get_chunk {id, part}`. Stored parts expire after 5 minutes.

### Ambient alerts (0.2.19+)

Every scoped response — success or error — except `heartbeat` carries an optional `alerts` string: a one-line digest of the character's force warning counts (the `map_warnings` classification), delta-based against that character's last-seen counts per surface (`storage.alert_seen`). Steady state carries nothing; the first-ever response on a surface is a silent baseline. `heartbeat` is exempt so the 20-second keepalive never consumes a delta the agent hasn't been shown yet. The counts themselves are shared and cached mod-side for 30 ticks. The client appends the line to every tool result (every tool, inbox or not, and to tool errors), turning any call — walk, scan, placement — into an alert surface. Against mods < 0.2.19 the field is absent and the client stays silent.

**Back-pressure (0.2.20):** `waiting_for_space_in_destination` never triggers the line — it is the expected state while the fleet builds — and rides as a trailing summary count (`..., waiting-for-space-in-destination 132`) only when the line fires for other reasons and the count is nonzero. Every other category fires at `|Δ| >= its threshold`: default `storage.alerts_config.min_delta` (1), per-category overrides in `.by_category`. Tunable at runtime, no mod release: the `/alerts-threshold` console command (server admins / RCON) — no args shows, `N` sets the default, `<category> N` (or `reset`) sets one category.

**Power early warning (0.3.8):** `POWER <signal>: <detail>` parts lead the line when a power signal is raised, `POWER <signal> cleared` when it is cleared (`scripts/power_watch.lua`; same silent first-response baseline, per character and surface in `storage.alert_power_seen`). Signals, per surface and force (own entities on explored or charted ground only): `fuel-low` (burner generators — boilers, reactors — down to their last fuel item while still burning, in at least 10% of one kind; empty ones are `no-fuel`), `fuel-balance` (for a mined fuel the generators burn, the force's total production of that item against its total consumption over ten minutes — every use counts, not only the generators — deficit ≥ max(10, 5% of use)), `death-spiral` (electric drills on a mined fuel short of power while that fuel is short: generators burning it are `fuel-low` on it, its deficit meets the `fuel-balance` threshold, or generators that would burn it are out of fuel; a smaller negative balance alone does not count), `near-capacity` (fueled generators of a network deliver ≥ 90% of what the ones with steam/fuel can, five-second average; clears under 80%), `accumulators-low` (under 20% and draining; clears at 30%). A signal is raised after its condition held for 2 s and cleared after its clear condition held for 30 s; samples are taken on demand, at most once a second, so a flapping condition never floods the line. A reading that fails is neither a raise nor a clear (an active signal stays, both delays restart). The baseline is saved only once the digest is built, and only a session that holds the character gets (and consumes) its digest. `get_state` carries the active ones as `power_warnings: [{signal, detail}]` (shown by `status` and `look_around`). Details never contain `, ` (the digest separator).

**Tool gating (client, 0.2.19+):** the MCP server holds back tools whose `TOOL_MIN_MOD` entry exceeds the live server's mod version (learned at bind, or probed characterless via `ping` when tools are listed before a bind; unknown version → everything advertised, as before). A gated tool called anyway fails with an honest version message instead of the mod's `unknown task type` (which now names the running mod version).

## Scoping and binding

Every method except `ping`, `echo`, `get_chunk` and `bind` must carry `companion` (the character name) and `session` (the MCP instance's token). The mod checks that this session holds the binding, then refreshes the lease. Calls from anything else fail with `this MCP session does not hold character …`.

| Method | Params | Result |
|---|---|---|
| `bind` | `{name, session, takeover?}` | Claims the character. Refused if another session called within 60 s, unless `takeover: true`. The MCP server reuses the token of its own ended predecessor (same machine, server and character), so a restart binds at once. Spawns the body at the force spawn point if missing (freeplay `created_items` kit on first creation). Returns `{name, position, surface, already_existed, took_over, kit?}` |
| `heartbeat` | — | No-op that refreshes the lease. The server sends it every 20 s |
| `unbind` | — | Releases the binding and leaves the body in the world. Sent on shutdown |
| `respawn` | — | New body after death (freeplay `respawn_items` kit) |
| `retire` | — | Removes the character entirely: body with inventory, jobs, binding. Used for test cleanup |

## Perception (instant)

All results are filtered by fog of war (`scripts/vision.lua`):
- **KNOWN:** chunks explored by the force's agent characters (5×5 chunks around each), or charted by the force.
- **VISIBLE:** within 32 tiles of any force member, or in a radar-visible chunk.

| Method | Notes |
|---|---|
| `get_state {radius≤80}` | The character, other agent characters, players, resource patches and trees (known ground), own buildings with status histograms, visible enemies, research, power, top production, `explored_chunks` |
| `check_inventory` | Own inventory and equipment. Keys are `name`, or `name@quality` for non-normal quality |
| `inspect {position} \| {targets≤16}` | Target must be known. Entities of other forces must be visible. The result carries `last_changed` ("what by whom (job #N) at tick T") when a job of this mod last placed, rotated or re-reciped the entity — the fleet shares one force, so that is the audit note for a machine found facing the wrong way. Rails are floor: a locomotive, wagon or car standing on them wins the point (as for insert/extract, deconstruct and the scan/layout "what stands here", which also name only what the force may perceive; a hand `deconstruct` at a point stays bound to it and fails if the picked car drives off first); rolling stock carries `train` = `{id, carriages, position, state, manual}` (`position` 1 = front; same `id` = coupled), and its `direction` comes from its orientation (the engine reports 0 for rolling stock) |
| `analyze_factory {radius}` | Own machines on known ground, grouped by problem |
| `map_warnings` | Every own-force entity on charted ground with a problem status — the map screen's warning icons — grouped by problem with positions (nearest first, at most 60 per group, `more` counts the rest). Same problem classification as `analyze_factory`. Optional (0.3.7, reply unchanged without them): area `x1,y1,x2,y2` or `x,y,radius` (distances then from its centre, reply echoes `area`); `group` = one problem name, only that group, the rest as counts in `others`; `offset`/`limit` page its positions (limit 0 = counts only, max 500; echoed as `limit`, the group carries `offset`); `cell` = tiles (8–1024), each group gets `cells` [{x1,y1,x2,y2,count}] busiest first, at most 40 plus `cells_more` |
| `alerts` | The game's alert panel, read through any connected player of the force (in 2.0 alerts live on players; the panel is force-wide information the human player watches). Grouped by alert type with each alert's target/position and the tick it was raised. Headless fallback: `battle_report` |
| `battle_report {recent_s≤600}` | Battlefield snapshot: own-force entities below max health (worst first, at most 30), turrets with an empty ammo inventory, enemy clusters on charted ground (position-clustering; distance to the nearest own-force entity, closest threat first, at most 10), and recent combat events from the event log |
| `scan_area {center?, radius≤120}` | ASCII grid; unknown tiles are `?`. Below the grid: every inserter with its direction and what it picks from / drops into, and every mining drill with the one tile it outputs onto and what stands there (drills with an empty output tile or no minable resources first) |
| `can_place {item, position, direction} \| {placements≤24}` | Position must be known |
| `find_buildable_area {width, height, near, max_distance}` | Known ground only |
| `describe_prototype {names≤10}` | Static prototype data |
| `production_stats {window, names?, kind?, top?, buckets?}` | Force item and fluid flows on the character's surface. `window` ∈ 5s, 1m, 10m, 1h, 10h, 50h, 250h, 1000h. Returns `produced_per_min`, `consumed_per_min`, `net_per_min` and all-time totals. `kind="electric"` (0.3.8) reads the electric networks instead: rows `{name, produced_kw, consumed_kw}` per entity (average over the window, summed over the surface's networks; `names` are entity names and then also restrict `totals` and `timeline` to those entities), `networks`, `totals`, and `timeline` — `buckets` (default 10, max 30) steps `{from_min, to_min, produced_kw, consumed_kw}`, oldest first |
| `list_technologies {status?, search?}` | Every technology for the force: internal name (exactly what `start_research` takes), display label, status (researched / in-progress / queued / available / trigger / locked), prerequisites (missing ones named), the total research bill per science pack, and per-unit time at one speed-1 lab (derived as unit energy / 60). `status` filters (default `available` — the unlocked-but-unresearched set), `search` is a name substring; the live research queue in order ([1] = in progress) is always included |
| `list_trains`, `list_blueprints`, `read_blueprint`, `import_blueprint {string}` | Blueprints: only ones the character carries, or export strings |
| `export_blueprint {area: [{x,y},{x,y}]}` | Own buildings in a known area of at most 200×200 tiles. Returns `{string, entity_counts, total_entities, size, anchor}` |
| `get_chat {since_id}` | Everything after the cursor except this character's own lines. Agent lines have `bot: true` |
| `get_events {since_id}` | Events for this character plus force-wide ones (`job_done`, `job_failed`, `attacked`, `died`, `research_finished`, `supply_warning`, `under_attack`, `destroyed`, `craft_cancelled`). Combat: character damage is throttled to one `attacked` per 5s; other force entities' damage is aggregated into one force-wide `under_attack` per 5s window (worst first), and a force entity's death pushes `destroyed` immediately with the cause |

| `route_belt {from, to, belt?, allow_underground?, clear_obstacles?, margin?, avoid?, planned_belts?, through_inserters?, replace_queue?}` | Plans one belt line on known ground (see `scripts/route/`). An endpoint is `{x, y, direction?, port}` with `port` ∈ `tile`, `drop`, `pickup`, `belt` or `fluid` (inserter/drill drop tile, inserter pickup tile, join an existing belt). `allow_underground` nil means: if carried or the recipe is enabled. The search box is the endpoints' bounding box plus `margin` (2–40), at most 160 tiles a side. Never builds over a belt that is not part of the route (built, ghost, queued in a build job of a character of the caller's force with a body on the same surface, or planned; `replace_queue=true` ignores the caller's own queued jobs; refusals don't describe belts on unexplored ground). Returns `steps [{item, x, y, direction, underground_type?}]`, `bill`, `missing`, `unavailable`, `mine_first` (trees and rocks on the path), `effects` (what joining the target belt does, belts passed underneath), `warnings` and `overbuild` (steps on a tile where a belt already is; mod 0.3.8), `length`, `turns`, `underground_pairs`, `expansions`. No side effects: the MCP server turns the steps into mine and `build_plan` jobs when `build=true` |
| `route_pipe {…, fluid?, max_expansions?}` | The same for pipes and pipe-to-ground. A pipe connects only to foreign fluid connections that hold the route's fluid; other fluids and empty lines (fluid unknown) are never touched, so fluids don't mix. `fluid` defaults to the fluid found at the endpoints; an endpoint on an own fluid entity (`tile` or `fluid` port) joins it at any free connection that may carry that fluid. Also returns `fluid`; the key is omitted when the route's fluid is unknown. Errors name the blocked or foreign-touching endpoint tile, the foreign lines in the way, or the spent search budget (0.3.7) |
| `route_rail {waypoints, mode?, train_stop?}` (0.3.4) | A rail line along waypoints (odd x/y, legs along x or y, 90° corners; `scripts/rail_geometry.lua`). `mode` `plan` (default) only checks; `ghosts` places entity-ghosts and marks trees/rocks, all or nothing. `train_stop` `none`/`start`/`end`/`both`. Returns `placements [{entity, item, count, x, y, direction, kind, leg?, corner?, at?, status}]` with `status` ∈ `free`, `fell`, `blocked`, `built`, `ghost`; `counts` per entity, `bill`, `missing`, `unavailable`, `trees`, `blocked` (strings), `corners`, `legs`; in ghost mode also `placed`, `failed`, `trees_marked`, `refused` and the robot coverage. The MCP server turns `free`/`fell` placements into `build_plan` jobs for the hand build (entity steps; a step consumes the entity's `items_to_place_this` count) |

Read-only queries (0.3.5). Area parameters: a rectangle `{x1, y1, x2, y2}` or a circle `{x?, y?, radius?}` (centre defaults to the character):
| Method | Notes |
|---|---|
| `resource_report {area, name?}` | Resource entities in known chunks only, grouped per resource into connected fields (ore tiles within 3 tiles, oil wells within 40). Per field `{name, kind, tiles, amount, center, bbox, distance, drills, cut}`; fluids also `wells, yield_pct, per_s` (at mining speed 1). `drills` = own mining drills whose `mining_target` lies on the field; `cut` = the field reaches the area edge. Plus `totals`, `known_chunks`, `unknown_chunks`. Default circle 64, max radius 500 / side 1000 |
| `enemy_overview {area}` | Spawners and worms on known ground (as the map shows them), units only where visible (`vision.filter_visible`). Nests = spawner/worm clusters (20 tiles); units within 40 tiles of a nest belong to it, the rest form `roaming` groups. Per nest `{center, bbox, spawners, worms (with range), units, unit_count, units_visible, worm_range_max, distance_character, distance_spawn, nearest_own}`; name lists sorted spawners → worms → units, strongest (prototype max health) first. Plus `evolution`, `peaceful`, `expansion`, `worm_ranges`, `weapons` (gun/laser/flamethrower turret, tank cannon, artillery: prototype ranges). Default circle 320, max 1000 |
| `logistic_network {x?, y?}` | All networks of the force on the surface, or the one covering x, y. Per network `{id, cells, roboports, mobile_cells, area, construction {all, available}, logistic {all, available}, storage {mode → {chests, total, items}}, requests [{item, requested, have, incoming, missing, requesters, in_network, owners}], requesters}`. Requests from compiled filters or the active logistic sections; `missing` = requested − have − on the way |
| `find_items {name, area?}` | Every own container, crafter (input/output apart), lab, fuel slot, turret, wagon, vehicle, roboport, inserter hand, own character, plus item-entities on known ground. Belts merge into runs (adjacent tiles). `{item, total, by_kind, places [{kind, name, x, y, count, tiles?, bbox?, owner?}], place_count, more, searched}`, biggest first (40 shown). Default the whole surface |
| `plan_rail_signal {x, y, travel, chain?}` (0.3.7) | Where a rail/chain signal goes beside the straight N-S or E-W rail nearest x, y for trains travelling `travel` (0/4/8/12): right-hand side, 1.5 tiles from the centre line, facing travel + 8. Read-only. `{entity, item, x, y, direction, side, travel, rail, have, craftable, status (free/fell/built/blocked), reason?, suggest?, opposite?}`; `fell` only where the signal rules allow the spot (else `blocked` with the rule and a suggested spot); the spot must be known ground, nearby rails and signals count only where perceivable; the server builds it as a `build_plan` step. |
| `trace_rail {x, y}` | Follows `get_connected_rail` from the rail nearest x, y (≤ 4 tiles) through every connection. `{start, pieces, counts, bbox, ends [{x, y, rail, gap?}], branches, stops, signals, chain_signals, trains}`; `gap` = another rail within 6 tiles of an open end that isn't connected |

## Instant actions

`say {text}`, `start_research {technology}`, `cancel_research {technology}`, `equip {gun?, ammo?, armor?, armor_equipment?, unequip?}` (0.3.5: `armor_equipment {item: count}` goes into the worn armor's grid via `grid.put`, `unequip: ["armor_equipment"]` empties it; the reply carries `grid {equipment, shield, max_shield, battery_mj, battery_capacity_mj, solar_kw}`), `reorder_research {queue}` (0.3.5: writes the whole queue; every name is validated first — unknown, researched, trigger, disabled, duplicate, prerequisite neither researched nor earlier — and any refusal changes nothing; the research in progress stays at the head when the list omits it; returns `{queue, current, kept_current?, removed?, dropped?, note?}`), `exit_vehicle`, `set_train_schedule {train_id, stops}` (each stop `{station, wait?}` or, 0.3.7, `{station, conditions [{type, seconds?, item?, compare?, count?, join?}]}`; types full, not_full, empty, not_empty, time, inactivity, item_count, fluid_count, passenger_present, passenger_not_present, fuel_full; `join` and/or ties to the previous condition, AND binds tighter; the reply carries `schedule` = one readable line per stop; 0.3.8 keeps the train's interrupts across the write and adds `interrupts` (kept), `interrupts_lost` (the game refused them back) or `interrupts_unknown` (they could not be read first)).

Robot orders (0.3.3), like a player with a deconstruction planner in map view — no reach limit, no planner item, explored ground only, own force only:
- `order_deconstruction {targets?: [{x,y}], area?: {center, radius≤32}, allow_power_cut?, include_natural?}` marks the own building covering each target point and/or every own building in the area (at most 1000, nearest first) with `order_deconstruction`; trees and rocks only with `include_natural`. Power guard as in the hand `deconstruct` job, over the whole selection: a pole goes only if its removal cuts nothing that stays (poles that only feed marked buildings peel off); a single guarded point raises an error, otherwise guarded poles come back in `kept`. Returns `{marked, already, by_name, kept, missed, refused, unexplored, truncated, outside_count, outside, construction_robots, available_robots}` — `outside` are targets no construction area of a logistic network covers (robots won't come), the robot counts are those of the covering networks.
- `cancel_deconstruction {targets?, area?, include_natural?}` takes the marks back. Returns `{cancelled, by_name, missed, unexplored, truncated}`.

## Jobs

| Method | Params | Result |
|---|---|---|
| `enqueue` | `{task, replace?, quiet?, chain?}` | `{task_id, cancelled?}` |
| `get_task` | `{task_id}` | `{status, detail, type}` for **own** jobs only. Status is one of queued, running, done, failed, cancelled |
| `list_tasks` | `{limit?}` | Own `active`, `queued`, and `recent` (finished within 5 minutes) |
| `cancel` | `{task_id}` or `{all: true}` | Own jobs only; cancelling another character's job raises an error |

Each character has one lane, a FIFO queue plus the active job, and lanes tick in parallel.
- **`replace`** cancels the lane first.
- **`chain`:** when a step of a chain fails, the rest of the chain is cancelled.
- **Restarts:** a server restart rolls the game back to its last autosave — jobs queued after that save are gone, and a chain whose jobs vanished that way never receives its failure (it was annihilated, not failed). The MCP client detects the rollback at the next bind (the server tick is below the last one the character saw), cancels whatever the rolled-back save resurrected in the lane, starts a fresh chain, and tells the agent to resubmit.
- **`quiet`** suppresses the `job_done` event.

Task types:
- movement: `walk_to`, `drive_to`, `follow_player` (0.3.7: `drive_to` follows an engine-pathfinder route requested with the vehicle's collision mask and a box of its length + 0.5 tiles; every steering tick — also in vehicle combat — checks the lane the vehicle sweeps within stopping distance for own entities it would collide with: brake, back off straight up to twice, else fail, the detail naming the building and its position (fully open own gates are passages); among buildings and in tight turns the speed is capped to what the vehicle can turn at; no route → a goal within 12 tiles is steered at directly, still guarded, longer trips are refused; older mods steer straight without route or guard)
- resources and crafting: `mine`, `craft` (`mine {target}`, 0.3.7: one of our buildings covering the point is taken down as `deconstruct {target}` would — same pick, hand-mining time and power guard, which for a pole is checked again right before the removal (also for `deconstruct {target}`) — and the result names it; otherwise the ore tile, tree or rock covering the point, else the nearest within 2 tiles. `mine {resource, count}` is unchanged)
- placing and configuring: `place`, `rotate`, `set_recipe {target, recipe} | {target, clear=true}` (0.3.7: `clear` removes the recipe; what the machine held goes to the character, overflow spills)
- inventory transfers: `insert`, `extract` (0.3.6: inventories move stack by stack — the LuaItemStack itself is inserted, so an armor keeps its equipment grid, a blueprint its contents, a magazine its rounds, every item its quality; only what the destination accepts leaves the source. `equip` swaps the stack into the slot the same way. Belt items still move by name and count.)
- ground: `pick_up` — collect item-entities within a `radius` (≤25) of a `target` (default: where the character stands), walking over them into the inventory; characters do not collect by walking past
- building: `build_plan`, `build_blueprint`, `deconstruct`
- combat and upkeep: `fight`, `defend_area`, `keep_fueled`, `service_vehicle` (0.3.5)
- settings (0.3.5): `set_chest_limit {target, slots?}` (inventory bar; no slots = no limit), `set_logistic_request {target?, requests [{item, min, max?}], clear?, request_from_buffers?}` (logistic section 1 of a requester/buffer chest, or the character itself without target — needs `force.character_logistic_requests`), `set_inserter_filter {target, items, mode?}` (empty list clears); 0.3.7: `set_train_stop {target | stop, name?, trains_limit? (n or "off"), priority?, update_schedules?}` — the outcome is the job's `detail` text (as `get_task` returns it): the new settings, own-force trains whose records or interrupts still name the old name, and with `update_schedules` the trains renamed and any the game refused (0.3.8: trains whose interrupts can't be read are left unchanged and count as refused; trains whose records were renamed but whose interrupts the game refused back are listed separately, `schedules_interrupts_lost`); a refusal after the rename says the rename already happened. Only trains of the character's force are read or changed

Vehicle combat (0.3.5): `fight` and `defend_area` in a car/tank use the vehicle's guns (`prototype.indexed_guns`, ammo slot i feeds gun i) through the driver's `shooting_state`, `vehicle_weapon` ∈ auto/cannon/machine-gun/flamethrower. `fight` drives to a stand-off point (weapon range − 2) outside every known worm's range + 3, on a straight line that stays outside them (rotated alternatives up to 180°); worms that outrange the weapon are skipped and named; units within 14 tiles make it back off 20 tiles away from them while firing; below `flee_below` (default 0.5) of the vehicle's health it drives back to its start, firing at units in range. No friendly fire (0.3.8, #45): before every shot the mod reads the ammo's prototype (`get_ammo_type` → projectile → `attack_result`/`final_attack_result`): an `area` blast (explosive cannon shell: radius 4, force "all") must not reach an own entity with health: no own entity's box within blast radius + 1.5 tiles of the target point (5.5 tiles for radius 4); and a projectile (every cannon shell collides with whatever stands in its path, own walls and turrets included; an explosive one blows up where it is stopped) needs a clear line of fire: no own entity's box within 1 tile on either side of the straight line from the vehicle to the target for a plain shell (only entities a shell collides with: player, train or trigger-target collision layer), within blast radius + 1.5 tiles on either side (5.5 at radius 4) for an explosive one (any own entity with health). Ammo the mod cannot fully read is never taken as harmless: a projectile whose effects can't be read is assumed to blast at least 4 tiles (more if a name rule says so); ammo with no ammo data and no name rule holds fire. Every shot is checked against the entities standing at that moment (only "hold fire" verdicts are reused, for up to 30 ticks between target scans; every scan and every skip decision checks afresh). Stand-off points are chosen with a clear line; in `auto` a target next to own entities falls back to the machine gun; otherwise `fight` skips it and names it with the entity in harm's way. `fight` picks its target every half second in this order: (1) visible units the gun meant for units can safely hit from where the vehicle stands (within the weapon's range, the same limit the shot uses), nearest first; (2) only when there is none, visible spawners and worms, nearest first, taking the first one with a safe stand-off point (the others are skipped and reported); (3) enemy buildings on known ground but out of view, nearest first; (4) the remaining units, approached at a stand-off point; one that can be neither approached nor shot (out of range with worms all around, or no loaded gun for units) is waited for at most 10 s and then left and reported as `waited`, so `fight` never waits without a goal and without an end. Units within 14 tiles override this: the vehicle backs off and fires at the nearest unit it can safely hit; a unit skipped once (no way to its stand-off point, own entities in every line of fire, stand-off points only on unexplored ground beyond one exploration step, or an unsafe shot from where it stands with no worm-safe firing point elsewhere) is not picked again and is reported, so the job ends instead of waiting forever. Enemy buildings in known chunks but out of view are approached at their stand-off point (capped at the view radius; visible targets use the full weapon range) and only shot once visible; no stand-off point, for a visible or an unseen building or a unit, is driven to on unexplored ground farther than the exploration radius (reported as `unexplored`); still unseen there, they are reported; an anchor beyond the view radius is reported as out of sight, never as "area cleared" (even after kills). Idle units out of range are approached to a worm-safe stand-off point with a clear line of fire, on known ground or within one exploration step. `defend_area` in a vehicle only shoots from where it stands (same fire check): it picks the nearest enemy in range it can safely hit; when every enemy in range is blocked, it holds fire and says once which enemy and which own entity (no skip list, no approach). `service_vehicle {target?, fuel?, ammo?, repair}` loads fuel/ammo (also from the seat) and repairs on foot (the driver gets out and back in; HP per pack = the repair pack's durability).

Every task with a map target walks within reach first, and each movement goal is checked against the exploration rule.

For inserters — `place` and `rotate` alike — the 16-way direction is the side the inserter PICKS UP FROM: facing north (0) it picks from the north tile and drops south (8 would pick from the south tile and drop north). This is game truth, read back from live entities; it is the opposite of the intuitive pointing-at-the-drop-target reading, and the tool schemas say so at every direction entry point.

### Craft reporting

`craft` jobs follow the engine's queue semantics, and their reports make the accounting visible:
- `count` is recipe executions; a multi-output recipe yields its result per craft (poles: 2 per craft). The done line reports items made — `crafted 2x small-electric-pole -> 4 small-electric-pole (2 per craft)` — plus the net pocket delta when the character used items while it ran.
- `item_count` (0.3.7) asks for pieces of the recipe's main product (the product named like the recipe, else its only item product) instead: the craft count is `ceil(item_count / per craft)`, and the done line names the request and the surplus — `crafted 3x small-electric-pole -> 6 small-electric-pole (2 per craft; 5 requested, 1 extra from rounding up to whole crafts)`. If `item_count` is set it decides the craft count; the server sends the computed `count` along, so a 0.3.6 mod crafts the same amount (without the extra report lines). The per-craft yield is the product's `amount` (else `amount_max`), the same value `describe_prototype` reports. A recipe without a single main product refuses `item_count`, and so does a piece count that needs more than 1000 crafts (a plain `count` is still capped at 1000).
- The start and done reports list what `begin_crafting` took from the inventory (`took from your inventory: 3 copper-plate, 3 wood`): the requested crafts' ingredients and the auto-queued intermediates' raw inputs, all spent up front.
- Ingredients are counted from what the character carries — chests don't count. A partial start says why: the chain-aware ceiling (`get_craftable_count`, intermediates included) and the directly short items.
- `begin_crafting` auto-queues intermediates (greens queue inserters, circuits, cable…); the start report names the queue depth and the intermediate recipes with their craft counts (`40x electronic-circuit`).
- A queue that makes no progress while the inventory is full fails the job with instructions: completed results are held back until slots free up (the engine holds them in the queue) while started crafts' ingredients are already spent — this is the "half delivered / items vanished" phenomenon, not an inventory desync.
- Cancelling or failing a craft refunds what's queued; a `craft_cancelled` event reports what was already crafted and kept — products and intermediates both. The kept list is the live main-inventory delta against the job's own start snapshot, so after a server restart a resurrected craft job's cancellation can list crafts completed before the save (the items are real — they're in the rolled-back inventory).

### Belt checks

- `trace_belt {position}` follows the line through the belt at `position` both ways, up to 400 tiles each way, on known ground. It goes through turns, undergrounds and splitters. Underground legs carry a `note` on their pairing. A line that stops at an unpaired entrance says why it has no exit (`inspect_entity` returns the same text as `underground`).
  - It returns `{start, tiles, legs, begins, ends, fed_by, taken_by, lane_capacity_per_min}`.
  - Each leg is a run in one direction: `{from, to, tiles, moving, kind?, left, right, left_side, right_side, fill_left, fill_right}`. Lanes are named by the direction of travel, with the compass side they're on.
  - `ends` describes a dead end, a side-load onto another belt, a building the line faces, or unexplored ground.
- `predict_lane {position?, planned?}` says which belt lane gets the items (0.3.7). At `position`: an inserter or mining drill → the lane it fills; a belt → how it hands its lanes to the next belt (straight, side-load onto the near lane, curve when it is the only input from a side, into the side of an underground only the lane facing the open half, splitters take nothing from the side) plus everything dropping or side-loading onto that tile. `planned` takes build_plan steps `{item, position, direction, underground_type}` laid over the ground (a planned step replaces what stands on its tiles, including an earlier planned step, which is then left out with a note); without `position` every planned inserter, drill and lane-changing hand-over is answered (`build_plan dry_run` uses this). Rules, measured in 2.1 in all four directions: the lane is the side of the belt's centre line the drop point lies on — inserters drop past the centre (far lane), drills short of it (near lane); a drop on the centre line (along the belt) fills the right lane; on a curve the inner lane. Returns `results` (`text`, `kind`, `lane`/`side` for droppers, `how`/`left`/`right` for belts, `feeds_here` for the feeders of the asked tile), `notes` and `omitted` (answers past the 60-result limit). `trace_belt`'s `fed_by` entries end with the lane each feeder fills.
- Job `measure_belt {target, seconds}` samples the belt every 2 ticks and counts items (by unique id) that arrive on each lane after the first sample. It reports items/min per lane against the capacity (belt speed × 4 items per tile × belt stacking), and whether the belt is flowing, backed up (nothing moved) or empty — "empty" with items still reading says nothing new entered the belt's transport line (lane reads are line-scoped, not tile-wide).
- 2.0 transport lines are read per belt entity, but the internal line a read wraps CAN span multiple tiles (`line_equals` is true across different owners): `get_contents` on any tile of a line returns the line's items — at per-tile lines that is the tile, at multi-tile lines more. `total_segment_length` is a LARGER scope — the segment of this line plus every line directly connected front and back — and is NOT the read scope (fill measured against it once read a 49-tile lab-spine leg at 1% while it held 83%). `trace_belt` counts each line once (fill % against the line's `line_length`; a line carries its items and length through corner legs), `inspect_entity` says a belt read is line-scoped and lists where items actually sit (map positions), `insert_items` onto a belt places items on the target tile's span of the line (raw line positions address the whole line), and `extract_items` takes from anywhere on the line (a dead-end pile can be drained from any tile of its line).

### Map overview

`map_overview {center?, radius≤640}` visits every KNOWN chunk in the square once. It counts resources by name, rocks, trees, water tiles and enemy spawners and worms, then groups each category into 4-connected chunk components. It returns `{known_chunks, total_chunks, groups: [{kind, count, chunks, center, at, area, distance}], more}`, nearest first (at most 60). `at` is a real tile of the patch.

**Starting area:** when an agent character first spawns or binds, the force's explored set gains every chunk within `factorio-mcp-start-area` tiles (default 200) of spawn, the area freeplay charts for a new player.

### Build checks

`layout_context {area: [x1, y1, x2, y2], points: [{x, y}, …]}` returns `{belts: [{x, y, direction, type, name, underground_type?}], drills: [{x, y, name, direction, drop: {x, y}, drop_into, drop_into_type, status}], at: [name | "nothing" | "unexplored"]}`. It's read-only and uses known ground only (at most 200×200 tiles, 400 points).

The server combines it with the plan's own entities (`checks.py`):
- belt dead ends next to an input-less line;
- belts facing each other;
- each inserter's pickup and drop entity, with a warning when it picks from nothing or from a chest placed in the same plan;
- each drill's one output tile (the middle tile of its facing side, next to the footprint — the prototype's `drop_offset` rotated by direction): a warning when neither the plan nor the ground puts a receiver there, for drills the plan places and for existing drills near it. Dead drills (`no_minable_resources`) are skipped: nothing comes out of them.

### Idempotent enqueue

`enqueue {…, request_id}`: the mod remembers each `request_id` for 5 minutes. A repeat (the client retrying after a lost reply) returns the job the first attempt created, with `duplicate: true`. The server sends a fresh `request_id` with every enqueue.

### wait_until

`{type: "wait_until", seconds}`, `{type: "wait_until", item, count, at?}` or `{type: "wait_until", research}`, plus an optional `timeout_s` (default 300). Checked every 30 ticks. It fails with "timed out waiting for …" when the time runs out.

### Optional jobs

`enqueue {…, optional: true}`:
- A failure of this job doesn't mark its chain failed, so later jobs still run. It emits `optional_job_failed` instead of `job_failed`.
- It is still cancelled when an earlier job of its chain fails.

### Queue-ahead (server side)

- **One chain per character.** The MCP server passes one `chain` id with every job of its character: single tools, `run_plan` steps and route builds alike.
- **Failure handling.** When a chained job fails, the mod cancels the queued jobs of that chain and remembers the chain as failed. A late enqueue for that chain is cancelled at once (`{cancelled: true}`).
- **After a failure.** The server starts a new chain as soon as it has told the agent about the failure, by any of:
  - a `job_failed` event in a result footer;
  - a failed or cancelled wait;
  - a cancelled enqueue;
  - `job_cancel all`;
  - `replace=true`.
- **Footers.** Every tool result (except `read_chat`, `wait_for_events` and `status`) ends with the `get_events` and `get_chat` entries since the character's cursors. Reading advances the cursors, so each entry is shown once.

## Fairness rules enforced mod-side

- **Movement:** `request_path` plus `walking_state`, with running-speed modifiers held at 0.
- **Hand mining and deconstruction:** `mining_time / (0.5 × (1 + force bonus + character bonus))`, reach checked. Mined items are recorded in production statistics.
- **Crafting:** only through `begin_crafting`, the real queue with real time.
- **Placement:** build range, `can_place_entity` with the manual build check, and the item is consumed from the character's inventory (with quality).
- **Transfers:** reach checked, and item counts are conserved.
- **Starting items:** only the freeplay scenario's kits.
