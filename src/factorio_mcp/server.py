"""The MCP server (stdio): one instance = one agent = one Factorio character."""

from __future__ import annotations

import asyncio
import json
import logging
import sys
from contextlib import asynccontextmanager
from importlib.metadata import PackageNotFoundError
from importlib.metadata import version as _dist_version
from pathlib import Path

from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError

from . import tools
from .bridge import ModError
from .game import Config, Game
from .tools import TOOL_MIN_MOD, fmt_version, gated_tools

INSTRUCTIONS = """\
You control ONE Factorio character, named "{character}". Every tool acts as that character.

Model of the world:
- Coordinates are map tiles: x grows east, y grows SOUTH. So north is smaller y: (5, -29) is north of (5, -28), and a
  belt facing south (8) at y = -28 feeds y = -27. Directions are 16-way: 0=north, 4=east, 8=south, 12=west; most
  buildings face only those four.
- After building belts, check them: trace_belt shows where a line goes, how it ends (a dead end backs everything up),
  what feeds it and what's on each lane; measure_belt counts real throughput per lane against the belt's capacity.
- Item names are internal names ("iron-plate"); other qualities are written "name@quality" ("iron-plate@rare").
- Multi-tick actions (walking, mining, crafting, placing, building, fighting, duties) run as jobs on your character, one
  after another in order. A job tool queues its job behind your earlier ones and waits up to wait_s seconds (default
  {wait:g}) before returning the job id, so you can queue many steps ahead without waiting. If a job fails, every job
  queued after it is cancelled and you are told on your next call; queue again from there. job_status, job_wait and
  job_cancel manage jobs. Other agents' characters act in parallel with their own jobs.
- Query tools (look_around, check_inventory, inspect_entity, ...) show the game now, not after your queued jobs
  have run; use wait_until / job_wait to look after them.
- Every tool result ends with what happened since your previous call: your jobs that finished or failed, and events.
  It also lists game chat you haven't seen yet ("New chat:"), from players and other agents. Each line is shown once;
  read_chat and get_events re-read older lines with since_id.
- A call that changed the game and whose reply never reached you (cancelled, or your session ended mid-call) is
  usually listed at the top of a later result under "Interrupted calls": its job numbers with their current state, or
  what the game did with the request. Interrupted jobs keep running. No such entry does not prove a call did nothing
  (at most 20 are kept; a reply lost after it was confirmed is not listed): check before repeating (mod 0.4.0+).
- When your force's warning counts change anywhere (machines losing power or fuel, dead drills, outputs backing up...),
  your next tool result carries an ALERTS line, e.g. "ALERTS: no-power 38 (+38 since your last call)" — steady state
  prints nothing. waiting-for-space back-pressure never triggers the line; it only rides as a trailing summary count.
  map_warnings gives the full punch list with positions. "POWER <signal>: ..." parts in front warn before the grid
  collapses (boiler fuel low, a fuel used faster than mined, coal death spiral, generators near capacity,
  accumulators draining) and say when that is cleared; status lists the active ones.
- list_technologies shows the whole tech tree for your force (default: available — unlocked but unresearched) with
  prerequisites, research bills and the live research queue in order; start_research queues behind the current tech;
  cancel_research removes a queued, not-yet-started tech (the one in progress is refused — it would lose progress).
- Your character follows normal player mechanics: walking speed, hand-mining and crafting time, reach and build range,
  items come from and go to its own inventory, placement rules. Nothing is created from nothing.
- Fog of war: you only perceive explored ground (chunks your character or your force has seen). Unexplored tiles
  show as '?' in scan_area. Enemies are only reported while visible. Walk goals must be explored or within the
  exploration radius of your character.
- get_events / wait_for_events report your jobs finishing or failing, attacks on your character, research finished.
  Attacks (mod 0.5.0+): at most one event per cause (damage type and cause) per 5 s, a new cause at once; at most
  4 attacker causes per 5 s, more are counted as "+N more causes not reported" on your next attack event; ground
  acid and fire are exempt from that cap. Result footers always show every retained job line and every other event of your character except attacks and
  routine "moved out ... while idle" lines; the rest fills up to 20 lines (ground attacks, then other events, then
  those idle step-out lines, then attacks) and the header says what was left out.
- Spitter and worm acid and flames on the ground hurt. look_around shows them within 8 tiles; a job (not walk_to,
  drive_to, or follow_player while it walks) whose character stands in one first walks straight to a safe spot
  nearby, never more than 0.25 tiles closer to the nearest visible enemy or to one whose range reaches it, and
  never into the range of another (enemies within about 68 tiles, ranges capped at 60), then goes on; it fails
  with the reason when there is none or it is still in fire after 5 s (already out by then, it just stops there). A job steps out at most 40 times within 60 s, whatever put it in fire (one spitter on a waiting
  character makes about 20); the 41st step-out still happens, then the job fails and you decide. A character in a
  vehicle doesn't step out, nor does a fight at low health (it retreats) (mod 0.5.0+). A character without a job
  steps out the same way, as no job (nothing in job_status): the event says "while idle"; with no allowed way it
  stays, reports step_out_refused with the reason once (again only if the reason changes, after it got out, or after
  10 s clear of fire) and
  keeps trying every second; stopped on a rail it says so and you move it off. It never walks back by itself
  (mod 0.5.0+; older mods leave an idle character standing).
"""

