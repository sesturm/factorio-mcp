# factorio-mcp

An MCP server that gives **one AI agent control of one Factorio character**, using only normal player mechanics. Run as many instances as you have agents: each one binds its own character on the same server, and they all act in parallel.

- **Policy-free.** Tools describe what they do, never why or when to use them. Planning, delegation, subagents and coordination all live on the agent side.
- **1 agent ↔ 1 MCP instance (stdio) ↔ 1 character.** The character is bound at startup, so tools take no character argument. A binding guard stops two instances from driving the same character.
- **Fair play.**
  - normal walking speed along the game pathfinder;
  - vanilla hand-mining and crafting time;
  - reach and build-range checks;
  - items only ever come from and go to the character's own inventory;
  - new characters get the freeplay start kit and nothing else.
- **Fog of war.** Agents perceive only explored ground and see enemies only while visible. This matters because the engine never charts the map for characters without a player.
- **Jobs, queued ahead.** Walking, mining, crafting and building run as jobs on the character, in order.
  - A job tool queues its job and returns at once (`wait_s` 0 by default), so an agent can queue a whole phase as if every step succeeds and keep thinking while the character works.
  - All of a session's jobs form one chain. If one fails, the mod cancels everything queued behind it, and the next tool result reports it; the next job starts a new chain. The chain id is kept in `~/.local/state/factorio-mcp/queues.json`, so separate `factorio-mcp call` processes for a character share it.
  - **Resuming a session.** A character held by another session is refused for 60 s after that session's last call. A restarted MCP process (client restart, crash, game-server restart) resumes its own binding at once: each process keeps its session token in `~/.local/state/factorio-mcp/sessions/` and locks that file while it runs; the next process for the same server and character reuses the token once the lock is free. A second process running at the same time gets a fresh token and is still refused. A process that never managed to bind (wrong RCON password, unreachable server) lets the file go again; a token file that is a symlink, belongs to another account or is readable by others is not reused.
  - `job_wait`, `job_status` and `job_cancel` are there when the agent needs them.
- **Build checks.**
  - The `build_plan` dry run and its real result report belt-flow problems: a corner that dead-ends next to the belt it should turn into, and belts facing each other. They also say what every inserter picks from and drops into, and warn when one faces the wrong way.
  - A mining drill outputs onto exactly one tile — the middle tile of its facing side, next to the footprint; a belt beside the drill collects nothing. Checks warn when neither the plan nor the ground puts a receiver (belt/chest/machine) on that tile, for drills the plan places and for existing drills near it.
  - Inserters can be placed with `drop_to` / `pickup_from` instead of a direction — preferred, because an inserter's direction integer is the side it PICKS UP FROM (facing north it picks from the north tile and drops south), the opposite of the pointing-at-the-drop-target reading. The scan footer lists each inserter's direction with its two ends, so a placement can be verified at a glance.
  - `scan_area` draws your belts as `^ > v <` and lists your inserters' ends, and every mining drill's output tile with what stands there (drills with an empty output or no minable resources first).
- **Batches that stop.**
  - A multi-tool `factorio-mcp call` stops at the first failure.
  - `run_plan` lists every step's outcome.
  - Steps and inserts marked `optional` report their failure without cancelling the jobs behind them.
- **Every tool result ends with news:** jobs finished or failed since the previous call, other events, and unread game chat from players and other agents. Agents never need to poll.

**Production math** is a separate MCP server in [`calc/`](calc/) (`factorio-calc-mcp`, AGPL-3.0, wrapping FactorioCalc). It gives ratios, machine counts, mining drills and belts, and needs no game connection. Agents plan with it and act with this one.