# FACTORIO_MCP_INSTRUCTIONS=short: only the rules whose violation costs a
# failed build, for agents whose own prompt already explains the rest.
SHORT_INSTRUCTIONS = """\
You control ONE Factorio character, "{character}"; every tool acts as it.
- x grows east, y grows SOUTH (north = smaller y). Directions: 0=north, 4=east, 8=south, 12=west.
- Job tools queue in order (wait_s default {wait:g}); a failed job cancels every job queued after it, you are told on \
your next call.
- Queries show the game now, not after your queued jobs; job_wait first.
- An ALERTS line means your force's warnings changed; map_warnings lists them, status the active POWER warnings.
- Normal player mechanics: walking, reach, crafting time, own inventory.
"""

INSTRUCTION_MODES = {"full": INSTRUCTIONS, "short": SHORT_INSTRUCTIONS}


def instructions_for(cfg: Config) -> str:
    template = INSTRUCTION_MODES.get(cfg.instructions, INSTRUCTIONS)
    return template.format(character=cfg.character, wait=cfg.default_wait_s)


MOD_MANIFEST = Path(__file__).resolve().parents[2] / "mod" / "factorio-mcp" / "info.json"


def package_version() -> str:
    """The release version: the installed package's, which hatchling reads from
    the mod manifest (pyproject.toml). Without installed metadata (a bare source
    tree) read the manifest directly; if that fails too, say "unknown"."""
    try:
        return _dist_version("factorio-mcp")
    except PackageNotFoundError:
        pass
    try:
        return str(json.loads(MOD_MANIFEST.read_text(encoding="utf-8"))["version"])
    except (OSError, ValueError, KeyError, TypeError):
        return "unknown"


class StrictMCPServer(MCPServer):
    """Rejects unknown tool arguments. The SDK drops them silently, so a call
    like scan_area {"center": {...}} ran centred on the character.
    Also gates tools on the live server's mod version: never advertise or run
    a tool the mod will reject (the pick_up skew class)."""

    def __init__(self, *args, game: Game | None = None, **kwargs):
        super().__init__(*args, **kwargs)
        self._game = game

    async def list_tools(self):
        listed = await super().list_tools()
        game = self._game
        if game is None or not listed:
            return listed
        if game.mod_version is None:
            await game.probe_mod_version()  # one characterless ping; throttled
        hidden = gated_tools([t.name for t in listed], game.mod_version)
        if hidden:
            print(f"[factorio-mcp] not advertising {', '.join(hidden)} (needs a newer mod than the live "
                  f"{fmt_version(game.mod_version)})", file=sys.stderr)
            return [t for t in listed if t.name not in set(hidden)]
        return listed

    async def call_tool(self, name, arguments, context=None):
        need = TOOL_MIN_MOD.get(name)
        if need and self._game is not None:
            v = self._game.mod_version
            if v is None:
                v = await self._game.probe_mod_version()
            if v is not None and need > v:
                raise ToolError(
                    f"{name} needs mod {fmt_version(need)}+; the live game server runs factorio-mcp "
                    f"{fmt_version(v)} (deployed before this tool existed). Ask the coordinator to update the "
                    f"server mod — until then use another way to do this."
                )
        tool = self._tool_manager.get_tool(name)
        if tool is not None and arguments:
            known = set((tool.parameters or {}).get("properties", {}))
            unknown = sorted(set(arguments) - known)
            if unknown:
                raise ToolError(
                    f"{name}: unknown argument(s) {', '.join(unknown)}. "
                    f"Valid arguments: {', '.join(sorted(known)) or 'none'}."
                )
        return await super().call_tool(name, arguments, context)


def build_app(cfg: Config) -> MCPServer:
    game = Game(cfg)

    @asynccontextmanager
    async def lifespan(_app: MCPServer):
        async def eager_bind():
            try:
                await game.bridge()
            except ModError as e:
                print(f"[factorio-mcp] not connected yet: {e}", file=sys.stderr)

        bind_task = asyncio.create_task(eager_bind() if cfg.eager_bind else asyncio.sleep(0))
        hb = asyncio.create_task(game.heartbeat_loop())
        try:
            yield game
        finally:
            hb.cancel()
            bind_task.cancel()
            await game.close()

    app = StrictMCPServer(
        name="factorio-mcp",
        version=package_version(),
        instructions=instructions_for(cfg),
        lifespan=lifespan,
        game=game,
    )
    tools.register(app, game)
    return app


def run(cfg: Config) -> None:
    logging.basicConfig(level=logging.INFO, stream=sys.stderr, format="[factorio-mcp] %(message)s")
    build_app(cfg).run()