Game side: a Lua mod forked from [Agentic-Factorio](https://github.com/matteomekhail/Agentic-Factorio) (MIT); see [UPSTREAM.md](UPSTREAM.md). MCP side: Python with the official MCP SDK 2.x. Targets Factorio **2.0.77**, with or without Space Age.

## Install

### 1. The mod on the game server

The server must be multiplayer-hosted or headless with RCON enabled, and **`auto_pause` must be `false`**; otherwise nothing moves while no human is online. For the `factoriotools/factorio` Docker image over SSH:

```bash
scripts/deploy_mod.sh cc@your-host /path/to/compose-dir factorio   # package, copy, enable, restart
# also publish the zip + download page, and keep a checkout on the server in step
# (refuses uncommitted changes; pushes, deploys, then git pull there):
PUBLISH_DIR=/srv/site/factorio PUBLISH_SERVER_ADDRESS=your-host:34197 \
SERVER_REPO=/path/to/factorio-mcp scripts/deploy_mod.sh cc@your-host /path/to/compose-dir factorio
```

Otherwise download `factorio-mcp_<version>.zip` from the [GitHub releases](https://github.com/sesturm/factorio-mcp/releases), copy it into the server's `mods/` folder, enable it in `mod-list.json`, and restart. For an unreleased checkout, `uv run factorio-mcp package-mod` builds the same zip in `dist/`.

Humans who join the server need the same mod version installed, because it isn't on the mod portal: they download the same zip from the release into their own `mods/` folder.

The mod and the MCP server share one version: the Python package reads it from the mod manifest (`mod/factorio-mcp/info.json`). See [Releases](#releases).

**Mod settings** (runtime, map settings):

| Setting | Default | Meaning |
|---|---|---|
| max characters | 32 | Maximum number of agent characters at once |
| chart radius | 2 chunks | Explored area around each agent character |
| view radius | 32 tiles | How close enemies must be to be seen |
| explore radius | 64 tiles | How far into unexplored land a walk goal may be |
| scan work per tick | 3000 µs | How much of a tick (16667 µs) all scans together may use, estimated; a scan that needs more goes on over the next ticks |

### 2. The MCP server for each agent

```bash
cd factorio-mcp && uv sync
uv run factorio-mcp doctor      # RCON + mod check (needs the env vars below)
uv run factorio-mcp tools       # list the tools and the server instructions
```

| Variable | Default | |
|---|---|---|
| `FACTORIO_RCON_HOST` / `FACTORIO_RCON_PORT` | `127.0.0.1` / `27015` | |
| `FACTORIO_RCON_PASSWORD` | — | required |
| `FACTORIO_CHARACTER` | `agent` | the character this instance controls, e.g. `scout-1` (`factorio-mcp tools` never binds one) |
| `FACTORIO_TAKEOVER` | `0` | `1` = take the character over even if another session holds it |
| `FACTORIO_MCP_WAIT_S` | `0` | default `wait_s` for job tools; 0 = queue and return at once |
| `FACTORIO_MCP_INBOX` | `1` | append unread game chat (players, other agents) to every tool result, so agents never need to poll `read_chat`; `0` turns it off |
| `FACTORIO_MCP_INSTRUCTIONS` | `full` | server instructions sent to the agent: `full` is the whole world model (~3.8k chars, including the interrupted-calls report), `short` only the core rules (coordinates, directions, job queue, query timing, ALERTS, player mechanics; ~560 chars; the interrupted-calls report explains itself) for agents whose own prompt covers the rest |

Claude Code (`.mcp.json` in the project), one entry per agent:

```json
{
  "mcpServers": {
    "factorio-scout": {
      "command": "uv",
      "args": ["run", "--directory", "/path/to/factorio-mcp", "factorio-mcp", "serve"],
      "env": { "FACTORIO_RCON_HOST": "your-host", "FACTORIO_RCON_PASSWORD": "…", "FACTORIO_CHARACTER": "scout-1" }
    }
  }
}
```

Without a native MCP client, `factorio-mcp call TOOL '{json}' TOOL2 …` runs tool calls through a real MCP client session.

## Tools (63)

| Group | Tools |
|---|---|
| Session | `status` |
| Perception | `map_overview` (the map screen: patches, rocks, water, enemy bases on all known ground, up to 640 tiles), `look_around` (up to 150 tiles; ground fire such as spitter acid within 8 tiles, 0.5.0+), `check_inventory`, `inspect_entity` (up to 16 at once), `scan_area` (ASCII grid, `?` = unexplored, radius up to 120, downsampled above 40), `describe_prototype`, `analyze_factory`, `factory_overview` (the whole factory in blocks, without walking; 0.3.2), `area_report` (one area's balance per minute and the belts crossing its edge; 0.3.2), `map_warnings` (every warning on charted ground, grouped by problem with positions; long lists shorten to the nearest 5 per group, `detail="summary"` gives counts only, `group=` pages one group's positions with `offset`/`limit` (whatever the `detail`; paging hints repeat the area filter), `by_area=` counts per map square, an area filter limits the sweep; 0.3.7), `alerts` (the game's alert panel: under attack, turret out of ammo, destroyed, ...), `battle_report` (damaged entities, turrets with no ammo, enemy clusters with distances and every enemy name strongest first, recent combat), `resource_report` (resource fields in an area: amount, tiles, centre, our drills, oil yield; 0.3.5), `enemy_overview` (nests with spawners, worm sizes and ranges, units, evolution, peaceful mode, worm ranges against our turrets and the tank cannon; 0.3.5), `logistic_network` (networks, robots, chest contents by type, open requests; 0.3.5), `find_items` (where an item lies: belts, chests, machines, wagons, ground; 0.3.5), `trace_rail` (a rail line's pieces, ends, gaps, stops, trains; 0.3.5), `can_place` (up to 24 at once), `find_buildable_area`, `production_stats` (items and fluids, 5s–1000h windows; `kind="electric"`: power per entity and a timeline that shows when an outage started; 0.3.8), `list_technologies` (the full tech tree: statuses, prerequisites, research bills, and the live research queue in order), `list_trains` |
| Blueprints | `list_blueprints`, `read_blueprint`, `import_blueprint`, `export_blueprint` (explored area → string), `build_blueprint` (string or carried, up to 1000 entities; `mode="ghosts"` lays it down for construction robots) |
| Chat and events | `read_chat`, `get_events` (attacks name damage type and cause, 0.5.0+), `wait_for_events` (long-poll), `say`, `set_status` (a line for people watching) |
| Instant actions | `start_research`, `cancel_deconstruction` (takes robot deconstruction marks back; 0.3.3), `cancel_research` (removes a queued, not-yet-started tech), `reorder_research` (sets the whole queue, validated; 0.3.5), `equip` (also armor-grid equipment; 0.3.5), `exit_vehicle`, `set_train_schedule` (wait shorthand, or `conditions`: full/empty, time, inactivity, item/fluid counts, passengers, joined by AND/OR; 0.3.7), `respawn` |
| Jobs | `walk_to`, `drive_to` (pathfinder route sized for the vehicle; never rams own buildings — brakes, backs off, else stops and names the building; 0.3.7; shunts through corners tighter than its turning circle, at most 5 moves per corner and 30 per drive, and reports the moves; 0.4.0), `follow_player`, `mine`, `place_entity`, `craft_items` (`count` = recipe runs, or `item_count` = pieces rounded up to whole crafts; the reply states crafts, expected items and the ingredient bill), `insert_items`, `distribute_items` (one item from your main inventory into all own buildings of a name or type in an area, up to 100, `count` split evenly or `fill_to` per building, nearest-next walk with reach, each target rechecked before inserting, what one target doesn't take re-split over the rest, skipped ones named by reason, short inventory spread evenly and reported PARTIAL with the cause, `dry_run` shows the plan, a preview while earlier jobs are pending; 0.4.0), `extract_items`, `stash_items` (everything except the kept items into a container), `pick_up` (ground items within a radius — walking past doesn't pick them up), `set_recipe` (`clear=true` removes the recipe; 0.3.7), `set_splitter` (input/output priority, filter; 0.2.24), `rotate_entity`, `build_plan` (up to 100 steps, `dry_run`), `run_plan` (chained steps, including `wait_until` and `distribute`), `wait_until` (seconds, an item count in an entity or your inventory, or a research), `deconstruct` (hand demolition with a power guard; `mode="robots"` instead marks the targets for construction robots at any distance on explored ground, power guard included, and reports targets outside every robot area — instant, needs 0.3.3), `fight`, `defend_area` (both also from a car or tank: vehicle guns, stand-off outside worm range, backing off, retreat; 0.3.5; both never fire where a blast or a shell's path would hit own entities, a parked `defend_area` says once when it holds fire for that; `fight` also approaches enemy buildings out of sight; 0.3.8; on foot `defend_area` passes over turrets it has no fitting ammo for, damage without repair packs and targets out of reach, said once, so the rest of the duty goes on; 0.5.0), `keep_fueled`, `service_vehicle` (fuel, ammo, repair; 0.3.5), `repair` (repair packs from the inventory, like a player: the building at x,y or every damaged own entity within a radius up to 32, worst first, within reach; 600 HP per pack at 120 HP/s from the pack prototype, walls double; report with HP before→after, packs used and what is still damaged, PARTIAL when packs run out; 0.5.0), `set_chest_limit`, `set_logistic_request` (chests or own character), `set_inserter_filter` (0.3.5), `set_train_stop` (name, train limit, priority; 0.3.7) |
| Routing and belt checks | `route_belt`, `route_pipe` (plan on explored ground; `build=true` queues normal build jobs), `route_rail` (railway along waypoints with 90° curves, optional train stops; `dry_run`, hand build or `mode="ghosts"`; 0.3.4), `trace_belt` (a line's legs, ends, feeders and takers, and each lane's contents and fill %, counted once per transport line — a 2.0 line can span multiple tiles), `measure_belt` (items/min passing a tile, per lane, against capacity; flowing, backed up or empty — "empty" with items on it means nothing new entered its line), `predict_lane` (which lane an inserter, drill or side-loading belt fills, for standing or planned buildings; `build_plan dry_run` lists the same per planned step; `trace_belt` names each feeder's lane; 0.3.7), `place_rail_signal` (rail or chain signal beside a straight rail for a travel direction, checked first; 0.3.7) |
| Job control | `job_status`, `job_wait`, `job_cancel` |

Other conventions:
- Items of non-normal quality are written `name@quality`.
- Directions are 16-way: 0 = N, 4 = E, 8 = S, 12 = W.
- Every tool result carries an `ALERTS:` line when the force's warning counts changed since that character's last call (e.g. `ALERTS: no-power 38 (+38 since your last call)`); steady state is silent, so any call — walk, scan, placement — surfaces a new problem immediately (mod 0.2.19+; silent against older mods). A tool call that polls the game many times (`job_wait`, `wait_s`) gets one summary line instead of one per change: `ALERTS (N changes during this call, net): …` with the final counts and the net change, largest movers first. `waiting-for-space-in-destination` never triggers it (expected back-pressure while building) and only rides as a trailing summary count. Not to be confused with the `alerts` tool (the game's alert panel): this line is map_warnings deltas; `map_warnings` gives the full punch list with positions. The trigger threshold per category is tunable at runtime with the server's `/alerts-threshold` console command (default: fire at |Δ| ≥ 1). Power early warnings (0.3.8) lead the line once when raised or cleared — `POWER fuel-low: …` (boilers down to their last fuel item), `fuel-balance` (coal used faster than mined), `death-spiral` (electric coal drills short of power while the boilers run low), `near-capacity` (generators at ≥ 90%), `accumulators-low` — and `status`/`look_around` list the active ones.
- The client advertises only tools the live server's mod can run (`pick_up` needs 0.2.18+, `list_technologies`/`cancel_research` need 0.2.21+, `cancel_deconstruction` and `deconstruct mode="robots"` need 0.3.3+, `route_rail` needs 0.3.4+, `distribute_items` needs 0.4.0+, `repair` needs 0.5.0+; held back against older mods with an honest version error instead of the mod's `unknown task type`).
- A call that changed the game and whose reply never reached the agent (cancelled by the client, the agent stopped mid-call, the connection dropped) is reported at the top of the next result for that character, from the same or a new session: `Interrupted calls`, each with its tool and short arguments, its job numbers with their current state (the first 10 jobs; the rest by number, for `job_status`), how many jobs it cancelled, or for a direct action whether the game carried out the request, did part of it, refused it, did nothing or raised an error. Interrupted jobs keep running. A report is shown again when its own reply is lost before the server confirmed it to the mod, not when the reply is lost after that. No report does not prove that a call did nothing: at most 20 notes per character are kept (older ones are only counted) with 50 job numbers each, and a note the mod failed to write lets the action run without one. Needs mod 0.4.0+; against older mods nothing changes.
- The wire protocol is in [docs/PROTOCOL.md](docs/PROTOCOL.md).
- Design decisions with their reasons are recorded as ADRs in [docs/adr/](docs/adr/); domain terms go to `GLOSSARY.md` at the root once they are settled.
- A comparison with the other Factorio MCPs is in [research/factorio-agent/11-comparison.md](../research/factorio-agent/11-comparison.md).

## Routing

`route_belt` and `route_pipe` plan a path between two endpoints and return it as build steps, an item bill and its side effects. With `build=true` they queue ordinary jobs: mine the obstacles in the way, then a `build_plan` of normal placements from the character's inventory.

**Endpoints.** An endpoint is a tile, or a port of an existing entity: an inserter's `drop` or `pickup` tile, a drill's drop tile, a `belt` to join, or a `fluid` connection. A route that ends on a belt says whether it extends that belt, side-loads it, or turns it into a curve.

**Search.** Weighted A* (weight 1.2) over (tile, direction) states:
- Belts move straight, turn left or turn right.
- Underground pairs jump 2 to `max_underground_distance` tiles. That is 5 for yellow belts and 10 for pipe-to-ground, read from the prototypes.
- Costs: a step is 1, a turn +0.5, and an underground pair its span plus 4, so it is used only when it saves something. A tree or rock costs 3 (only with `clear_obstacles`), and a tile next to a foreign belt +0.2.

**The grid.** It is built lazily from the game:
- A tile is legal when a forced blueprint-ghost check of the belt or pipe fits there and no cliff overlaps it. Unexplored chunks are walls.
- The router records the tiles other belts feed into, inserter pickup and drop tiles, drill drop tiles, and foreign pipe connections. Routes never feed into or side-load a foreign belt by accident, and never merge fluids.
- `avoid` rectangles and `planned_belts` (belts you intend to build) are respected.

**Belts never build over other belts (mod 0.3.8).** A belt route never places anything on a tile that holds a belt which is not part of it: built belts of any force, belt ghosts, belts still queued in the `build_plan` or `place` jobs of the characters of your force on the same surface (a character without a body does not count; with `build=true replace=true` the caller's own queue is cancelled first, so it does not count either), and `planned_belts`. Nor does it start or end on a tile another belt outputs into (that belt's items would pour into the route), or let a free last direction point into another belt. Joining a belt is explicit: `port="belt"` at the start continues it from its output end, at the end joins it. Undergrounds pass under other belts; a span is skipped when an underground of the same tier on the same axis could pair with one of its ends (undergrounds on the crossing axis don't matter). A refusal names the belts that blocked the way (built, ghost, or the queued job; a belt on unexplored ground is only called that), the belts that would feed the route, the skipped underground spans, or a disabled underground. The reply lists `warnings`: a required last direction that feeds another belt, and a final check of every step against the live map (`overbuild`); the MCP server prints them in the dry run and refuses to build a route with an `overbuild` entry. These checks run at planning time; a build step whose tile holds a belt by then fails instead of building over it. Against an older mod the MCP server says that the plan only avoided built belts.

**Pipes and fluids (mod 0.3.7).** Every foreign fluid connection is recorded with the fluid it holds, or for an empty machine box the fluid its recipe fixes. A pipe may connect only to connections of the route's own fluid. Lines of another fluid are never touched. Empty lines (their fluid is unknown) are not touched either, unless the route starts or ends on one of your empty pipes to join it; pipe-to-ground pairs pass under both. The fluid comes from `fluid=` (the MCP server refuses it on an older mod, which would ignore it), or else from the lines and connections at the endpoints; when an endpoint has several free fluids, the first one both ends share is used. A route between two different fluids is refused. Start or end on one of your pipes (or tanks, machines) to join it at any free connection, or on a free tile next to a line of the route's fluid. A refusal names the cause: a blocked start or goal tile and what is on it, the foreign line next to it, the foreign lines that closed every way, or the search limit (`max_expansions`).

**Checks.**
- A validator replays the finished belt line and rejects accidental side-loads and mis-paired undergrounds. The offending states are banned and the search retried.
- Undergrounds are used only if the character carries them or their recipe is unlocked; otherwise the route goes around.
- Limits: the search box is at most 160 tiles a side, and a search stops after 200 000 expansions.

**Credits.**
- The forced-ghost legality check and the soft treatment of trees and rocks follow [FactorioMayor](https://github.com/khoyga007/FactorioMayor)'s route planner (`field.lua`).
- The (tile, direction) state space and the underground-edge model follow [Factorio-SAT](https://github.com/R-O-C-K-E-T/Factorio-SAT)'s belt-routing encoding (GPL-3.0).

This is a personal research project and is not distributed. The router's Lua is our own code, written from those designs; where the designs are GPL-3.0, treat `mod/factorio-mcp/scripts/route/` as GPL-3.0-or-later.

### Rails

`route_rail` lays a railway along waypoints: straight legs along x or y, joined by 90° curves. There is no search; the waypoints are the line.

- **Grid.** 2.x rails sit on a 2×2 grid. Waypoints are track centre points with **odd** x and y, like the existing track (straight rails at (-51,-123), (-121,-201)). The first and last waypoint are the centres of the end rails; the ones between are corners, where the two track centre lines cross.
- **Curves.** A 90° turn is `curved-rail-a`, `curved-rail-b`, `curved-rail-b`, `curved-rail-a` and reaches 13 tiles along each arm from its corner; the first straight rail of an arm is centred 14 tiles from the corner. So a leg needs ≥ 14 tiles from an end to a corner and ≥ 26 between two corners. The geometry (`scripts/rail_geometry.lua`) is the Kohlebahn curve at corner (-121,-123) turned by quarter turns; every rail type's end points were measured in game with `get_rail_end`. Diagonal track and junctions are not built.
- **Cost.** A curve piece takes 3 `rail` items (`items_to_place_this`), a straight 1. `build_plan` and `build_blueprint` consume that many per entity step since 0.3.4; before, a curve piece took only 1.
- **Check.** `dry_run=true` lists every placement, the counts per rail type, the bill, trees and rocks to fell, and what blocks the line (buildings, belts, foreign rails that can't cross, water, unexplored ground). Pieces already built, or already laid as ghosts, are skipped, so a call can continue an earlier one.
- **Building.** `mode="hand"` queues `build_plan` jobs of 100 pieces: walking, reach, rails from the inventory (auto-crafted when the recipe is unlocked), trees and rocks in a piece's footprint felled first. `mode="ghosts"` lays the whole line as ghosts for construction robots and marks the trees and rocks. A blocked line is never built, in either mode.
- **Train stops.** `train_stop` = `start`, `end` or `both` puts a stop beside the end rail(s): 2 tiles to the right of trains arriving there, facing their direction, as the game places it (eastbound → south side, westbound → north side). Stop names stay the game's random names; read them with `list_trains`. To place a stop by hand: next to a straight rail centred at (x, y), on the right-hand side of the arriving train, 2 tiles from the centre line, direction = travel direction, e.g. `place_entity train-stop (x, y+2) direction 4` for eastbound trains on a horizontal track.

## Watching agents in game

Any player can type these in chat. They're a viewing aid for people; agents never see them.

| Command | Effect |
|---|---|
| `/follow [name]` | Remote view that stays centred on the agent. It re-centres after the agent respawns or when you pan away; Esc stops it. With one agent the name is optional. |
| `/follow-cam [name]` | A camera window that follows the agent while you keep playing. |
| `/follow-cams` | One camera window per agent and per other connected player, laid out side by side. Windows come and go with the characters; run it again to close all of them. |
| `/unfollow` | Stop all of these. |

**Windows.**
- `/follow-cams` windows are tiled to fit your screen: 3 per row at 1920×1080 (600×375 cameras), 4 on a 2560-wide screen.
- When more windows come than fit, all of them shrink together (7 → 4×2 at 446×278 on 1080p), so none opens off-screen. Below the minimum size (240×150), extras stack with an offset on screen.
- Tiling runs when a window opens or closes, on the `#` button, and when the resolution or UI scale changes.
- Other title-bar buttons: `-` / `+` for size (×1.25 steps), `z-` / `z+` for zoom, and `x` to close. Drag a window by its title bar; drags and resizes last until the next tiling.
- Factorio doesn't let mods resize windows by dragging their edges.

**Status lines.** Every agent window shows a status line under its camera (nothing is drawn above the character):
- the agent's own text, set with the `set_status` tool;
- what its running job is doing, e.g. `building the coal outpost — mining coal 12/60 (+2 queued)`.

## Tests

Before opening a pull request, check the change against [CODING_STANDARDS.md](CODING_STANDARDS.md); the PR template carries the same checklist, and CodeRabbit (`.coderabbit.yaml`) reviews against it.

CI (GitHub Actions, `.github/workflows/ci.yml`) runs on every push to `main` and every pull request: pytest on Python 3.11–3.14 with a lockfile check, the offline mod tests, the calculator tests, and packages the mod zip as a build artifact. `.github/workflows/pr-title.yml` checks that the pull request title is a Conventional Commit (see [Releases](#releases)).

```bash
for t in tests/mod/*.lua; do lua $t; done        # mod unit tests (stubbed game API)
uv run --with lupa python scripts/run_mod_tests.py   # the same, without a system lua binary
uv run pytest                                     # RCON/bridge tests against a fake RCON server
FACTORIO_LIVE=1 FACTORIO_RCON_HOST=… FACTORIO_RCON_PASSWORD=… uv run pytest tests/live -s
```

**The live test** runs 3 agents as 3 MCP processes at once. It checks:
- a second session for a taken character is refused;
- parallel walks at vanilla speed;
- jobs are private to their character;
- fog of war on scans, placement checks and walks;
- vanilla mining time, reflected in `production_stats`;
- it retires its characters afterwards.

## Releases

Every release is a GitHub release with the tag `vX.Y.Z`, notes grouped by type, and the mod zip `factorio-mcp_X.Y.Z.zip` built by CI. Download the zip from the [releases page](https://github.com/sesturm/factorio-mcp/releases) for the server and every player; [`CHANGELOG.md`](CHANGELOG.md) collects the same notes.

**How versions are chosen.** Pull request titles are [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/) (`type(scope)!: description`; the allowed types are `TYPES` in [`scripts/check_pr_title.py`](scripts/check_pr_title.py)), checked by CI, and become the squash commit on `main`. On every push to `main`, [yeet](https://github.com/monkescience/yeet) (`.github/workflows/release.yml`, `.yeet.yaml`) computes the next version from the commits since the last tag and keeps one release pull request `chore: release vX.Y.Z` up to date with the manifest bump and the changelog entry. Before 1.0:

| Commits since the last release | Next version |
|---|---|
| any `feat` | minor, e.g. 0.3.8 → 0.4.0 |
| a breaking change (`!` or a `BREAKING CHANGE:` footer), any type | minor |
| only `fix` / `perf` | patch, e.g. 0.4.0 → 0.4.1 |
| only other non-breaking types (`docs`, `ci`, `chore`, …) | no release |

A maintainer merges the release pull request after CI is green, every review comment is answered and the changes were tried on a copy of a save ([CODING_STANDARDS.md](CODING_STANDARDS.md) rules 14 and 16). The next workflow run creates the tag and the GitHub release and attaches the mod zip. Deployment to a server stays manual.

**Preview.** With the [yeet CLI](https://github.com/monkescience/yeet) and a token that can read this repository (`GITHUB_TOKEN`, e.g. a fine-grained token with read access), `yeet release --dry-run` in a checkout shows the next version and changelog without changing anything. It plans from the remote `main`, so local commits are not part of it. Set `DO_NOT_TRACK=1` as CI does; `.yeet.yaml` already turns telemetry off.

Setting up the release workflow (GitHub App, repository settings): [docs/RELEASING.md](docs/RELEASING.md).

## Known limitations

- **Not built in:** power-pole routing; multi-lane, splitter or balancer synthesis (the router makes one belt or pipe line at a time); throughput/bottleneck analysis beyond `analyze_factory` and `production_stats`; module/beacon upgrade jobs; circuit and filter settings; space-platform tools.
- **Quality:** inventories, transfers and placement carry quality. Hand-crafting and production statistics are per item name.
- **Surfaces:** characters spawn on Nauvis; perception and actions use the character's current surface.
- **Pathfinder:** it knows terrain the agent hasn't seen. Goals are limited to explored ground plus 64 tiles.
