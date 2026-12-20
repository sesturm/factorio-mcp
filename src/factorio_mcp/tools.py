"""MCP tools. Capability-only: tools describe what they do, never why or when an
agent should use them. Every tool acts as the ONE character this MCP instance
is bound to."""

from __future__ import annotations

import asyncio
import functools
import math
import time
from collections import Counter
from typing import Annotated, Any, Literal

from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError
from pydantic import BaseModel, Field, model_validator

from . import checks
from . import format as fmt
from .bridge import JobResult, ModError, as_list
from .game import Game
from .pending import Notes

Coord = Annotated[float, Field(description="map coordinate in tiles (x grows east, y grows south)")]
Direction = Annotated[int, Field(ge=0, le=15, description="16-way direction: 0=north, 4=east, 8=south, 12=west. "
              "An inserter's direction is the side it PICKS UP FROM — facing north it picks from the north tile and "
              "drops south, NOT where it drops (easy to get backwards; drop_to/pickup_from compute it for you)")]
Items = Annotated[
    dict[str, int],
    Field(description='item name -> count, e.g. {"coal": 10}; other qualities as "name@quality", e.g. "iron-plate@rare"'),
]
WaitS = Annotated[
    float | None,
    Field(ge=0, le=600, description="seconds to wait for the job to finish (default 0: queue it behind your other jobs and return at once; if a queued job fails, the jobs behind it are cancelled and you are told on your next call)"),
]
AreaX1 = Annotated[float | None, Field(description="rectangle: west edge (with y1, x2, y2)")]
Radius = Annotated[float | None, Field(gt=0, le=1000, description="circle radius around x, y (default: around you)")]
Replace = Annotated[bool, Field(description="cancel your running and queued jobs first instead of queueing behind them")]
class Endpoint(BaseModel):
    """A route endpoint."""
    x: float
    y: float
    direction: int | None = Field(None, ge=0, le=15, description="required belt direction at this end (16-way)")
    port: Literal["tile", "drop", "pickup", "belt", "fluid"] = Field("tile", description=(
        'tile = this tile; drop = the output tile of the drill/inserter at x,y; pickup = the pickup tile of the '
        'inserter at x,y; belt = start: continue the belt at x,y, end: join the belt at x,y from behind or the side; '
        'fluid = (pipes) a free fluid connection of the entity at x,y'))


class Point(BaseModel):
    x: float
    y: float


class Placement(BaseModel):
    item: str | None = Field(None, description="defaults to the top-level item")
    x: float
    y: float
    direction: int | None = Field(None, ge=0, le=15, description="16-way; an inserter's direction is the side it picks up from")


class Point(BaseModel):
    x: float
    y: float


DROP_TO = "inserters: the tile to drop into (a furnace, chest, belt...). Sets the direction for you"
PICKUP_FROM = "inserters: the tile to pick up from. Sets the direction for you"


class BuildStep(BaseModel):
    item: str = Field(description='item to place, e.g. "burner-mining-drill" (or "name@quality")')
    x: float
    y: float
    direction: int | None = Field(None, ge=0, le=15, description="16-way; an inserter's direction is the side it picks up from")
    drop_to: Point | None = Field(None, description=DROP_TO)
    pickup_from: Point | None = Field(None, description=PICKUP_FROM)
    fast_replace: bool | None = Field(None, description="swap one of your buildings standing there (else the step fails)")
    recipe: str | None = Field(None, description="recipe to set on the placed machine")
    insert: dict[str, int] | None = Field(None, description="items to move from your inventory into the placed entity")
    underground_type: Literal["input", "output"] | None = Field(None, description="underground belts: input = entrance, output = exit")


class PlanStep(BaseModel):
    type: Literal["craft", "insert", "extract", "mine", "place", "set_recipe", "rotate", "walk_to", "wait_until", "say",
                  "pick_up", "distribute"]
    text: str | None = Field(None, max_length=4000, description="say: what to say when this step runs (cut to 400 characters)")
    recipe: str | None = Field(None, description="craft: the recipe to craft; place / set_recipe: the recipe to set on the machine")
    count: int | None = Field(None, ge=1, le=10000, description="craft: recipe executions (a belt craft makes 2); "
                              "mine: mining operations; wait_until: the item count to wait for; distribute: the "
                              "total to split evenly over the targets (instead of fill_to)")
    item_count: int | None = Field(None, ge=1, le=100000, description="craft: pieces of the recipe's product wanted "
                                   "instead of count, rounded up to whole crafts")
    seconds: float | None = Field(None, ge=0, le=3600, description="wait_until: wait this long")
    research: str | None = Field(None, description="wait_until: wait until this technology is researched")
    timeout_s: float | None = Field(None, ge=1, le=3600, description="wait_until: fail after this long (default 300)")
    x: float | None = None
    y: float | None = None
    items: dict[str, int] | None = None
    all: bool | None = None
    resource: str | None = None
    item: str | None = None
    direction: int | None = Field(None, ge=0, le=15, description="16-way (0=north, 4=east, 8=south, 12=west); "
                                                                  "place/rotate/set_recipe: an inserter's direction is the side it "
                                                                  "PICKS UP FROM, not where it drops")
    drop_to: Point | None = Field(None, description=DROP_TO)
    pickup_from: Point | None = Field(None, description=PICKUP_FROM)
    optional: bool | None = Field(None, description="true: if this step fails, the steps after it still run (e.g. a fuel top-up)")
    fast_replace: bool | None = Field(None, description="place: swap one of your buildings standing there; the same item refreshes it (else the step fails)")
    radius: float | None = Field(None, gt=0, le=100, description="pick_up: sweep radius around the target in tiles "
                                 "(default 5, 0.5 to 25); distribute: circle around x, y (default: around you), "
                                 "above 0, max 100")
    clear: bool | None = Field(None, description="set_recipe: remove the machine's recipe instead of setting one")
    entity_name: str | None = Field(None, description="distribute: target buildings by entity name (or entity_type)")
    entity_type: str | None = Field(None, description="distribute: target buildings by entity type (or entity_name)")
    fill_to: int | None = Field(None, ge=1, le=10000, description="distribute: top each target up to this many "
                                "(instead of count = total to split)")
    x1: float | None = Field(None, description="distribute: rectangle west edge, instead of radius (with y1, x2, y2)")
    y1: float | None = Field(None, description="distribute: rectangle north edge")
    x2: float | None = Field(None, description="distribute: rectangle east edge")
    y2: float | None = Field(None, description="distribute: rectangle south edge")

    @model_validator(mode="after")
    def _one_craft_amount(self) -> "PlanStep":
        if self.item_count is not None and self.count is not None:
            raise ValueError("craft: give either count (recipe runs) or item_count (pieces), not both")
        if self.type == "pick_up" and self.radius is not None and not 0.5 <= self.radius <= 25:
            raise ValueError("pick_up: radius is 0.5 to 25 tiles")
        return self


class LogisticRequest(BaseModel):
    item: str = Field(description='item name ("name@quality" for other qualities)')
    min: int = Field(ge=0, le=1_000_000, description="request this many")
    max: int | None = Field(None, ge=0, le=1_000_000, description="buffer chests/characters: trash above this many")


VehicleWeapon = Annotated[Literal["auto", "cannon", "machine-gun", "flamethrower"], Field(
    description="in a vehicle: which of its guns to use (auto = cannon for spawners/worms, machine gun for units)")]


WaitType = Literal["full", "not_full", "empty", "not_empty", "time", "inactivity", "item_count", "fluid_count",
                   "passenger_present", "passenger_not_present", "fuel_full"]


class WaitCondition(BaseModel):
    type: WaitType = Field(description="full/not_full/empty/not_empty: cargo; time: seconds since arrival; inactivity: "
                                       "seconds without cargo moving; item_count/fluid_count: cargo amount of item; "
                                       "passenger_present/passenger_not_present; fuel_full")
    seconds: float | None = Field(None, gt=0, le=36000, description="time, inactivity: seconds")
    item: str | None = Field(None, description="item_count: item name; fluid_count: fluid name")
    compare: Literal[">", "<", "=", ">=", "<=", "!="] | None = Field(None, description="item/fluid_count (default >=)")
    count: int | None = Field(None, ge=0, le=10_000_000, description="item/fluid_count: amount to compare with")
    join: Literal["or", "and"] | None = Field(None, description="how it joins the condition before it (default or); "
                                                                 "AND binds tighter: A or B and C = A or (B and C)")

    @model_validator(mode="after")
    def _needs(self) -> "WaitCondition":
        if self.type in ("time", "inactivity") and self.seconds is None:
            raise ValueError(f"{self.type} needs seconds")
        if self.type in ("item_count", "fluid_count"):
            if not self.item:
                raise ValueError(f"{self.type} needs an item")
            if self.count is None:
                raise ValueError(f"{self.type} needs a count")
        return self


class TrainStop(BaseModel):
    station: str = Field(description="exact train stop name (case matters)")
    wait: Literal["full", "empty"] | float | None = Field(None, description='shorthand: "full", "empty" or seconds '
                                                                             "(default 5)")
    conditions: list[WaitCondition] | None = Field(None, min_length=1, max_length=10, description=(
        "instead of wait: wait conditions in order, e.g. [{type: empty}, {type: inactivity, seconds: 10, join: or}]"))

    @model_validator(mode="after")
    def _one_way(self) -> "TrainStop":
        if self.wait is not None and self.conditions is not None:
            raise ValueError("give either wait or conditions, not both")
        return self


def _tool_errors(fn):
    """Game-side failures become MCP tool errors (isError) with the message."""

    @functools.wraps(fn)
    async def wrapper(*args, **kwargs):
        try:
            return await fn(*args, **kwargs)
        except ToolError:
            raise
        except (ModError, ValueError) as e:
            raise ToolError(str(e)) from e

    return wrapper


# Tools that already return chat, or run before a binding exists.
NO_INBOX = {"read_chat", "wait_for_events", "status"}

# Tools that need a minimum mod version on the game server, so the client
# never advertises (or runs) a tool the live mod would reject with "unknown
# task type" — the pick_up skew: a 0.2.18-aware client advertised it against
# the still-live 0.2.17 mod. Checked against Game.mod_version (set at bind,
# or probed characterless when tools are listed before a bind).
CRAFT_MAX = 1000  # crafts per craft job (the mod caps there too)

TOOL_MIN_MOD: dict[str, tuple[int, ...]] = {
    "pick_up": (0, 2, 18),  # introduced in mod 0.2.18
    "list_technologies": (0, 2, 21),  # introduced in mod 0.2.21
    "cancel_research": (0, 2, 21),  # introduced in mod 0.2.21
    "set_splitter": (0, 2, 24),  # introduced in mod 0.2.24
    "factory_overview": (0, 3, 2),  # introduced in mod 0.3.2
    "area_report": (0, 3, 2),  # introduced in mod 0.3.2
    "cancel_deconstruction": (0, 3, 3),  # introduced in mod 0.3.3 (deconstruct mode="robots" checks itself)
    "route_rail": (0, 3, 4),  # introduced in mod 0.3.4
    "resource_report": (0, 3, 5),  # read-only queries, introduced in mod 0.3.5
    "enemy_overview": (0, 3, 5),
    "logistic_network": (0, 3, 5),
    "find_items": (0, 3, 5),
    "trace_rail": (0, 3, 5),
    "reorder_research": (0, 3, 5),
    "service_vehicle": (0, 3, 5),  # Paket W, introduced in mod 0.3.5
    "set_chest_limit": (0, 3, 5),
    "set_logistic_request": (0, 3, 5),
    "set_inserter_filter": (0, 3, 5),
    "predict_lane": (0, 3, 7),  # lane prediction, introduced in mod 0.3.7
    "set_train_stop": (0, 3, 7),  # #9, introduced in mod 0.3.7
    "place_rail_signal": (0, 3, 7),
    "distribute_items": (0, 4, 0),  # #58, introduced in mod 0.4.0
    "repair": (0, 5, 0),  # #81, introduced in mod 0.5.0
}
# run_plan step types that are gated like their tool (a plan must not bypass the gate)
STEP_TOOL = {"pick_up": "pick_up", "distribute": "distribute_items"}

# repair limit; the mod refuses above the same one (scripts/actions/repair.lua MAX_RADIUS)
REPAIR_MAX_RADIUS = 32
REPAIR_MAX_TARGETS = 200  # MAX_TARGETS there

# distribute_items limits; the mod refuses above the same ones (scripts/actions/distribute.lua)
DISTRIBUTE_MAX_RADIUS = 100
DISTRIBUTE_MAX_SIDE = 200
DISTRIBUTE_MAX_TARGETS = 100
DISTRIBUTE_MAX_AMOUNT = 10000  # count / fill_to, tool and run_plan step alike


def distribute_task(item: str | None, entity_name: str | None, entity_type: str | None, count: int | None,
                    fill_to: int | None, x: float | None, y: float | None, radius: float | None,
                    x1: float | None, y1: float | None, x2: float | None, y2: float | None) -> dict[str, Any]:
    """The mod's distribute task from tool or plan-step parameters; ValueError on a bad combination."""
    if not item:
        raise ValueError("distribute needs the item to hand out")
    if (entity_name is None) == (entity_type is None):
        raise ValueError("give exactly one building filter: entity_name or entity_type")
    if (count is None) == (fill_to is None):
        raise ValueError("give exactly one of count or fill_to")
    for what, v in (("count", count), ("fill_to", fill_to)):
        if v is not None and not 1 <= v <= DISTRIBUTE_MAX_AMOUNT:
            raise ValueError(f"{what} is 1 to {DISTRIBUTE_MAX_AMOUNT}")
    rect = (x1, y1, x2, y2)
    has_rect = any(v is not None for v in rect)
    if radius is not None and has_rect:
        raise ValueError("give the area as radius (around x, y or you) or as the rectangle x1, y1, x2, y2, not both")
    if (x is None) != (y is None):
        raise ValueError("give both x and y for the area centre, or neither")
    area: dict[str, Any]
    if has_rect:
        if any(v is None for v in rect):
            raise ValueError("a rectangle needs all four of x1, y1, x2, y2")
        if abs(x2 - x1) > DISTRIBUTE_MAX_SIDE or abs(y2 - y1) > DISTRIBUTE_MAX_SIDE:  # type: ignore[operator]
            raise ValueError(f"the rectangle's sides are at most {DISTRIBUTE_MAX_SIDE} tiles")
        if x is not None:
            raise ValueError("x, y is the centre of a radius area; a rectangle doesn't take it")
        area = {"x1": x1, "y1": y1, "x2": x2, "y2": y2}
    elif radius is not None:
        if not 0 < radius <= DISTRIBUTE_MAX_RADIUS:
            raise ValueError(f"radius is above 0 and at most {DISTRIBUTE_MAX_RADIUS} tiles")
        area = {"radius": radius}
        if x is not None:
            area["center"] = {"x": x, "y": y}
    else:
        raise ValueError("give the area: radius (around x, y or you) or the rectangle x1, y1, x2, y2")
    task: dict[str, Any] = {"type": "distribute", "item": item}
    if entity_name is not None:
        task["entity_name"] = entity_name
    else:
        task["entity_type"] = entity_type
    if count is not None:
        task["count"] = count
    else:
        task["fill_to"] = fill_to
    task["area"] = area
    return task


# set_train_schedule exists since 0.2.x; its `conditions` need mod 0.3.7.
SCHEDULE_CONDITIONS_MIN_MOD = (0, 3, 7)
# set_train_schedule keeps the train's interrupts from this mod on (older mods drop them in 2.1)
SCHEDULE_INTERRUPTS_MIN_MOD = (0, 3, 8)

# Options of older tools that need a newer mod (the tool itself stays listed).
RECIPE_CLEAR_MIN_MOD: tuple[int, ...] = (0, 3, 7)  # set_recipe clear=true
ROUTE_PIPE_FLUID_MIN_MOD: tuple[int, ...] = (0, 3, 7)  # route_pipe fluid= (older mods ignore it)
# route_belt checks ghosts and queued belts and returns `overbuild` from this mod on (#16)
ROUTE_BELT_OVERBUILD_MIN_MOD: tuple[int, ...] = (0, 3, 8)
PRODUCTION_ELECTRIC_MIN_MOD: tuple[int, ...] = (0, 3, 8)  # production_stats kind="electric", issue #14
# drive_to shunts through corners tighter than the turning circle (#59); the
# limits are the mod's (SHUNT_MAX_PER_CORNER / SHUNT_MAX_PER_DRIVE in drive.lua)
DRIVE_SHUNT_MIN_MOD: tuple[int, ...] = (0, 4, 0)
SHUNT_MAX_PER_CORNER = 5
SHUNT_MAX_PER_DRIVE = 30


# map_warnings (0.3.7 parameters): the default prints the whole list while it
# fits a screen, else the nearest few per group with counts and a paging hint.
WARN_AUTO_FULL_MAX = 40
WARN_AUTO_PER_GROUP = 5
WARN_GROUP_PAGE = 60
WARN_GROUP_ALIASES = {"idle": "waiting_for_source_items"}
MAP_WARNINGS_DETAIL_HELP = ("auto: full list while short, else nearest few per group; summary: counts only; "
                            "full: up to 60 per group. detail is ignored with group (a group page always has positions)")


def warn_group_name(group: str) -> str:
    """'no power', 'no-power', 'No_Power' -> 'no_power'; 'idle' -> the idle status."""
    n = group.strip().lower().replace("-", "_").replace(" ", "_")
    return WARN_GROUP_ALIASES.get(n, n)


# Parameters that need a newer mod than their tool (older mods ignore them).
SET_RECIPE_DIRECTION_MIN_MOD: tuple[int, ...] = (0, 3, 7)  # set_recipe(direction=...), issue #24


def fmt_version(v: tuple[int, ...]) -> str:
    return ".".join(map(str, v))


def gated_tools(names: list[str] | tuple[str, ...], mod_version: tuple[int, ...] | None) -> list[str]:
    """The tool names too new for the live mod. Unknown version -> nothing
    gated: without information the client advertises everything (a call then
    fails with the honest version error, or the game is simply down)."""
    if mod_version is None:
        return []
    return sorted(n for n in names if n in TOOL_MIN_MOD and TOOL_MIN_MOD[n] > mod_version)


def distribute_plan_text(plan: dict[str, Any], prefix: str = "Plan: ") -> str:
    """The plan_distribution answer as the reply's first lines; a preview (earlier
    jobs pending) says so and lists what would stop it right now."""
    if plan.get("preview"):
        prefix = prefix.rstrip(": ") + " preview (earlier jobs pending; the job re-plans at start): "
    targets = as_list(plan.get("targets"))
    item, label = plan.get("item"), plan.get("label")
    mode = f"count {plan['count']}" if plan.get("count") is not None else f"fill_to {plan.get('fill_to')}"
    asked = "requested" if plan.get("count") is not None else "missing up to fill_to"
    head = (f"{prefix}{item} over {len(targets)} {label} target(s) ({plan.get('matched', len(targets))} matched, "
            f"{mode}, nearest-next); you hold {plan.get('held')}, {asked} {plan.get('requested')}, planned "
            f"{plan.get('planned')}")
    short = int(plan.get("shortfall") or 0)
    head += f" — {short} short (what you hold is spread evenly)." if short > 0 else "."
    lines = [head]
    if targets:
        lines.append("  Shares in visiting order: " + "; ".join(
            f"{t.get('name')} ({t.get('x'):.1f}, {t.get('y'):.1f}) {t.get('share')}"
            + (f" (holds {t['holds']})" if t.get("holds") else "") for t in targets))
    groups: dict[str, list[str]] = {}
    for sk in as_list(plan.get("skipped")):
        groups.setdefault(str(sk.get("reason")), []).append(f"{sk.get('name')} ({sk.get('x'):.1f}, {sk.get('y'):.1f})")
    if groups:
        lines.append("  Skipped up front: " + "; ".join(f"{r} ({len(ps)}): {', '.join(ps)}" for r, ps in groups.items()))
    issues = [str(i) for i in as_list(plan.get("issues"))]
    if issues:
        lines.append("  Now: " + "; ".join(issues))
    return "\n".join(lines)


FOOTER_EVENTS = 20


def footer_class(e: dict[str, Any]) -> str:
    """Footer priority of an event: "own" (job results, deaths, anything else of
    the character's own that isn't an attack) is always shown; then "ground"
    (attacks by acid or fire on the ground), "other" (force-wide events), "idle"
    (step-outs of a character without a job: stepped_out without a job id and
    step_out_refused, up to 40 a minute, so they never outrank job results or
    force-wide alerts; a refusal the agent must act on, reason on_rail or
    error, stays "own"), and "attacked" (attacks by an attacker)."""
    kind = str(e.get("kind") or "")
    if kind == "attacked":
        return "ground" if e.get("ground") else "attacked"
    if kind == "step_out_refused" and e.get("reason") in ("on_rail", "error"):
        return "own"  # the agent has to act: move it off the rail, or look at the error
    if kind == "step_out_refused" or (kind == "stepped_out" and e.get("job_id") is None):
        return "idle"
    if kind.startswith("job_") or kind == "died" or e.get("companion") is not None:
        return "own"
    return "other"


FOOTER_FILL_ORDER = ("ground", "other", "idle", "attacked")


def footer_events(
    evs: list[dict[str, Any]], limit: int = FOOTER_EVENTS
) -> tuple[list[dict[str, Any]], dict[str, int]]:
    """The events the footer prints, in their original order, and how many were
    left out per class: every "own" event always (a job result is never cut),
    then the room left of `limit` filled class by class (ground, other,
    idle, attacked), newest first within each."""
    classes = [footer_class(e) for e in evs]
    keep = {i for i, c in enumerate(classes) if c == "own"}
    room = max(limit - len(keep), 0)
    for cls in FOOTER_FILL_ORDER:
        for i in range(len(evs) - 1, -1, -1):
            if room <= 0:
                break
            if classes[i] == cls:
                keep.add(i)
                room -= 1
    left_out = {cls: 0 for cls in FOOTER_FILL_ORDER}
    for i, c in enumerate(classes):
        if i not in keep:
            left_out[c] += 1
    return [e for i, e in enumerate(evs) if i in keep], left_out


def footer_left_out_text(left_out: dict[str, int]) -> str:
    names = {"ground": "ground attack", "other": "other event", "idle": "idle step-out", "attacked": "attack"}
    parts = [f"{n} {names[c]} line{'s' if n != 1 else ''}" for c, n in left_out.items() if n]
    return f" (left out: {', '.join(parts)})" if parts else ""


def register(app: MCPServer, game: Game) -> None:
    async def inbox() -> str:
        """Unread chat (players and other agents) since this character's cursor, as a
        footer. Reading advances the cursor, so each line is delivered once."""
        try:
            b = await game.bridge()
            msgs = as_list((await b.read_chat()).get("messages"))
            evs = as_list((await b.read_events()).get("events"))
        except Exception:
            return ""
        out = ""
        if evs:
            failed = any(e.get("kind") == "job_failed" for e in evs)
            if failed:
                game.new_queue()
            shown, left_out = footer_events(evs)
            more = footer_left_out_text(left_out)
            out += f"\n\nEvents since your last call{more}:\n" + event_lines(shown)
            if failed:
                out += "\n(Jobs queued after a failed job were cancelled. Your next job starts a new queue.)"
        if msgs:
            more = f" (last 20 of {len(msgs)})" if len(msgs) > 20 else ""
            out += f"\n\nNew chat{more}:\n" + chat_lines(msgs[-20:])
        return out

    def alert_suffix() -> str:
        """The mod's ambient ALERTS lines from the calls this tool made: a
        one-line digest of the force's warning counts when they changed since
        this character's last call (mod 0.2.19+; nothing against older mods,
        and steady state is silent by design). Several digests from one tool
        call (a long wait polls many times) fold into one summary line."""
        lines = fmt.summarize_alerts(game.drain_alerts())
        return ("\n\n" + "\n".join(lines)) if lines else ""

    def with_alerts(fn):
        @functools.wraps(fn)
        async def wrapper(*args, **kwargs):
            try:
                out = await fn(*args, **kwargs)
            except ToolError as e:
                msg = str(e) + alert_suffix()
                raise ToolError(msg) from e
            if not isinstance(out, str):
                return out
            return out + alert_suffix()

        return wrapper

    def with_inbox(fn):
        @functools.wraps(fn)
        async def wrapper(*args, **kwargs):
            prefix = game.take_notice()  # e.g. "the server rolled back; resubmit"
            try:
                out = await fn(*args, **kwargs)
            except ToolError as e:
                msg = str(e) + await inbox()
                raise ToolError((prefix + msg) if prefix else msg) from e
            if not isinstance(out, str):
                return out
            suffix = await inbox()
            return (prefix + out + suffix) if prefix else (out + suffix)

        return wrapper

    notes = Notes(game)  # interrupted calls (#62): src/factorio_mcp/pending.py

    def tool(description: str):
        def deco(fn):
            wrapped = _tool_errors(fn)
            wrapped = with_alerts(wrapped)  # every tool surfaces ALERTS, inbox or not
            if game.cfg.inbox and fn.__name__ not in NO_INBOX:
                wrapped = with_inbox(wrapped)
            wrapped = notes.wrap(wrapped, fn)  # outermost: report first, ack last
            app.tool(name=fn.__name__, description=description)(wrapped)
            return fn

        return deco

    def wait_default(wait_s: float | None) -> float:
        return game.cfg.default_wait_s if wait_s is None else wait_s

    def describe(res: JobResult, waited: float) -> str:
        if res.status == "done":
            return f"Job #{res.job_id} ({res.type}) done: {res.detail}"
        if res.status in ("failed", "cancelled"):
            game.new_queue()  # the agent is being told: start a fresh queue
        if res.status == "failed":
            raise ToolError(f"Job #{res.job_id} ({res.type}) failed: {res.detail}")
        if res.status == "cancelled":
            raise ToolError(f"Job #{res.job_id} ({res.type}) was cancelled{': ' + res.detail if res.detail else ''}")
        return (
            f"Job #{res.job_id} ({res.type}) is still {res.status} after {waited:g}s and keeps running. "
            f"Use job_wait / job_status with job_id={res.job_id}, or job_cancel."
        )

    def skipped() -> ToolError:
        game.new_queue()
        return ToolError("Not queued: a job queued earlier failed, so it and everything queued after it were "
                         "cancelled (the failure is listed below or in get_events). Nothing from this call runs; "
                         "your next job starts a new queue.")

    def resolve_direction(x: float, y: float, direction: int | None, drop_to: Point | None,
                          pickup_from: Point | None) -> int | None:
        """drop_to / pickup_from -> the inserter direction (the side it picks up from)."""
        if drop_to is None and pickup_from is None:
            return direction
        d = checks.inserter_direction(x, y, (drop_to.x, drop_to.y) if drop_to else None,
                                      (pickup_from.x, pickup_from.y) if pickup_from else None)
        if drop_to is not None and pickup_from is not None:
            d2 = checks.inserter_direction(x, y, pickup_from=(pickup_from.x, pickup_from.y))
            if d2 != d:
                raise ValueError(f"drop_to and pickup_from at ({x}, {y}) aren't on opposite sides of the inserter")
        if direction is not None and direction != d:
            raise ValueError(f"direction {direction} at ({x}, {y}) contradicts drop_to/pickup_from, which need "
                             f"direction {d} (an inserter's direction is the side it picks up from)")
        return d

    async def layout_check(steps: list[dict[str, Any]], protos: dict[str, Any] | None = None
                           ) -> tuple[list[str], list[str]]:
        """Belt-flow, inserter-end and drill-output checks for planned placements (see checks.py)."""
        try:
            if protos is None:
                names = sorted({st["item"].split("@")[0] for st in steps})
                protos = {}
                for i in range(0, len(names), 10):
                    protos.update(await game.call("describe_prototype", {"names": names[i:i + 10]}))
            plan = checks.planned(steps, protos)
            if not any(pl.kind in ("transport-belt", "inserter") for pl in plan):
                return [], []
            area, points = checks.context_request(plan)
            ctx = await game.call("layout_context", {"area": area, "points": points})
            return checks.check_plan(plan, ctx)
        except Exception as e:  # never let a check break a build
            return [f"(layout check unavailable: {e})"], []

    async def run_job(task: dict[str, Any], wait_s: float | None, replace: bool = False,
                      optional: bool = False) -> str:
        b = await game.bridge()
        if replace:
            game.new_queue()
        r = await b.enqueue(task, replace=replace, chain=game.queue, optional=optional)
        if r.get("cancelled"):
            raise skipped()
        job_id = int(r["task_id"])
        waited = wait_default(wait_s)
        if waited <= 0:
            return f"Job #{job_id} ({task['type']}) queued."
        return describe(await b.wait_job(job_id, waited), waited)

    def plan_steps(steps: list[BuildStep]) -> list[dict[str, Any]]:
        """build_plan steps as the mod's predict_lane reads them (inserter directions resolved)."""
        out = []
        for st in steps:
            d = resolve_direction(st.x, st.y, st.direction, st.drop_to, st.pickup_from)
            out.append({"item": st.item, "position": {"x": st.x, "y": st.y}, "direction": d or 0,
                        "underground_type": st.underground_type})
        return out

    async def lane_lines(steps: list[BuildStep]) -> list[str]:
        """predict_lane for a dry run; an older mod (or any failure) adds nothing."""
        try:
            r = await game.call("predict_lane", {"planned": plan_steps(steps)})
        except Exception:
            return []
        out = ["  " + str(x.get("text")) for x in as_list(r.get("results")) if x.get("text")]
        if out and r.get("omitted"):
            out.append(f"  {r['omitted']} more answer(s) left out (reply limit); predict_lane answers fewer steps.")
        return out

    def xy(x: float | None, y: float | None, what: str = "position") -> dict[str, float] | None:
        if (x is None) != (y is None):
            raise ValueError(f"give both x and y for the {what}, or neither")
        return None if x is None else {"x": x, "y": y}

    # ------------------------------------------------------------ status

    @tool("Connect (if needed) and report the connection, your character's binding, and a summary of its surroundings.")
    async def status() -> str:
        b = await game.bridge()
        ping = await b.call("ping")
        st = await game.call("get_state", {})
        bound = game.bound_info or {}
        body = bound.get("body", {})
        head = (
            f"Connected to Factorio {ping.get('factorio_version')} (mod {ping.get('mod_version')}"
            f"{', Space Age' if ping.get('space_age') else ''}), tick {ping.get('tick')}. "
            f"You control character '{game.character}'"
            f"{' (taken over from an idle session)' if body.get('took_over') else ''}."
        )
        kit = body.get("kit")
        if kit:
            head += f" Scenario start kit received: {fmt.items_text(kit)}."
        return head + "\n" + fmt.state(st)

    # -------------------------------------------------------- perception

    @tool("Your character's position, inventory, equipment and jobs, plus what it knows around it: players and other "
          "agent characters in view, resource patches and trees on explored ground, your force's buildings with "
          "status counts, visible enemies, research, power and top production. Mod 0.5.0+: damaging ground fire "
          "(spitter or worm acid, flames) within 8 tiles, enemy puddles only while visible, and a HAZARD line when you "
          "stand in it.")
    async def look_around(radius: Annotated[float, Field(ge=5, le=150, description="tiles, default 40")] = 40) -> str:
        return fmt.state(await game.call("get_state", {"radius": radius}))

    @tool("Your character's inventory and equipment.")
    async def check_inventory() -> str:
        r = await game.call("check_inventory", {})
        inv = r.get("inventory") or {}
        text = f"{r['owner']}: {fmt.items_text(inv) or 'empty inventory'}."
        eq = r.get("equipment")
        if eq:
            text += f" Equipped: gun {eq.get('gun') or 'none'}; ammo {fmt.items_text(eq.get('ammo')) or 'none'}; armor {eq.get('armor') or 'none'}."
        return text

    @tool("Details of entities near map positions (searched within 1.5 tiles; explored ground only; other forces only "
          "while visible): type, status, recipe, crafting progress, inventories, fuel burning, energy buffer (kJ), belt "
          "contents, fluids, for mining drills the ore left in their mining area, and for locomotives and wagons their "
          "train (id, car count, place in the train: same id = coupled). A train standing on rails wins over the rails. "
          "Up to 16 per call.")
    async def inspect_entity(
        x: float | None = None,
        y: float | None = None,
        targets: Annotated[list[Point] | None, Field(max_length=16, description="batch of positions")] = None,
    ) -> str:
        if targets:
            r = await game.call("inspect", {"targets": [t.model_dump() for t in targets]})
            out = []
            for t, e in zip(targets, as_list(r.get("entities"))):
                out.append(f"({t.x}, {t.y}): {e['error']}" if e.get("error") else fmt.inspect(e))
            return "\n".join(out)
        pos = xy(x, y)
        if pos is None:
            raise ValueError("give x and y, or targets")
        return fmt.inspect(await game.call("inspect", {"position": pos}))

    @tool("ASCII tile grid of a square area (radius up to 120): one character per tile, or per scale x scale tiles "
          "for large scans (automatic above radius 40), rows north to south. Unexplored tiles are '?'. "
          "The legend explains every symbol (uppercase = resources, lowercase = your force's buildings, @ = you). "
          "Below the grid: your inserters (what each picks from / drops into) and your mining drills (the ONE tile "
          "each outputs onto — the middle tile of its facing side — and what stands there; drills with an empty "
          "output tile or no minable resources come first).")
    async def scan_area(
        x: float | None = None,
        y: float | None = None,
        radius: Annotated[int, Field(ge=5, le=120, description="half-width in tiles, default 15")] = 15,
        scale: Annotated[int | None, Field(ge=1, le=8, description="tiles per character; default 1 up to radius 40, "
                                           "then automatic so the grid stays about 81 wide")] = None,
    ) -> str:
        params: dict[str, Any] = {"center": xy(x, y, "scan center"), "radius": radius}
        if scale:
            params["scale"] = scale
        return fmt.scan(await game.call("scan_area", params))

    @tool("The map screen: resource patches, rock clusters, forests, water and enemy bases on all ground you know "
          "(explored or charted) within radius tiles (default 320, max 640), grouped by connected chunks and listed "
          "nearest first with centre, area, size and a tile of each patch to walk to. Chunk resolution; use "
          "look_around / scan_area for detail.")
    async def map_overview(x: float | None = None, y: float | None = None,
                           radius: Annotated[int, Field(ge=32, le=640, description="tiles, default 320")] = 320) -> str:
        return fmt.overview(await game.call("map_overview", {"center": xy(x, y, "overview center"), "radius": radius}))

    @tool("Everything about up to 10 names at once — the item (stack size, fuel value), the entity it places (footprint, "
          "power use in kW, crafting/mining speed, mining area, drill drop offset, inserter pickup/drop offsets, module "
          "slots, belt speed) and the recipe that makes it (ingredients, products, time, unlocked or not).")
    async def describe_prototype(names: Annotated[list[str], Field(min_length=1, max_length=10)]) -> str:
        r = await game.call("describe_prototype", {"names": names})
        return "\n".join(fmt.prototype(n, r.get(n) or {"kind": "unknown"}) for n in names)

    @tool("The map screen's warning icons as one list: every machine of your force on charted ground with a "
          "problem status (not plugged into the electric network, no power, low power, no fuel, no recipe, missing "
          "ingredients or fluid, output full, no minable resources, ...), grouped by problem with each machine's "
          "position, nearest first. Ends with a separate, clearly-marked idle section (inserters waiting for items — "
          "no map warning, usually normal). detail: auto (default) prints the full list while it is short "
          f"(≤{WARN_AUTO_FULL_MAX} positions) and otherwise the nearest {WARN_AUTO_PER_GROUP} per group plus counts; "
          "summary = groups and counts only; full = up to 60 positions per group (20 idle). group=<problem> "
          "(e.g. \"no_power\", \"idle\") pages one group's positions with offset/limit (whatever the detail); by_area=<tiles> adds counts per "
          "map square; x1,y1,x2,y2 or x,y,radius limits the sweep to an area. The whole-factory punch list; "
          "analyze_factory is the detailed local version.")
    async def map_warnings(
        detail: Annotated[Literal["auto", "summary", "full"], Field(
            description=MAP_WARNINGS_DETAIL_HELP)] = "auto",
        group: Annotated[str | None, Field(description='one problem group with its positions, e.g. "no_power", "no_fuel", "idle"')] = None,
        offset: Annotated[int, Field(ge=0, description="with group: skip this many positions (nearest first)")] = 0,
        limit: Annotated[int | None, Field(ge=1, le=500, description="with group: positions per page (default 60)")] = None,
        by_area: Annotated[int | None, Field(ge=8, le=1024, description="also count each group per map square of this many tiles (e.g. 64)")] = None,
        x1: AreaX1 = None, y1: float | None = None, x2: float | None = None, y2: float | None = None,
        x: float | None = None, y: float | None = None,
        radius: Annotated[float | None, Field(gt=0, le=1000, description="only this circle around x, y (default: the whole map)")] = None,
    ) -> str:
        p: dict[str, Any] = dict(area_params(x1, y1, x2, y2, x, y, radius))
        # Paging hints repeat the area: without it the next page would sweep
        # the whole map from the character and the offset would not line up.
        area_args = "".join(f", {k}={v:g}" for k, v in p.items())
        gname = warn_group_name(group) if group else None
        if gname:
            p["group"] = gname
            if offset:
                p["offset"] = offset
            p["limit"] = limit or WARN_GROUP_PAGE
        elif detail == "summary":
            p["limit"] = 0
        if by_area:
            p["cell"] = by_area
        r = await game.call("map_warnings", p)
        old_mod = "needs factorio-mcp mod 0.3.7 or newer (the live mod is older and ignored it)"
        if p.keys() & {"x1", "x", "radius"} and "area" not in r:
            raise ToolError(f"map_warnings: the area filter {old_mod}")
        if by_area and "cell" not in r:
            raise ToolError(f"map_warnings: by_area {old_mod}")
        groups = as_list(r.get("groups"))
        where = f" in {area_text(r['area'])}" if r.get("area") else ""
        head = f"Checked {r['entities_checked']} of your force's entities on charted ground of '{r['surface']}'{where}: "

        def names_of(g: dict) -> str:
            return ", ".join(f"{n} x{cnt}" for n, cnt in sorted((g.get("by_name") or {}).items(), key=lambda kv: -kv[1]))

        def label(g: dict) -> str:
            return g["problem"].replace("_", " ")

        def cells_lines(g: dict) -> list[str]:
            out = [f"    {box(q)}: {q['count']}" for q in as_list(g.get("cells"))]
            if g.get("cells_more"):
                out.append(f"    (+{g['cells_more']} more square(s))")
            return out

        def pos_lines(ents: list) -> list[str]:
            return [f"  {e['name']} at ({e['x']}, {e['y']})" for e in ents]

        if gname:
            if "group" not in r:  # mod < 0.3.7: page the capped default list here
                others = {g["problem"]: g["count"] for g in groups if g["problem"] != gname}
                groups = [g for g in groups if g["problem"] == gname]
                if groups:
                    g = dict(groups[0])
                    ents = as_list(g.get("entities"))
                    page = ents[offset:offset + (limit or WARN_GROUP_PAGE)]
                    rest = len(ents) - offset - len(page)
                    g["entities"], g["more"], g["offset"] = page, max(rest, 0) + (g.get("more") or 0), offset
                    if rest <= 0 and groups[0].get("more"):
                        g["capped"] = True
                    groups = [g]
            else:
                others = r.get("others") if isinstance(r.get("others"), dict) else {}
            lines = [head + f"{r.get('with_problems', 0)} with problems."]
            if not groups:
                lines.append(f"No machines in group '{gname}'.")
            for g in groups:
                ents = as_list(g.get("entities"))
                start = (g.get("offset") or 0) + 1
                span = f"positions {start}–{start + len(ents) - 1}, nearest first" if ents else "no positions on this page"
                lines.append(f"{label(g)}: {g['count']} machine(s) [{names_of(g)}]; {span}:")
                lines += pos_lines(ents)
                lines += cells_lines(g)
                if g.get("capped"):
                    lines.append("  (the live mod is older than 0.3.7 and only returns the nearest 60 (idle: 20); "
                                 "update it to page further)")
                elif g.get("more"):
                    nxt = start - 1 + len(ents)
                    lines.append(f"  (+{g['more']} more: map_warnings(group=\"{gname}\", offset={nxt}{area_args}))")
            if others:
                lines.append("Other groups: " + ", ".join(
                    f"{k.replace('_', ' ')} {v}" for k, v in sorted(others.items(), key=lambda kv: -kv[1])))
            return "\n".join(lines)

        problems = [g for g in groups if not g.get("idle")]
        idles = [g for g in groups if g.get("idle")]
        shown_total = sum(len(as_list(g.get("entities"))) for g in groups)
        mode = detail
        if mode == "auto":
            mode = "full" if shown_total <= WARN_AUTO_FULL_MAX else "short"
        keep = {"full": None, "short": WARN_AUTO_PER_GROUP, "summary": 0}[mode]

        def group_block(g: dict, prefix: str = "") -> list[str]:
            ents = as_list(g.get("entities"))
            if keep is not None:
                ents = ents[:keep]
            hidden = g["count"] - len(ents)
            if mode == "full":
                more = f" (+{g['more']} more)" if g.get("more") else ""
            else:
                more = ""
            out = [f"{prefix}{label(g)}: {g['count']} machine(s) [{names_of(g)}]{more}"]
            out += pos_lines(ents)
            out += cells_lines(g)
            if mode == "short" and hidden > 0:
                out.append(f"  (+{hidden} more: map_warnings(group=\"{g['problem']}\", offset={len(ents)}{area_args}))")
            return out

        lines = [head + f"{r.get('with_problems', 0)} with problems in {len(problems)} group(s)."]
        if mode == "short":
            lines.append(f"(Long list: shortened to the nearest {WARN_AUTO_PER_GROUP} per group. detail=\"summary\" for counts only, detail=\"full\" for "
                         "up to 60 per group, group=... to page one group.)")
        for g in problems:
            lines += group_block(g)
        if not problems:
            lines.append("No machines with problems — nothing on the map is showing a warning.")
        for g in idles:
            lines += group_block(g, "idle (no map warning, usually normal — the machine that should feed them is the "
                                    "real signal): ")
        if mode == "summary" and groups:
            lines.append(f'Positions: map_warnings(group="<problem>"{area_args}), nearest first, paged with offset/limit.')
        return "\n".join(lines)

    @tool("The game's alert panel, read through any connected player of your force — the same warnings the human "
          "player's map shows (under attack, turret out of ammo, entity destroyed, no items for construction, ...), "
          "grouped by alert type with each alert's target, position and the tick it was raised. Force-wide "
          "information; battle_report is the headless snapshot of the same ground.")
    async def alerts() -> str:
        r = await game.call("alerts", {})
        if r.get("note"):
            return f"Alert panel ('{r['surface']}'): {r['note']}."
        groups = as_list(r.get("groups"))
        if not groups:
            return f"Alert panel ('{r['surface']}'): no alerts."
        lines = [f"Alert panel ('{r['surface']}'), {len(groups)} type(s):"]
        for g in groups:
            lines.append(f"{g['type'].replace('_', ' ')}: {g['count']} alert(s)")
            for a in as_list(g.get("alerts"))[:30]:
                at = f" at ({a['x']}, {a['y']})" if a.get("x") is not None else ""
                lines.append(f"  {a['name']}{at} (since tick {a['tick']})")
        return "\n".join(lines)

    @tool("Battlefield snapshot: your force's damaged entities (health below max, worst first — walls, turrets, "
          "machines that took hits and need repair), turrets with no ammo, enemy clusters on charted ground with "
          "the distance to your nearest entity (closest threat first), and recent combat events (attacked, under "
          "attack, destroyed). Works headless — the alert panel read needs a connected player, this doesn't.")
    async def battle_report(recent_s: Annotated[int, Field(ge=0, le=600)] = 60) -> str:
        r = await game.call("battle_report", {"recent_s": recent_s})
        lines = [f"Battlefield on '{r['surface']}' at tick {r['tick']}."]
        damaged = as_list(r.get("damaged"))
        if damaged:
            lines.append(f"damaged (needs repair), {len(damaged)} entity(ies), worst first:")
            for d in damaged:
                lines.append(f"  {d['name']} at ({d['x']}, {d['y']}): {d['hp']}/{d['max_hp']} ({d['pct']}%)")
        else:
            lines.append("damaged: none — everything of ours is at full health.")
        dry = as_list(r.get("turrets_no_ammo"))
        if dry:
            lines.append(f"turrets with NO ammo: {len(dry)}:")
            for t in dry:
                lines.append(f"  {t['name']} at ({t['x']}, {t['y']})")
        clusters = as_list(r.get("enemy_clusters"))
        if clusters:
            lines.append("enemy clusters on charted ground, closest to our things first:")
            for cl in clusters:
                near = f", {cl['nearest']['distance']} tiles from our {cl['nearest']['name']}" if cl.get("nearest") else ""
                types = ", ".join(f"{n} x{cnt}" for n, cnt in sorted(cl.get("types", {}).items(), key=lambda kv: -kv[1]))
                if cl.get("names"):
                    names = ", ".join(f"{x['count']}x {x['name']}" for x in as_list(cl.get("names")))
                else:
                    names = ", ".join(cl.get("top_names") or [])
                lines.append(f"  {cl['count']} enemies at ({cl['center']['x']}, {cl['center']['y']}) [{types}] "
                             f"({names}){near}")
            if r.get("more_clusters"):
                lines.append(f"  +{r['more_clusters']} more cluster(s) farther away (enemy_overview lists every nest)")
        else:
            lines.append("enemies on charted ground: none.")
        recent = as_list(r.get("recent"))
        if recent:
            lines.append(f"recent combat (last {recent_s}s):")
            for e in recent:
                lines.append(f"  tick {e['tick']} [{e['kind'].replace('_', ' ')}] {e['text']}")
        return "\n".join(lines)

    # ------------------------------------------------- read-only queries (0.3.5)

    def area_params(x1, y1, x2, y2, x, y, radius) -> dict[str, float]:
        rect = [v for v in (x1, y1, x2, y2) if v is not None]
        if rect:
            if len(rect) != 4:
                raise ValueError("give all of x1, y1, x2, y2 — or x, y, radius")
            return {"x1": x1, "y1": y1, "x2": x2, "y2": y2}
        out: dict[str, float] = {}
        if x is not None or y is not None:
            out.update(xy(x, y, "centre") or {})
        if radius is not None:
            out["radius"] = radius
        return out

    def g(v: Any) -> str:
        return f"{float(v):g}" if isinstance(v, (int, float)) else str(v)

    def box(b: dict) -> str:
        return f"x {g(b['x1'])}…{g(b['x2'])}, y {g(b['y1'])}…{g(b['y2'])}"

    def counted(entries: list, with_range: bool = False) -> str:
        return ", ".join(f"{e['count']}x {e['name']}" + (f" (range {g(e['range'])})" if with_range and e.get("range") else "")
                         for e in entries)

    def area_text(a: dict | None) -> str:
        if not a:
            return "the whole map"
        if a.get("radius"):
            return f"{g(a['radius'])} tiles around ({g(a['center']['x'])}, {g(a['center']['y'])})"
        return box(a)

    @tool("Resource fields on explored ground in an area (rectangle x1,y1,x2,y2 or circle x,y,radius; default 64 tiles "
          "around you), grouped by resource and connected field: tiles, total amount, centre, bounding box, how many "
          "of your drills mine it, distance from you; a field reaching the area edge is flagged. Crude oil as wells "
          "with total yield. name= limits to one resource.")
    async def resource_report(
        x1: AreaX1 = None, y1: float | None = None, x2: float | None = None, y2: float | None = None,
        x: float | None = None, y: float | None = None, radius: Radius = None,
        name: Annotated[str | None, Field(description='one resource, e.g. "stone", "crude-oil"')] = None,
    ) -> str:
        p = area_params(x1, y1, x2, y2, x, y, radius)
        if name:
            p["name"] = name
        r = await game.call("resource_report", p)
        fog = f" {r['unknown_chunks']} chunk(s) of the area are unexplored and not counted." if r.get("unknown_chunks") else ""
        fields = as_list(r.get("fields"))
        if not fields:
            return f"No resources{' of ' + name if name else ''} on explored ground in {area_text(r.get('area'))}.{fog}"
        lines = [f"Resources in {area_text(r.get('area'))}:{fog}"]
        for n, t in sorted((r.get("totals") or {}).items(), key=lambda kv: -kv[1]["amount"]):
            if t.get("kind") == "fluid":
                lines.append(f"  {n}: {t['tiles']} well(s) in {t['fields']} field(s), yield {g(t.get('yield_pct', 0))}%")
            else:
                lines.append(f"  {n}: {fmt.num(t['amount'])} on {fmt.num(t['tiles'])} tiles in {t['fields']} field(s)")
        lines.append("Fields, biggest first:")
        for f in fields:
            drills = f"{f['drills']} drill(s) of ours" if f.get("drills") else "no drills of ours"
            where = (f"centre ({g(f['center']['x'])}, {g(f['center']['y'])}), {box(f['bbox'])}, "
                     f"{f['distance']} tiles from you, {drills}")
            if f.get("kind") == "fluid":
                lines.append(f"  {f['name']}: {f['wells']} well(s), yield {g(f['yield_pct'])}% "
                             f"(≈{g(f['per_s'])}/s at mining speed 1), {where}")
            else:
                lines.append(f"  {fmt.num(f['amount'])} {f['name']} on {fmt.num(f['tiles'])} tiles, {where}")
            if f.get("cut"):
                lines[-1] += " — continues past the area edge"
        if r.get("more"):
            lines.append(f"  +{r['more']} smaller field(s)")
        return "\n".join(lines)

    @tool("Enemy nests in an area (rectangle or circle; default 320 tiles around you), as a player's map shows them: "
          "spawners and worms on charted ground, units only where your force sees them (a character's view or "
          "radar). Per nest: spawners by type, worms by prototype (real size) with range, units by type "
          "(strongest first), distances to you and to spawn, nearest building of yours. Plus evolution, peaceful "
          "mode, expansion, roaming groups, and the worms' ranges against gun turret, laser turret and tank cannon.")
    async def enemy_overview(
        x1: AreaX1 = None, y1: float | None = None, x2: float | None = None, y2: float | None = None,
        x: float | None = None, y: float | None = None, radius: Radius = None,
    ) -> str:
        r = await game.call("enemy_overview", area_params(x1, y1, x2, y2, x, y, radius))
        evo = r.get("evolution")
        lines = [f"Evolution {g(evo) if evo is not None else '?'}, peaceful mode {'ON' if r.get('peaceful') else 'off'}, "
                 f"expansion {'on' if r.get('expansion') else 'off'}. Area: {area_text(r.get('area'))}."]
        nests = as_list(r.get("nests"))
        if not nests:
            lines.append("No enemy nests on charted ground in the area.")
        for n in nests:
            lines.append(f"nest at ({g(n['center']['x'])}, {g(n['center']['y'])}), {box(n['bbox'])}: "
                         f"{n['distance_character']} tiles from you, {n['distance_spawn']} from spawn")
            if n.get("spawners"):
                lines.append(f"  spawners: {counted(as_list(n['spawners']))}")
            lines.append(f"  worms: {counted(as_list(n.get('worms')), True) or 'none'}")
            if n.get("units"):
                lines.append(f"  units: {counted(as_list(n['units']))}")
            elif n.get("units_visible"):
                lines.append("  units: none in view")
            else:
                lines.append("  units: not in view (no character or radar sees the nest)")
            if n.get("nearest_own"):
                o = n["nearest_own"]
                lines.append(f"  nearest of ours: {o['name']} at ({g(o['x'])}, {g(o['y'])}), {o['distance']} tiles")
        if r.get("more_nests"):
            lines.append(f"+{r['more_nests']} more nest(s) farther away")
        for gr in as_list(r.get("roaming")):
            lines.append(f"roaming: {gr['count']} unit(s) at ({g(gr['center']['x'])}, {g(gr['center']['y'])}), "
                         f"{gr['distance_character']} tiles from you: {counted(as_list(gr.get('units')))}")
        weapons = as_list(r.get("weapons"))
        worms = r.get("worm_ranges") or {}
        if weapons:
            lines.append("Ranges (tiles): ours " + ", ".join(f"{w['name']} {g(w['range'])}" for w in weapons) + ".")
        for wn, wr in sorted(worms.items(), key=lambda kv: -kv[1]):
            longer = [w for w in weapons if w["range"] < wr]
            reach = [w for w in weapons if w["range"] >= wr]
            txt = f"  {wn} {g(wr)}"
            if longer:
                txt += " — outranges " + ", ".join(f"{w['name']} ({g(w['range'])})" for w in longer)
            if reach:
                txt += ("; " if longer else " — ") + "reached by " + ", ".join(f"{w['name']} ({g(w['range'])})" for w in reach)
            lines.append(txt)
        return "\n".join(lines)

    @tool("Your force's logistic networks on your surface (or the one covering x, y): roboports and personal cells, "
          "construction and logistic robots (all and idle), what the logistic chests hold by chest type (storage, "
          "passive/active provider, buffer, requester), and open requests (requested, have, on the way, missing, "
          "network stock).")
    async def logistic_network(x: float | None = None, y: float | None = None) -> str:
        r = await game.call("logistic_network", xy(x, y, "point") or {})
        nets = as_list(r.get("networks"))
        if not nets:
            return f"No logistic network of your force on '{r.get('surface')}'."
        lines = []
        for n in nets:
            pers = f" (+{n['mobile_cells']} personal)" if n.get("mobile_cells") else ""
            where = f", roboports {box(n['area'])}" if n.get("area") else ""
            lines.append(f"Network #{n['id']}: {n['roboports']} roboport(s){pers}{where}; "
                         f"construction robots {n['construction']['all']} ({n['construction']['available']} idle), "
                         f"logistic robots {n['logistic']['all']} ({n['logistic']['available']} idle)")
            for mode, st in sorted((n.get("storage") or {}).items()):
                its = sorted((st.get("items") or {}).items(), key=lambda kv: -kv[1])
                more = f", +{st['more_items']} more" if st.get("more_items") else ""
                lines.append(f"  {mode}: {st['chests']} chest(s), {fmt.num(st['total'])} item(s)"
                             + (": " + ", ".join(f"{k} {fmt.num(v)}" for k, v in its[:25]) if its else "") + more)
            reqs = as_list(n.get("requests"))
            if reqs:
                lines.append(f"  open requests ({n.get('requesters', 0)} requester(s)):")
                for q in reqs:
                    who = "; ".join(f"{o['name']} ({g(o['x'])}, {g(o['y'])})" for o in as_list(q.get("owners")))
                    lines.append(f"    {q['item']}: {fmt.num(q['missing'])} missing of {fmt.num(q['requested'])} "
                                 f"(have {fmt.num(q['have'])}, {fmt.num(q['incoming'])} on the way; "
                                 f"network stock {fmt.num(q.get('in_network', 0))}) — {who}")
                if n.get("more_requests"):
                    lines.append(f"    +{n['more_requests']} more")
            else:
                lines.append("  open requests: none")
        if r.get("more"):
            lines.append(f"+{r['more']} more network(s)")
        return "\n".join(lines)

    KIND_TEXT = {"machine_input": "machine input", "machine_output": "machine output"}

    @tool("Where an item lies: on belts (adjacent belts merged into runs), in chests, in machines (input and output "
          "apart), fuel slots, turrets, wagons, vehicles, roboports, inserter hands, your force's characters, and on "
          "explored ground. Biggest places first, with positions and totals per kind. Optional area (rectangle or "
          "circle); default the whole map.")
    async def find_items(
        name: Annotated[str, Field(description='item name, e.g. "uranium-238" (other qualities "name@quality")')],
        x1: AreaX1 = None, y1: float | None = None, x2: float | None = None, y2: float | None = None,
        x: float | None = None, y: float | None = None, radius: Radius = None,
    ) -> str:
        p: dict[str, Any] = {"name": name}
        p.update(area_params(x1, y1, x2, y2, x, y, radius))
        r = await game.call("find_items", p)
        where = area_text(r.get("area"))
        if not r.get("total"):
            return f"No {name} found in {where} ({r.get('searched', 0)} containers/belts searched)."
        kinds = ", ".join(f"{KIND_TEXT.get(k, k)} {fmt.num(v)}" for k, v in sorted((r.get("by_kind") or {}).items(), key=lambda kv: -kv[1]))
        lines = [f"{r['item']}: {fmt.num(r['total'])} in {r.get('place_count', 0)} place(s) in {where} — {kinds}."]
        for pl in as_list(r.get("places")):
            at = f"({g(pl['x'])}, {g(pl['y'])})"
            if pl["kind"] == "belt":
                lines.append(f"  {fmt.num(pl['count'])} on belts, {pl['tiles']} tile(s) {box(pl['bbox'])} ({pl['name']})")
            elif pl["kind"] in ("machine_input", "machine_output"):
                lines.append(f"  {fmt.num(pl['count'])} in {pl['name']} {pl['kind'].split('_')[1]} at {at}")
            elif pl["kind"] == "character":
                lines.append(f"  {fmt.num(pl['count'])} in character {pl.get('owner') or '?'} at {at}")
            elif pl["kind"] == "ground":
                lines.append(f"  {fmt.num(pl['count'])} on the ground at {at}")
            elif pl["kind"] in ("fuel", "inserter"):
                lines.append(f"  {fmt.num(pl['count'])} in {pl['name']} {'fuel slot' if pl['kind'] == 'fuel' else 'hand'} at {at}")
            else:
                lines.append(f"  {fmt.num(pl['count'])} in {pl['name']} at {at}")
        if r.get("more"):
            lines.append(f"  +{r['more']} smaller place(s)")
        return "\n".join(lines)

    @tool("Follow the rail line at or next to x, y through every connected piece (switches branch the trace): piece "
          "counts, extent, open ends (with a GAP when another rail lies close to an end without connecting), branch "
          "points, train stops, signals and trains on it.")
    async def trace_rail(x: Coord, y: Coord) -> str:
        r = await game.call("trace_rail", {"x": x, "y": y})
        counts = ", ".join(f"{v} x {k}" for k, v in sorted((r.get("counts") or {}).items(), key=lambda kv: -kv[1]))
        lines = [f"Rail line from {r['start']['name']} at ({g(r['start']['x'])}, {g(r['start']['y'])}): "
                 f"{r['pieces']} rail piece(s) ({counts}), {box(r['bbox'])}"
                 + (" — trace stopped at the piece limit" if r.get("truncated") else "") + "."]
        ends = as_list(r.get("ends"))
        lines.append(f"ends: {len(ends)}" + ("" if ends else " (a closed loop)"))
        for e in ends:
            t = f"  open end at ({g(e['x'])}, {g(e['y'])}) ({e['rail']} at ({g(e['rail_x'])}, {g(e['rail_y'])}))"
            if e.get("gap"):
                gp = e["gap"]
                t += f" — GAP: {gp['rail']} at ({g(gp['x'])}, {g(gp['y'])}), {g(gp['distance'])} tiles away, not connected"
            lines.append(t)
        for b in as_list(r.get("branches"))[:30]:
            lines.append(f"  branch at ({g(b['x'])}, {g(b['y'])}): {b['ways']} ways")
        stops = as_list(r.get("stops"))
        lines.append("train stops: " + (", ".join(f"{s['name']} ({g(s['x'])}, {g(s['y'])})" for s in stops) or "none"))
        lines.append(f"signals: {r.get('signals', 0)} rail signal(s), {r.get('chain_signals', 0)} chain signal(s)")
        trains = as_list(r.get("trains"))
        if not trains:
            lines.append("trains on the line: none")
        for t in trains:
            at = f" at ({g(t['x'])}, {g(t['y'])})" if t.get("x") is not None else ""
            st = f" at {t['station']}" if t.get("station") else ""
            lines.append(f"  train #{t['id']} ({t['cars']} car(s)){at}: {t['state'].replace('_', ' ')}{st}")
        return "\n".join(lines)

    @tool("Machines of your force in an area (explored ground) grouped by problem — no power, low power, no fuel, "
          "missing ingredients (with which ingredient when detectable), output full, depleted ore, idle — plus power summary.")
    async def analyze_factory(radius: Annotated[float, Field(ge=5, le=150)] = 40) -> str:
        r = await game.call("analyze_factory", {"radius": radius})
        lines = [f"Checked {r['machines_checked']} entities with a status within {r['radius']} tiles: "
                 f"{r['working']} working, {r.get('with_problems', 0)} with problems, "
                 f"{r.get('in_other_states', 0)} in other states."]
        problems = as_list(r.get("problems"))
        for p in problems:
            missing = f" — missing: {p['missing']}" if p.get("missing") else ""
            lines.append(f"{p['count']}x {p['name']}: {p['problem'].replace('_', ' ')}{missing} (e.g. at ({p['sample']['x']}, {p['sample']['y']}))")
        if not problems:
            lines.append("No machines with problems.")
        others = as_list(r.get("other_states"))
        if others:
            lines.append("Other states: " + "; ".join(f"{o['count']}x {o['name']} {o['state'].replace('_', ' ')}" for o in others) + ".")
        pw = r.get("power")
        if pw:
            lines.append(f"Power: {fmt.num(pw.get('production_kw', 0))} kW produced, {fmt.num(pw.get('consumption_kw', 0))} kW consumed, {pw['networks']} network(s).")
        return "\n".join(lines)

    @tool("Whole-factory overview for planning, without walking: your machines grouped into blocks by position "
          "(area, recipes, states), mining sites, machines fed from chests (islands), drills on depleted ground, "
          "unpowered buildings and generators. Use area_report on a block's area for its balance.")
    async def factory_overview(gap: Annotated[float, Field(ge=2, le=30, description="machines closer than this many tiles form one block")] = 7) -> str:
        r = await game.call("factory_overview", {"gap": gap})

        def what(d: dict, n: int = 6) -> str:
            items = sorted(d.items(), key=lambda kv: -kv[1])
            s = ", ".join(f"{k} x{v}" for k, v in items[:n])
            return s + (f", +{len(items) - n} more" if len(items) > n else "")

        lines = [f"Blocks (machines within {fmt.num(r['gap'])} tiles of each other):"]
        for b in as_list(r.get("blocks")):
            lines.append(f"  x {fmt.num(b['x1'])}…{fmt.num(b['x2'])}, y {fmt.num(b['y1'])}…{fmt.num(b['y2'])}: {b['count']} machine(s) — "
                         f"{what(b.get('what', {}))} | {what(b.get('status', {}), 4).replace('_', ' ')}")
        lines.append("Mining sites:")
        for b in as_list(r.get("mining")):
            lines.append(f"  x {fmt.num(b['x1'])}…{fmt.num(b['x2'])}, y {fmt.num(b['y1'])}…{fmt.num(b['y2'])}: {b['count']} drill(s) — "
                         f"{what(b.get('what', {}))} | {what(b.get('status', {}), 4).replace('_', ' ')}")
        cf = as_list(r.get("chest_fed"))
        lines.append(f"Fed from chests (islands): {len(cf)}" + ("" if not cf else ""))
        for x in cf[:20]:
            lines.append(f"  {x['name']} ({x.get('recipe') or '-'}) at ({fmt.num(x['x'])}, {fmt.num(x['y'])}) from {x['chest']} at ({fmt.num(x['cx'])}, {fmt.num(x['cy'])})")
        dd = as_list(r.get("dead_drills"))
        lines.append(f"Drills on depleted ground: {len(dd)}" + (": " + ", ".join(f"({fmt.num(d['x'])}, {fmt.num(d['y'])})" for d in dd[:30]) if dd else ""))
        lines.append(f"Buildings without power: {r.get('no_power', 0)}" + (": " + ", ".join(f"{u['name']} ({fmt.num(u['x'])}, {fmt.num(u['y'])})" for u in as_list(r.get('unpowered'))) if r.get("no_power") else ""))
        gens = r.get("generators") or {}
        if gens:
            lines.append("Power plant: " + ", ".join(f"{k} x{v}" for k, v in sorted(gens.items())))
        return "\n".join(lines)

    @tool("Balance of one area (max 300x300 tiles), without walking: machines by recipe with states, what the area "
          "makes and uses per minute at full speed (machine crafting speed, no modules beyond what the entity "
          "reports), belts that enter or leave the area with what they carry, and chest-fed machines. Compare "
          "full-speed numbers with production_stats to see what holds a block back.")
    async def area_report(x1: Coord, y1: Coord, x2: Coord, y2: Coord) -> str:
        r = await game.call("area_report", {"x1": x1, "y1": y1, "x2": x2, "y2": y2})
        lines = [f"Area x {fmt.num(r['x1'])}…{fmt.num(r['x2'])}, y {fmt.num(r['y1'])}…{fmt.num(r['y2'])}:"]
        for g in as_list(r.get("groups")):
            st = ", ".join(f"{k.replace('_', ' ')} {v}" for k, v in sorted(g.get("status", {}).items(), key=lambda kv: -kv[1]))
            lines.append(f"  {g['count']}x {g['machine']} on {g.get('recipe') or 'no recipe'}: {fmt.num(g.get('crafts', 0))} crafts/min at full speed ({st})")
        if r.get("labs"):
            lines.append(f"  {r['labs']} lab(s)")
        if r.get("ghosts") or r.get("to_remove"):
            lines.append(f"Robot work pending: {r.get('ghosts', 0)} ghost(s) to build, {r.get('to_remove', 0)} entit(ies) marked for removal")
        fl = as_list(r.get("flows"))
        if fl:
            lines.append("Full-speed flows per minute (made / used / net):")
            for f in fl[:40]:
                net = f["made"] - f["used"]
                lines.append(f"  {f['item']}: {fmt.num(f['made'])} / {fmt.num(f['used'])} / {'+' if net >= 0 else ''}{fmt.num(net)}")
        cr = as_list(r.get("crossings"))
        lines.append(f"Belts crossing the border: {len(cr)}")
        dirs = {0: "north", 4: "east", 8: "south", 12: "west"}
        for x in cr[:40]:
            items = ", ".join(f"{k} {v}" for k, v in sorted((x.get("items") or {}).items(), key=lambda kv: -kv[1])) or "empty"
            lines.append(f"  {x['kind']} at ({fmt.num(x['x'])}, {fmt.num(x['y'])}) moving {dirs.get(x.get('dir'), '?')}: {items}")
        cf = as_list(r.get("chest_fed"))
        if cf:
            lines.append(f"Fed from chests: " + "; ".join(f"{x['name']} ({x.get('recipe') or '-'}) at ({fmt.num(x['x'])}, {fmt.num(x['y'])})" for x in cf))
        return "\n".join(lines)

    @tool("Check whether items could be placed at explored positions right now (no side effects). Up to 24 placements "
          "per call. Answers yes, or no with the blocker when identifiable.")
    async def can_place(
        item: str | None = None,
        x: float | None = None,
        y: float | None = None,
        direction: Direction | None = None,
        placements: Annotated[list[Placement] | None, Field(max_length=24)] = None,
    ) -> str:
        if placements:
            r = await game.call("can_place", {"item": item, "placements": [
                {"item": p.item, "position": {"x": p.x, "y": p.y}, "direction": p.direction} for p in placements]})
            return "\n".join(
                f"({p.x}, {p.y}) {p.item or item}: " + ("yes" if res.get("can_place") else f"NO — {res.get('reason', 'blocked')}")
                for p, res in zip(placements, as_list(r.get("results"))))
        if item is None or x is None or y is None:
            raise ValueError("give item + x + y, or placements")
        r = await game.call("can_place", {"item": item, "position": {"x": x, "y": y}, "direction": direction})
        return f"Yes — {item} can be placed at ({x}, {y})." if r.get("can_place") else f"No — {r.get('reason', 'blocked')}."

    @tool("Nearest width x height rectangle of free land (no water, cliffs or entities; trees allowed and counted) on "
          "explored ground near a point.")
    async def find_buildable_area(
        width: Annotated[int, Field(ge=1, le=50)],
        height: Annotated[int, Field(ge=1, le=50)],
        x: float,
        y: float,
        max_distance: Annotated[float, Field(ge=5, le=100)] = 50,
    ) -> str:
        r = await game.call("find_buildable_area", {"width": width, "height": height, "near": {"x": x, "y": y}, "max_distance": max_distance})
        return (f"Free {width}x{height} area: top-left ({r['top_left']['x']}, {r['top_left']['y']}), "
                f"center ({r['center']['x']}, {r['center']['y']}); {r['trees_in_area']} tree(s) inside.")

    @tool("Your force's item and fluid production and consumption on your surface, per minute over a time window "
          "(like the production statistics window), plus all-time totals. kind=\"electric\" shows electricity "
          "instead: average power made and drawn per entity over the window (all electric networks on your surface) "
          "and a timeline, oldest first, that shows when an outage or overload started (use window 1h or 10h).")
    async def production_stats(
        window: Literal["5s", "1m", "10m", "1h", "10h", "50h", "250h", "1000h"] = "1m",
        names: Annotated[list[str] | None, Field(description="only these items/fluids, for kind=electric entity "
                                                             "names (default: all seen)")] = None,
        kind: Literal["both", "item", "fluid", "electric"] = "both",
        top: Annotated[int, Field(ge=1, le=200)] = 20,
        buckets: Annotated[int | None, Field(ge=1, le=30, description="kind=electric: timeline steps "
                                                                      "(default 10)")] = None,
    ) -> str:
        params: dict[str, Any] = {"window": window, "names": names, "kind": kind, "top": top}
        if kind == "electric":
            await game.bridge()  # the version is known once bound
            v = getattr(game, "mod_version", None)
            if v is not None and v < PRODUCTION_ELECTRIC_MIN_MOD:
                raise ToolError(f"production_stats kind=electric needs factorio-mcp mod "
                                f"{fmt_version(PRODUCTION_ELECTRIC_MIN_MOD)} on the game server (it runs {fmt_version(v)})")
            if buckets is not None:
                params["buckets"] = buckets
        r = await game.call("production_stats", params)
        if r.get("kind") == "electric":
            return fmt.electric_stats(r)
        rows = as_list(r.get("rows"))
        if not rows:
            return f"No production or consumption recorded on {r.get('surface')} (window {window})."
        lines = [f"Production on {r['surface']}, window {window} (per minute; {r['total_rows']} entries, showing {len(rows)}):"]
        for row in rows:
            lines.append(
                f"{row['name']} ({row['kind']}): +{fmt.num(row['produced_per_min'])}/min, -{fmt.num(row['consumed_per_min'])}/min, "
                f"net {fmt.num(row['net_per_min'])}/min; all-time +{fmt.num(row['produced_all_time'])} / -{fmt.num(row['consumed_all_time'])}")
        return "\n".join(lines)

    @tool("Trains on your surface (id, state, mode, cars, position, station, schedule, cargo) and the known train stop names.")
    async def list_trains() -> str:
        r = await game.call("list_trains", {})
        trains = as_list(r.get("trains"))
        lines = [] if trains else ["No trains on this surface."]
        for t in trains:
            bits = [f"train #{t['id']}: {t.get('locomotives', '?')} loco + {t.get('wagons', 0)} wagon(s)",
                    "manual" if t.get("manual") else "automatic", f"state {str(t.get('state')).replace('_', ' ')}"]
            if t.get("position"):
                bits.append(f"at ({t['position']['x']}, {t['position']['y']})")
            if t.get("at_station"):
                bits.append(f'stopped at "{t["at_station"]}"')
            if t.get("schedule"):
                bits.append("route: " + " -> ".join(as_list(t["schedule"])))
            if t.get("cargo"):
                bits.append("cargo: " + fmt.items_text(t["cargo"]))
            lines.append("; ".join(bits))
        stations = as_list(r.get("stations"))
        lines.append("Train stops: " + ", ".join(f'"{s}"' for s in stations) + "." if stations else "No known train stops.")
        return "\n".join(lines)

    @tool("Blueprints your character carries (inventory and books, nested books included).")
    async def list_blueprints() -> str:
        r = await game.call("list_blueprints", {})
        bps = as_list(r.get("blueprints"))
        if not bps:
            return "Your character carries no blueprints."
        return "\n".join(f'"{b.get("label") or "(unnamed)"}" ({b["entity_count"]} entities) — {b["where"]}' for b in bps)

    @tool("Decode a carried blueprint by label into relative entity positions and its item bill (read in windows).")
    async def read_blueprint(
        label: str | None = None,
        book: str | None = None,
        offset: Annotated[int, Field(ge=0)] = 0,
        limit: Annotated[int, Field(ge=1, le=200)] = 100,
    ) -> str:
        return fmt.blueprint(await game.call("read_blueprint", {"label": label, "book": book, "offset": offset, "limit": limit}))

    @tool("Decode a blueprint export string into relative entity positions (top-left entity at 0,0), directions, "
          "recipes and the item bill. Does not build.")
    async def import_blueprint(
        string: Annotated[str, Field(min_length=10)],
        offset: Annotated[int, Field(ge=0)] = 0,
        limit: Annotated[int, Field(ge=1, le=200)] = 100,
    ) -> str:
        return fmt.blueprint(await game.call("import_blueprint", {"string": string, "offset": offset, "limit": limit}))

    @tool("Capture your force's buildings in an explored rectangle (max 200x200 tiles) as a blueprint export string, "
          "with entity counts and the map anchor of its top-left entity.")
    async def export_blueprint(x1: float, y1: float, x2: float, y2: float, label: str | None = None) -> str:
        r = await game.call("export_blueprint", {"area": [{"x": x1, "y": y1}, {"x": x2, "y": y2}], "label": label})
        counts = ", ".join(f"{n} x{c}" for n, c in sorted((r.get("entity_counts") or {}).items()))
        return (f"Exported {r['total_entities']} entities ({counts}), footprint {r['size']['w']}x{r['size']['h']}.\n"
                f"Blueprint string:\n{r['string']}")

    # ------------------------------------------------------- chat/events

    def chat_lines(msgs: list[dict[str, Any]]) -> str:
        return "\n".join(f"[chat #{m['id']}] <{m['player']}{' (agent)' if m.get('bot') else ''}> {m['text']}" for m in msgs)

    def acknowledge(evs: list[dict[str, Any]]) -> str:
        """A job_failed event shown to the agent counts as acknowledged: the next
        job starts a new queue instead of being refused."""
        if any(e.get("kind") == "job_failed" for e in evs):
            game.new_queue()
            return "\n(Jobs queued after the failed job were cancelled. Your next job starts a new queue.)"
        return ""

    def event_lines(evs: list[dict[str, Any]]) -> str:
        return "\n".join(f"[event #{e['id']} {e['kind']}] {e['text']}" for e in evs)

    @tool("Chat messages since your last read (or since since_id): players and other agents. Your own lines are "
          "left out unless include_self (use since_id=0, include_self=true for a full transcript).")
    async def read_chat(since_id: Annotated[int | None, Field(ge=0)] = None, include_self: bool = False) -> str:
        b = await game.bridge()
        r = await b.read_chat(since_id, include_self)
        msgs = as_list(r.get("messages"))
        return chat_lines(msgs[-50:]) if msgs else f"No new chat (last id {r.get('last_id')})."

    @tool("Events since your last read (or since since_id): your jobs finishing or failing, your character attacked "
          "or killed, research finished, supply warnings of duties. Mod 0.5.0+: an attack names the damage type and "
          "cause (\"taking acid damage from the ground (spitter acid)\", an unseen or unknown cause says so), at "
          "most one event per cause (damage type and cause) per 5 s; a new cause gets its own event at once, read "
          "or not; at most 4 attacker causes per 5 s, a further new attacker is dropped and counted as \"+N more causes not "
          "reported\" on your next attack event (ground acid and fire are exempt from that cap); a job that stepped out of ground fire "
          "reports \"moved out of ...\"; a character without a job reports \"moved out of ... while idle\", and "
          "step_out_refused once per reason when it couldn't step out: no safe way out, the way kept closing, not out "
          "within 5 s, stopped on a rail, the ground, the way or the rails unreadable, or an internal error.")
    async def get_events(since_id: Annotated[int | None, Field(ge=0)] = None) -> str:
        b = await game.bridge()
        r = await b.read_events(since_id)
        evs = as_list(r.get("events"))
        return (event_lines(evs[-50:]) + acknowledge(evs)) if evs else f"No new events (last id {r.get('last_id')})."

    @tool("Block until new chat or a new event arrives (returns as soon as anything arrives), or timeout_s passes. "
          "Use one wait per call and react to what it returns.")
    async def wait_for_events(timeout_s: Annotated[float, Field(ge=1, le=3600)] = 30) -> str:
        b = await game.bridge()
        deadline = time.monotonic() + timeout_s
        while True:
            chat = as_list((await b.read_chat()).get("messages"))
            evs = as_list((await b.read_events()).get("events"))
            if chat or evs:
                return "\n".join(x for x in (chat_lines(chat), event_lines(evs)) if x) + acknowledge(evs)
            if time.monotonic() >= deadline:
                return f"Nothing new in {timeout_s:g}s."
            await asyncio.sleep(0.5)

    # --------------------------------------------------- instant actions

    @tool("Show people watching a short line about what you are doing (up to 120 characters). It appears under "
          "your character's name in the game and under your camera in /follow-cam and /follow-cams, followed by what "
          "your character is doing right now. It replaces the previous line; an empty text clears it.")
    async def set_status(text: Annotated[str, Field(max_length=120)] = "") -> str:
        r = await game.call("set_status", {"text": text})
        return "Status cleared." if r.get("cleared") else f"Status: {r.get('status')}"

    @tool("Say something in game chat as your character: at once, or with queued=true when the jobs queued before "
          "it have run (so an announcement doesn't come before the work it describes).")
    async def say(text: Annotated[str, Field(min_length=1, max_length=4000, description="cut to 400 characters in game")],
                  queued: bool = False) -> str:
        if queued:
            return await run_job({"type": "say", "text": text}, None)
        await game.call("say", {"text": text})
        return "Said."

    @tool("Queue a technology for research for your force.")
    async def start_research(technology: str) -> str:
        r = await game.call("start_research", {"technology": technology})
        return f"Research queued: {r['technology']}."

    @tool("Every technology for your force: internal name (exactly what start_research takes), display label, status "
          "(researched / in-progress / queued / available / trigger / locked), prerequisites, and the total research "
          "bill per science pack. Default status='available' — the unlocked-but-unresearched set, the immediate want "
          "for planning; 'all' for the whole tree, or search=<substring> to filter by name. The live research queue "
          "with its order is always included, so queueing and cancelling are verifiable.")
    async def list_technologies(
        status: Literal["researched", "in-progress", "queued", "available", "trigger", "locked", "all"] | None = None,
        search: str | None = None,
    ) -> str:
        p = {k: v for k, v in (("status", status), ("search", search)) if v}
        return fmt.tech_tree(await game.call("list_technologies", p))

    @tool("Remove a technology from the research queue — queued, not-yet-started techs only (the research in progress "
          "is refused: cancelling it would discard its progress). Returns the queue order after the removal.")
    async def cancel_research(technology: str) -> str:
        r = await game.call("cancel_research", {"technology": technology})
        q = ", ".join(as_list(r.get("queue"))) or "empty"
        out = f"Removed {r['removed']} from the research queue. Queue now: {q}."
        dropped = as_list(r.get("dropped"))
        if dropped:
            out += f" WARNING: the engine dropped {', '.join(dropped)} from the queue as well."
        if r.get("note"):
            out += f" ({r['note']})"
        return out

    @tool("Set your force's whole research queue in this order. Every name is checked first; unknown, researched, "
          "trigger (in-game action) and unavailable techs, duplicates and techs whose prerequisites are neither "
          "researched nor earlier in the list are refused with the reason, and then nothing changes. Techs left out "
          "are removed; the research in progress stays first when the list leaves it out.")
    async def reorder_research(
        queue: Annotated[list[str], Field(min_length=1, max_length=30, description="technology names, first = next")],
    ) -> str:
        r = await game.call("reorder_research", {"queue": queue})
        out = f"Research queue now: {', '.join(as_list(r.get('queue'))) or 'empty'}."
        if r.get("kept_current"):
            out += f" {r['kept_current']} is in progress and stays first."
        if as_list(r.get("removed")):
            out += f" Removed from the queue: {', '.join(as_list(r['removed']))}."
        if as_list(r.get("dropped")):
            out += f" WARNING: the engine dropped {', '.join(as_list(r['dropped']))}."
        if r.get("note"):
            out += f" ({r['note']})"
        return out

    @tool("Move a gun, ammo and/or armor from your main inventory into your equipment slots, put armor equipment "
          "(energy shields, batteries, solar panels, personal laser defense, exoskeletons, personal roboports...) "
          "into the worn armor's grid (first free spot, like shift-click), and/or unequip slots (unequip=[\"ammo\"] "
          "moves the ammo slot's contents back to the main inventory; \"armor_equipment\" empties the grid; crafted "
          "or picked-up ammo goes into the gun's ammo slot by itself).")
    async def equip(gun: str | None = None, ammo: str | None = None, armor: str | None = None,
                    armor_equipment: Annotated[dict[str, int] | None, Field(
                        description='equipment item -> count into the armor grid, e.g. {"energy-shield-equipment": 2}')] = None,
                    unequip: list[Literal["gun", "ammo", "armor", "armor_equipment"]] | None = None) -> str:
        if not (gun or ammo or armor or armor_equipment or unequip):
            raise ValueError("give gun, ammo, armor, armor_equipment and/or unequip")
        params: dict[str, Any] = {"gun": gun, "ammo": ammo, "armor": armor, "unequip": unequip}
        if armor_equipment:
            params["armor_equipment"] = armor_equipment
        r = await game.call("equip", params)
        moved = as_list(r.get("unequipped"))
        head = f"Moved {', '.join(moved)} to the main inventory. " if moved else ""
        out = head + f"Equipped — gun {r.get('gun') or 'none'}, ammo {fmt.items_text(r.get('ammo')) or 'none'}, armor {r.get('armor') or 'none'}."
        placed = r.get("placed_equipment")
        if placed:
            out += f"\nPlaced in the armor grid: {fmt.items_text(placed)}."
        for note in as_list(r.get("equipment_notes")):
            out += f"\n  {note}"
        gr = r.get("grid")
        if gr:
            eq = fmt.items_text(gr.get("equipment")) or "empty"
            out += (f"\nGrid {gr.get('width')}x{gr.get('height')}: {eq}; shield {gr.get('shield', 0)}/{gr.get('max_shield', 0)}"
                    f", batteries {gr.get('battery_mj', 0)}/{gr.get('battery_capacity_mj', 0)} MJ, solar {gr.get('solar_kw', 0)} kW.")
        return out

    @tool("Leave the vehicle you are in.")
    async def exit_vehicle() -> str:
        r = await game.call("exit_vehicle", {})
        return f"Out of the {r['exited']} at ({r['position']['x']:.1f}, {r['position']['y']:.1f})."

    @tool("Set a train's schedule (existing stop names, in order) and switch it to automatic. Each stop waits by "
          "the shorthand wait (\"full\", \"empty\" or seconds; default 5 s) or by conditions: a list of "
          "{type, seconds?, item?, compare?, count?, join?} — full, not_full, empty, not_empty (cargo), time and "
          "inactivity (seconds), item_count/fluid_count (item, compare, count), passenger_present, "
          "passenger_not_present, fuel_full; join (\"or\" default, or \"and\") ties a condition to the one before, "
          "AND binds tighter than OR (as in the game). Example: loader [{type: full}], unloader [{type: empty}, "
          "{type: inactivity, seconds: 10, join: or}]. The train's interrupts are kept on mod "
          f"{fmt_version(SCHEDULE_INTERRUPTS_MIN_MOD)}+ (older mods may drop them; the reply warns). The reply lists "
          "every stop's conditions as the game took them.")
    async def set_train_schedule(train_id: int, stops: Annotated[list[TrainStop], Field(min_length=1, max_length=10)]) -> str:
        uses_conditions = any(s.conditions for s in stops)
        if uses_conditions:
            # An older mod would apply 5 s waits instead: learn the live version
            # (binding reports it) before anything is sent, and refuse while unknown.
            await game.bridge()
            v = getattr(game, "mod_version", None)
            if v is None:
                raise ToolError(f"wait conditions need mod {fmt_version(SCHEDULE_CONDITIONS_MIN_MOD)}+ and the live "
                                "game server's factorio-mcp version is unknown — use the wait shorthand "
                                "(\"full\", \"empty\" or seconds), or update the server mod")
            if v < SCHEDULE_CONDITIONS_MIN_MOD:
                raise ToolError(f"wait conditions need mod {fmt_version(SCHEDULE_CONDITIONS_MIN_MOD)}+; the live game "
                                f"server runs factorio-mcp {fmt_version(v)} — use the wait shorthand "
                                "(\"full\", \"empty\" or seconds) until the server mod is updated")
        r = await game.call("set_train_schedule", {"train_id": train_id,
                                                   "stops": [s.model_dump(exclude_none=True) for s in stops]})
        if uses_conditions and "schedule" not in r:
            raise ToolError(f"Train #{r.get('train_id', train_id)}: the game server's mod is older than "
                            f"{fmt_version(SCHEDULE_CONDITIONS_MIN_MOD)} and ignored the conditions (every stop now "
                            "waits 5 s). Set the schedule again with the wait shorthand, or update the server mod.")
        out = f"Train #{r['train_id']} set to automatic with {r['stops']} stop(s)."
        for i, line in enumerate(as_list(r.get("schedule")), start=1):
            out += f"\n  {i}. {line}"
        if r.get("interrupts"):
            out += f"\nKept its {r['interrupts']} interrupt(s)."
        if r.get("interrupts_lost"):
            out += (f"\nThe train lost its {r['interrupts_lost']} interrupt(s): the game refused them back "
                    "— set them again in the train's schedule.")
        if r.get("interrupts_unknown"):
            out += ("\nCould not read the train's interrupts before writing: if it had any, they may be gone "
                    "— check the train's schedule.")
        if not any(k in r for k in ("interrupts", "interrupts_lost", "interrupts_unknown")):
            v = getattr(game, "mod_version", None)
            if v is None or v < SCHEDULE_INTERRUPTS_MIN_MOD:
                running = "an unknown factorio-mcp version" if v is None else f"factorio-mcp {fmt_version(v)}"
                out += (f"\nThe game server runs {running}; interrupts are only kept from "
                        f"{fmt_version(SCHEDULE_INTERRUPTS_MIN_MOD)} on: if the train had any, writing the schedule "
                        "may have dropped them — check the train's schedule.")
        return out + ("" if r.get("fueled") else "\nIts locomotives have no fuel.")

    @tool("Create a new body for your character at the spawn point (after death), with the scenario's respawn kit.")
    async def respawn() -> str:
        r = await game.call("respawn", {})
        at = f"({r['position']['x']:.1f}, {r['position']['y']:.1f})"
        return f"Your character already has a body at {at}." if r.get("already_existed") else f"Respawned at {at}."

    # --------------------------------------------------------------- jobs

    @tool("Walk to a map position with the game pathfinder at normal walking speed. The goal must be on explored "
          "ground or within the exploration radius (default 64 tiles) of you. Standing in or flush against a building, "
          "you first try to step clear of it; if that fails, the walk goes on with the normal no-path handling "
          "(mod 0.4.2+; older mods may find no path).")
    async def walk_to(x: Coord, y: Coord, arrive_within: Annotated[float, Field(ge=0.5, le=10)] = 1.0,
                      wait_s: WaitS = None, replace: Replace = False) -> str:
        return await run_job({"type": "walk_to", "target": {"x": x, "y": y}, "arrive_within": arrive_within}, wait_s, replace)

    @tool("Board the nearest free car or tank (fuelling it from your inventory if needed) and drive to a position "
          "along a pathfinder route that keeps clear of your buildings, water and cliffs. Never rams your own "
          "buildings: among them it drives slowly, brakes and backs off, and if the way stays blocked it stops and "
          "names the building; with no route it drives a goal within 12 tiles directly (still guarded) and "
          "refuses longer trips (walk instead). Parked tight among buildings it first takes a short guarded leg out "
          "(backing up if the way lies behind), a built-over goal becomes the nearest open spot by it, and wedged "
          "right beside a building it won't move at all (mod 0.3.8). A corner tighter than its turning circle, or a "
          "waypoint it missed, is taken by shunting: it stops and turns in short crawl-speed moves back and forth, "
          "each guarded in its own direction right before and while it moves, at most "
          f"{SHUNT_MAX_PER_CORNER} moves per corner and {SHUNT_MAX_PER_DRIVE} per drive; out of moves at a corner it "
          "stops and names its position, the corner, the building in the way (or else the nearest one) and the moves "
          "used; a missed waypoint it can't turn toward is handled as before (new route, blocked report); a parked drive "
          f"reports its shunting moves. Shunting needs mod {fmt_version(DRIVE_SHUNT_MIN_MOD)}; with older mods "
          "such a corner ends in re-routing and then 'kept losing the route' or a report naming the building in "
          "the way. "
          "A building whose collision data can't be read counts as solid: it stops there and says so, without "
          "backing off, shunting or re-routing around it; a vehicle whose own collision data can't be read isn't "
          f"driven at all (mod {fmt_version(DRIVE_SHUNT_MIN_MOD)}). "
          "Route and guard need mod 0.3.7; older mods steer straight.")
    async def drive_to(x: Coord, y: Coord, arrive_within: Annotated[float, Field(ge=2, le=15)] = 3,
                       wait_s: WaitS = None, replace: Replace = False) -> str:
        return await run_job({"type": "drive_to", "target": {"x": x, "y": y}, "arrive_within": arrive_within}, wait_s, replace)

    @tool("Collect items lying on the ground — a destroyed chest's spill, a destroyed belt's cargo — walking over "
          "everything within radius of the point (default: where you stand, 5 tiles) into your inventory. Characters "
          "do not pick items up by merely walking past them, so this sweeps explicitly. Ground items don't despawn; "
          "a character corpse (which does) is emptied with extract_items at its position.")
    async def pick_up(x: Coord | None = None, y: Coord | None = None,
                      radius: Annotated[float, Field(ge=0.5, le=25)] = 5,
                      wait_s: WaitS = None, replace: Replace = False) -> str:
        if (x is None) != (y is None):
            raise ValueError("give both x and y, or neither (to pick up where you stand)")
        task: dict[str, Any] = {"type": "pick_up", "radius": radius}
        if x is not None:
            task["target"] = {"x": x, "y": y}
        return await run_job(task, wait_s, replace)

    @tool("Persistent job: follow a player at a distance until cancelled. Replaces your current jobs.")
    async def follow_player(player: str | None = None, distance: Annotated[float, Field(ge=1, le=10)] = 3) -> str:
        return await run_job({"type": "follow_player", "player": player, "distance": distance}, 0, True)

    @tool("Mine by hand (vanilla mining time and reach): either the thing at x,y, or `count` mining operations "
          'of a resource name ("iron-ore", "coal", "stone", "tree", "rock", ...) found on explored ground within 200 tiles. '
          "One operation = 1 ore from a patch, or one whole tree/rock: count=2 with \"rock\" mines two rocks "
          "(a big rock gives about 20–25 stone). At x,y one of your buildings covering the point wins (it is taken "
          "down into your inventory like deconstruct, power guard included); otherwise the ore, tree or rock there.")
    async def mine(x: float | None = None, y: float | None = None, resource: str | None = None,
                   count: Annotated[int | None, Field(ge=1, le=200)] = None,
                   wait_s: WaitS = None, replace: Replace = False) -> str:
        pos = xy(x, y)
        if (resource is None) == (pos is None):
            raise ValueError("give either a position (x and y) or a resource name")
        task = ({"type": "mine", "resource": resource, "count": count} if resource
                else {"type": "mine", "target": pos, "count": count})
        return await run_job(task, wait_s, replace)

    @tool("Place a building from your inventory (walks within build range, steps out of the footprint; normal "
          "placement rules; a building that collides with characters is refused while another character stands in "
          "its footprint, naming who it is — belts, rails and the like are placed under a character as usual). "
          "Inserters: their direction is the side they pick up from (facing north = picks from the "
          "north tile, drops south); or pass drop_to / pickup_from and the direction is worked out.")
    async def place_entity(item: str, x: Coord, y: Coord, direction: Direction | None = None,
                           underground_type: Annotated[Literal["input", "output"] | None, Field(description="underground belts: input = entrance, output = exit")] = None,
                           drop_to: Annotated[Point | None, Field(description=DROP_TO)] = None,
                           pickup_from: Annotated[Point | None, Field(description=PICKUP_FROM)] = None,
                           fast_replace: Annotated[bool, Field(description="if one of your buildings is in the way, swap it like a "
                                                               "player does (it goes to your inventory, its contents into the new one); "
                                                               "placing the SAME item refreshes it — the old one returns to your "
                                                               "inventory and the new one is placed fresh (wall maintenance); "
                                                               "otherwise the placement fails")] = False,
                           wait_s: WaitS = None, replace: Replace = False) -> str:
        direction = resolve_direction(x, y, direction, drop_to, pickup_from)
        return await run_job({"type": "place", "item": item, "position": {"x": x, "y": y}, "direction": direction,
                              "underground_type": underground_type, "fast_replace": fast_replace}, wait_s, replace)

    async def craft_plan(recipe: str, count: int | None, item_count: int | None) -> tuple[int, str]:
        """Recipe runs for a count or a piece request, and the reply line that
        states crafts, expected items and the ingredient bill."""
        r = await game.call("describe_prototype", {"names": [recipe]})
        rp = (r.get(recipe) or {}).get("recipe")
        if not rp:
            raise ValueError(f"no recipe called '{recipe}' — check the name with describe_prototype")
        products = {k: v for k, v in (rp.get("products") or {}).items() if v}
        main = recipe if recipe in products else (next(iter(products)) if len(products) == 1 else None)
        if item_count is not None:
            if main is None:
                raise ValueError(f"{recipe} has no single main product to count items of — use count (recipe runs) instead")
            crafts = math.ceil(item_count / products[main])
        else:
            crafts = count or 1
        if crafts > CRAFT_MAX:
            raise ValueError(f"{item_count} {main} needs {crafts} crafts; a craft job takes at most {CRAFT_MAX} crafts "
                             f"— split it into several jobs")
        made = []
        for name, per in products.items():
            bit = f"{fmt.num(per * crafts)} {name}"
            notes = [f"{fmt.num(per)} per craft"] if per != 1 else []
            if item_count is not None and name == main:
                notes.append(f"{item_count} requested")
                extra = per * crafts - item_count
                if extra > 0:
                    notes[-1] += f", {fmt.num(extra)} extra from rounding up to whole crafts"
            made.append(bit + (f" ({'; '.join(notes)})" if notes else ""))
        line = f"{crafts} craft{'' if crafts == 1 else 's'} of {recipe} -> {', '.join(made)}"
        ings = rp.get("ingredients") or {}
        if ings:
            line += ("; ingredients for these crafts: " + ", ".join(f"{fmt.num(n * crafts)} {k}" for k, n in ings.items())
                     + " from what you carry (a missing intermediate is hand-crafted from its own ingredients; the "
                     "done report lists what was actually taken)")
        if item_count is None and any(per != 1 for per in products.values()):
            line += ". Note: count = recipe runs, not pieces; item_count asks for pieces"
        return crafts, line + "."

    @tool("Hand-craft with your character's crafting queue (real crafting time; missing intermediates are queued too "
          "and reported). Give EITHER count = recipe executions (default 1; one transport-belt craft makes 2 belts, "
          "one copper-cable craft makes 2 cables) OR item_count = pieces of the product wanted (rounded up to whole "
          "crafts: item_count=5 belts runs 3 crafts, 6 belts). The reply states crafts, expected items and the "
          "ingredient bill. Ingredients come from what you carry, not from chests; completion reports crafts, items "
          "made vs items in pocket, ingredients taken and any partial start, and the job fails with instructions if "
          "results can't fit.")
    async def craft_items(recipe: str,
                          count: Annotated[int | None, Field(ge=1, le=CRAFT_MAX, description="recipe executions (default 1)")] = None,
                          item_count: Annotated[int | None, Field(ge=1, le=100000, description="pieces of the product wanted, instead of count")] = None,
                          wait_s: WaitS = None, replace: Replace = False) -> str:
        if count is not None and item_count is not None:
            raise ValueError("give either count (recipe runs) or item_count (pieces), not both")
        crafts, line = await craft_plan(recipe, count, item_count)
        task: dict[str, Any] = {"type": "craft", "recipe": recipe, "count": crafts}
        if item_count is not None:
            task["item_count"] = item_count  # count goes along: a mod before 0.3.7 ignores item_count
        try:
            out = await run_job(task, wait_s, replace)
        except (ToolError, ModError) as e:
            raise ToolError(f"{e}\nPlan was: {line}") from e
        return f"Plan: {line}\n{out}"

    @tool("Free your inventory: move everything EXCEPT the kept items into the container at x,y (walks within reach; "
          "one insert job). Use before demolishing or picking up a lot. Equipped gun/ammo/armor are not touched.")
    async def stash_items(x: Coord, y: Coord,
                          keep: Annotated[list[str] | None, Field(description="item names to keep in your inventory, e.g. [\"transport-belt\", \"inserter\"]")] = None,
                          wait_s: WaitS = None, replace: Replace = False) -> str:
        r = await game.call("check_inventory", {})
        inv = r.get("inventory") or {}
        keep_set = set(keep or [])
        moving = {k: int(v) for k, v in inv.items() if k.split("@")[0] not in keep_set and k not in keep_set and int(v) > 0}
        if not moving:
            return "Nothing to stash — everything in your inventory is on the keep list."
        return await run_job({"type": "insert", "target": {"x": x, "y": y}, "items": moving}, wait_s, replace, True)

    @tool("Move items from your inventory into the entity at x,y (walks within reach). "
          "Belt tiles too: the items land on that tile's own lanes, up to 8 per tile. Only your main inventory "
          "is handed out (mod 0.5.0+; older mods may also take from your ammo slots, armor and trash): equipped "
          "gun ammo, guns, armor and trash stay with you, and a shortfall says how many of the item are still "
          "there.")
    async def insert_items(x: Coord, y: Coord, items: Items, optional: Annotated[bool, Field(description="true: if this fails, the jobs queued after it still run (e.g. a fuel top-up)")] = False,
                           wait_s: WaitS = None, replace: Replace = False) -> str:
        return await run_job({"type": "insert", "target": {"x": x, "y": y}, "items": items}, wait_s, replace, optional)

    def mod_gate(tool_name: str) -> None:
        """Refuse a tool (or plan step) the live mod is too old for; unknown version -> allowed
        (call after game.bridge(): the bind learns the version)."""
        need = TOOL_MIN_MOD[tool_name]
        v = getattr(game, "mod_version", None)
        if v is not None and v < need:
            raise ToolError(f"{tool_name} needs factorio-mcp mod {fmt_version(need)} on the game server (it runs "
                            f"{fmt_version(v)}) — ask the coordinator to update the server mod")

    @tool("Repair with repair packs from your inventory, like a player: radius 0 (default) repairs our building at "
          f"x, y; a radius up to {REPAIR_MAX_RADIUS} repairs every damaged entity of ours on explored ground within "
          "it, worst health first (ghosts, remnants and characters are skipped). Walks within reach of each, heals "
          "one at a time, rechecking it right before every repair step. Numbers from the repair pack's prototype: "
          "durability 300 at speed 2 = 600 HP per pack, used up at 1 durability per tick = 120 HP/s (walls have "
          "repair modifier 2: 1200 HP per pack, 240 HP/s); a started pack stays in your inventory with what it has "
          "left. Ends when everything in scope is at full health, the packs run out or the rest can't be reached: "
          "the report names each entity with HP before→after, the HP restored and packs used, and (marked PARTIAL) "
          "what is still damaged and why, what was skipped (unreachable, gone, moved to another surface, health or "
          "repair speed unreadable) (an entity healed for 3x its max health without staying repaired is "
          f"given up; at most {REPAIR_MAX_TARGETS} entities per job, the rest are counted). On foot only. Nothing "
          "damaged = done; no repair packs at the start = failed; nothing repaired at all = failed. "
          f"Needs mod {fmt_version(TOOL_MIN_MOD['repair'])}; older mods don't offer it.")
    async def repair(x: Coord, y: Coord,
                     radius: Annotated[float, Field(ge=0, le=REPAIR_MAX_RADIUS, description=(
                         "0 = only the building at x, y; otherwise every damaged own entity within this many tiles"))] = 0,
                     wait_s: WaitS = None, replace: Replace = False) -> str:
        await game.bridge()  # the bind learns the live mod version
        mod_gate("repair")
        return await run_job({"type": "repair", "target": {"x": x, "y": y}, "radius": radius}, wait_s, replace)

    @tool("Put ONE item type into many of your own buildings in an area with one job (needs mod 0.4.0; older "
          "mods don't have it: the tool is hidden there and a call is refused with the version). Targets: your "
          "force's buildings on explored ground matching entity_name OR entity_type (one is required), within "
          f"radius (max {DISTRIBUTE_MAX_RADIUS}) around x,y (default: around you) or in the rectangle x1,y1,x2,y2 "
          f"(sides max {DISTRIBUTE_MAX_SIDE}); more than {DISTRIBUTE_MAX_TARGETS} targets is refused. Give exactly "
          "one: count = a total split evenly (the remainder goes to the targets holding the least), or fill_to = "
          "top every target up to that many, counting what it holds. Items come only from your MAIN inventory "
          "(never your gun's ammo or armor). Fuel goes into the fuel slot of buildings that burn it, ammo into "
          "turrets, anything else into the input. Holding less than needed spreads what you hold evenly, and what "
          "one target doesn't take is re-split over the targets not yet visited. Refused up front (nothing "
          "queued): no matching target, more than the limit, and, with no earlier jobs pending, none that accepts "
          "the item or none of it held; with jobs pending the plan is a preview and the job re-plans at start. "
          "The reply shows the plan (targets in visiting order, shares, shortfall) first; dry_run=true only plans. "
          "The job walks nearest-next with normal walking and reach, rechecks each target right before inserting, "
          "and skips it with a reason: wrong fuel category, does not accept, full, occupied (another item), "
          "already at fill_to, gone, not ours, unreachable (after 2 approach tries), out of items. It ends with "
          "what went into each target (what the game accepted), the skipped ones by reason with positions, and "
          "the shortfall (how much you held if too little, and how much was not delivered), marked "
          "PARTIAL; it fails only when nothing went in.")
    async def distribute_items(
        item: Annotated[str, Field(description='item to hand out, e.g. "coal" ("name@quality" for other qualities)')],
        entity_name: Annotated[str | None, Field(description='target buildings by entity name, e.g. "boiler", "stone-furnace"')] = None,
        entity_type: Annotated[str | None, Field(description='target buildings by entity type, e.g. "furnace", "ammo-turret"')] = None,
        count: Annotated[int | None, Field(ge=1, le=DISTRIBUTE_MAX_AMOUNT, description="total to split evenly over the targets")] = None,
        fill_to: Annotated[int | None, Field(ge=1, le=DISTRIBUTE_MAX_AMOUNT, description="top every target up to this many of the item")] = None,
        x: float | None = None, y: float | None = None,
        radius: Annotated[float | None, Field(gt=0, le=DISTRIBUTE_MAX_RADIUS, description="circle around x, y (default: around you)")] = None,
        x1: AreaX1 = None, y1: float | None = None, x2: float | None = None, y2: float | None = None,
        dry_run: Annotated[bool, Field(description="only show the plan, queue nothing")] = False,
        optional: Annotated[bool, Field(description="true: if this fails, the jobs queued after it still run")] = False,
        wait_s: WaitS = None, replace: Replace = False,
    ) -> str:
        task = distribute_task(item, entity_name, entity_type, count, fill_to, x, y, radius, x1, y1, x2, y2)
        await game.bridge()  # the bind learns the live mod version
        mod_gate("distribute_items")
        params = {k: v for k, v in task.items() if k != "type"}
        if replace:
            params["replace"] = True  # the queue is dropped first: nothing stays pending
        # With earlier jobs pending the mod only previews (inventory and
        # acceptance may change before the job starts; it re-plans then).
        plan = await game.call("plan_distribution", params)
        text = distribute_plan_text(plan)
        if dry_run:
            return f"{text}\nDry run: nothing queued."
        if not plan.get("planned") and not plan.get("preview"):
            out = distribute_plan_text(plan, "Nothing to do: ") + "\nNo job queued."
            if replace:
                # a valid request with no work still honours replace (refusals
                # and dry runs above leave the queue alone)
                r = await game.call("cancel", {"all": True})
                game.new_queue()
                out += f" replace=true cancelled your {r.get('cancelled', 0)} running/queued job(s)."
            return out
        try:
            out = await run_job(task, wait_s, replace, optional)
        except (ToolError, ModError) as e:
            raise ToolError(f"{e}\n{distribute_plan_text(plan, 'Plan was: ')}") from e
        return f"{text}\n{out}"

    @tool("Take items out of the entity at x,y into your inventory: specific counts, or all=true (walks within reach). "
          "Belt tiles too: takes what is on that tile's lanes right now (a full tile holds up to 8 items; belts have no "
          "other inventory, so all=true empties the tile).")
    async def extract_items(x: Coord, y: Coord, items: Items | None = None, all: bool = False, optional: Annotated[bool, Field(description="true: if this fails, the jobs queued after it still run (e.g. a fuel top-up)")] = False,
                            wait_s: WaitS = None, replace: Replace = False) -> str:
        if items is None and not all:
            raise ValueError("pass items with counts, or all=true")
        return await run_job({"type": "extract", "target": {"x": x, "y": y}, "items": items, "all": all}, wait_s, replace,
                             optional)

    @tool("Queue a job that waits until a condition holds, so the jobs queued after it don't race the game "
          "(smelting not finished yet, research not done yet). Give exactly one: seconds; or item (with count) in "
          "the entity at x,y, or in your own inventory without x,y; or research (a technology name). It fails "
          "after timeout_s (default 300), and like any failure that cancels the jobs queued after it.")
    async def wait_until(seconds: Annotated[float | None, Field(ge=0, le=3600)] = None,
                         item: str | None = None, count: Annotated[int, Field(ge=1, le=100000)] = 1,
                         x: float | None = None, y: float | None = None, research: str | None = None,
                         timeout_s: Annotated[float, Field(ge=1, le=3600)] = 300,
                         optional: Annotated[bool, Field(description="true: timing out doesn't cancel the jobs queued after it")] = False,
                         wait_s: WaitS = None, replace: Replace = False) -> str:
        if sum(v is not None for v in (seconds, item, research)) != 1:
            raise ValueError("give exactly one of seconds, item or research")
        task: dict[str, Any] = {"type": "wait_until", "timeout_s": timeout_s}
        if seconds is not None:
            task["seconds"] = seconds
        elif research is not None:
            task["research"] = research
        else:
            task["item"], task["count"] = item, count
            at = xy(x, y, "entity to watch")
            if at:
                task["at"] = at
        return await run_job(task, wait_s, replace, optional)

    def need_set_recipe_direction(hint: str) -> None:
        """Older mods ignore set_recipe's direction (the machine keeps facing
        north); refuse it once the live version is known. Unknown -> allowed."""
        mv = getattr(game, "mod_version", None)
        if mv is not None and mv < SET_RECIPE_DIRECTION_MIN_MOD:
            raise ValueError(f"set_recipe with direction needs factorio-mcp {fmt_version(SET_RECIPE_DIRECTION_MIN_MOD)}"
                             f" (the server runs {fmt_version(mv)}) — {hint}")

    async def need_recipe_clear_mod() -> None:
        # bind first: the version is known after it even if the earlier probe failed
        await game.bridge()
        v = getattr(game, "mod_version", None)
        if v is not None and v < RECIPE_CLEAR_MIN_MOD:
            raise ToolError(f"clearing a recipe needs factorio-mcp mod {fmt_version(RECIPE_CLEAR_MIN_MOD)} on the "
                            f"game server (it runs {fmt_version(v)})")

    @tool("Set the recipe of the crafting machine at x,y (walks within reach). clear=true (or no recipe) removes "
          "the recipe like the GUI does, e.g. to idle a cracking plant; whatever was inside comes back to you. "
          "direction turns it afterwards: an assembling machine only takes a direction once it has a fluid recipe "
          "(one placed without one faces north).")
    async def set_recipe(x: Coord, y: Coord, recipe: str | None = None, clear: bool = False,
                         direction: Direction | None = None, wait_s: WaitS = None,
                         replace: Replace = False) -> str:
        if recipe is not None and not recipe.strip():
            recipe = None  # "" is how agents tried to clear before
        if clear and recipe is not None:
            raise ValueError("give either recipe or clear=true, not both")
        task: dict[str, Any] = {"type": "set_recipe", "target": {"x": x, "y": y}}
        if recipe is None:
            if direction is not None:
                raise ValueError("direction needs a recipe; clearing leaves the machine as it is")
            await need_recipe_clear_mod()
            task["clear"] = True
        else:
            task["recipe"] = recipe
        if direction is not None:
            await game.bridge()  # the bind learns the live mod version before the check
            need_set_recipe_direction("use rotate_entity after set_recipe")
            task["direction"] = direction
        return await run_job(task, wait_s, replace)

    @tool("Set a splitter's input priority, output priority and/or item filter, like the splitter GUI (walks "
          "within reach). left/right are seen looking along the splitter's direction of travel: facing north, "
          "left = west and right = east. 'none' clears a priority; filter=\"\" clears the filter. A filter "
          "sends that item to the output priority side (left if none is set) and everything else to the other.")
    async def set_splitter(x: Coord, y: Coord,
                           input_priority: Annotated[Literal["left", "right", "none"] | None, Field(description="which input is drained first")] = None,
                           output_priority: Annotated[Literal["left", "right", "none"] | None, Field(description="which output is filled first (the other only gets the overflow)")] = None,
                           filter: Annotated[str | None, Field(description="item name to filter (\"name@quality\" for other qualities); \"\" clears it")] = None,
                           wait_s: WaitS = None, replace: Replace = False) -> str:
        if input_priority is None and output_priority is None and filter is None:
            raise ValueError("give at least one of input_priority, output_priority or filter")
        task: dict[str, Any] = {"type": "set_splitter", "target": {"x": x, "y": y}}
        if input_priority is not None:
            task["input_priority"] = input_priority
        if output_priority is not None:
            task["output_priority"] = output_priority
        if filter is not None:
            task["filter"] = filter
        return await run_job(task, wait_s, replace)

    @tool("Rotate the entity at x,y one step, or to a 16-way direction (walks within reach). An inserter's "
          "direction is the side it PICKS UP FROM — facing north it picks from the north tile and drops south, "
          "NOT where it drops.")
    async def rotate_entity(x: Coord, y: Coord, direction: Direction | None = None,
                            wait_s: WaitS = None, replace: Replace = False) -> str:
        return await run_job({"type": "rotate", "target": {"x": x, "y": y}, "direction": direction}, wait_s, replace)

    async def dry_run(steps: list[BuildStep], auto_craft: bool) -> str:
        """Checks a plan without building: item bill vs inventory, recipe
        validity, placement against the current map, overlaps between steps."""
        inv = (await game.call("check_inventory", {})).get("inventory") or {}
        need = Counter(s.item for s in steps)
        for s in steps:  # items to insert into placed entities come from the inventory too
            for k, n in (s.insert or {}).items():
                need[k] += n
        missing = {k: n - inv.get(k, 0) for k, n in need.items() if n > inv.get(k, 0)}
        names = sorted({s.item.split("@")[0] for s in steps} | {s.recipe for s in steps if s.recipe})
        # item keys like "coal@rare" in insert lists don't need prototypes here
        protos: dict[str, Any] = {}
        for i in range(0, len(names), 10):
            protos.update(await game.call("describe_prototype", {"names": names[i:i + 10]}))
        problems: list[str] = []
        for i, s in enumerate(steps, 1):
            if s.recipe:
                rp = (protos.get(s.recipe) or {}).get("recipe")
                if not rp:
                    problems.append(f"step {i}: no recipe called '{s.recipe}'")
                elif rp.get("enabled") is False:
                    problems.append(f"step {i}: recipe {s.recipe} is not unlocked")
        # overlaps between steps (footprints from prototypes; 90° turns swap axes)
        rects = []
        for i, s in enumerate(steps, 1):
            p = (protos.get(s.item.split("@")[0]) or {}).get("entity") or {}
            w, h = p.get("tile_width") or 1, p.get("tile_height") or 1
            if (s.direction or 0) in (4, 12):
                w, h = h, w
            sx, sy = checks.snap(s.x, int(w)), checks.snap(s.y, int(h))  # as the mod aligns it
            rects.append((i, sx - w / 2, sy - h / 2, sx + w / 2, sy + h / 2))
        for a in range(len(rects)):
            for b_ in range(a + 1, len(rects)):
                i, ax1, ay1, ax2, ay2 = rects[a]
                j, bx1, by1, bx2, by2 = rects[b_]
                if ax1 < bx2 - 1e-6 and bx1 < ax2 - 1e-6 and ay1 < by2 - 1e-6 and by1 < ay2 - 1e-6:
                    problems.append(f"steps {i} and {j} overlap")
        blocked = []
        for i in range(0, len(steps), 24):
            batch = steps[i:i + 24]
            r = await game.call("can_place", {"placements": [
                {"item": s.item.split("@")[0], "position": {"x": s.x, "y": s.y}, "direction": s.direction} for s in batch]})
            for k, (s, res) in enumerate(zip(batch, as_list(r.get("results"))), i + 1):
                if not res.get("can_place"):
                    blocked.append(f"step {k} {s.item} at ({s.x}, {s.y}): {res.get('reason', 'blocked')}")
        lines = [f"Dry run of {len(steps)} step(s) — nothing was built."]
        lines.append(f"Items needed (placements + inserts): {fmt.items_text(dict(need))}.")
        lines.append(("Missing from your inventory: " + fmt.items_text(missing)
                      + (" (auto_craft would try to hand-craft these first)." if auto_craft else ".")) if missing
                     else "You carry every item needed.")
        lines.append(f"{len(steps) - len(blocked)}/{len(steps)} placements are free on the current map"
                     + (":" if blocked else "."))
        lines.extend("  " + b for b in blocked)
        lines.extend(problems)
        warns, ins_lines = await layout_check(
            [{"item": st.item, "x": st.x, "y": st.y, "direction": st.direction or 0} for st in steps], protos)
        if ins_lines:
            lines.append("Inserters:")
            lines.extend("  " + ln for ln in ins_lines)
        lanes = await lane_lines(steps)
        if lanes:
            lines.append("Lanes (which belt lane each inserter, drill and side-load fills):")
            lines.extend(lanes)
        if warns:
            lines.append("Layout warnings:")
            lines.extend("  " + w for w in warns)
        return "\n".join(lines)

    @tool("Build many entities as ONE job: steps are placed in order (walking within build range, items from your "
          "inventory, normal placement rules; a step with a building that collides with characters fails while another "
          "character stands in its footprint — belts, rails and the like are placed as usual), each "
          "optionally setting a recipe and inserting items. Failed steps are "
          "reported and skipped unless stop_on_error. auto_craft hand-crafts missing placeable items first. "
          "Inserter steps can give drop_to / pickup_from instead of a direction — preferred, because an inserter's "
          "direction integer is the side it PICKS UP FROM (facing north it picks from the north tile and drops "
          "south), which is easy to get backwards. Belt flow (dead-end corners, belts "
          "facing each other), what each inserter picks from / drops into, and every mining drill's one output tile "
          "(warning when neither the plan nor the ground puts a receiver on it) are checked and reported as "
          "warnings. dry_run=true only checks the plan (items, recipes, placement, overlaps, layout) without "
          "building, and says which belt lane each inserter, drill and side-load will fill.")
    async def build_plan(
        steps: Annotated[list[BuildStep], Field(min_length=1, max_length=100)],
        stop_on_error: bool = False,
        auto_craft: bool = True,
        dry_run: bool = False,
        wait_s: WaitS = None,
        replace: Replace = False,
    ) -> str:
        for st in steps:
            st.direction = resolve_direction(st.x, st.y, st.direction, st.drop_to, st.pickup_from)
        if dry_run:
            return await dry_run_plan(steps, auto_craft)
        warns, _ = await layout_check([{"item": st.item, "x": st.x, "y": st.y, "direction": st.direction or 0}
                                       for st in steps])
        note = ("\nLayout warnings (the plan was queued anyway; fix with rotate_entity or cancel with job_cancel):\n"
                + "\n".join("  " + w for w in warns)) if warns else ""
        task = {"type": "build_plan", "stop_on_error": stop_on_error, "auto_craft": auto_craft, "steps": [
            {"item": s.item, "position": {"x": s.x, "y": s.y}, "direction": s.direction, "recipe": s.recipe, "insert": s.insert,
             "underground_type": s.underground_type, "fast_replace": s.fast_replace}
            for s in steps]}
        try:
            return await run_job(task, wait_s, replace) + note
        except ToolError as e:
            raise ToolError(str(e) + note) from e

    dry_run_plan = dry_run

    @tool("Build a whole blueprint anchored so its top-left entity lands at (anchor_x, anchor_y): from an export "
          "string, or a carried blueprint by label. mode=\"hand\" (default): ONE job, you walk and place every piece "
          "(up to 1000 entities; per-step failures are reported). mode=\"ghosts\": instantly lay it down as ghosts like "
          "a player in map view — construction robots of a logistic network build it (trees/rocks in the way are "
          "marked for removal); the answer says how many ghosts a robot network covers. Check progress with area_report.")
    async def build_blueprint(
        anchor_x: Coord,
        anchor_y: Coord,
        string: Annotated[str | None, Field(description="blueprint export string")] = None,
        label: str | None = None,
        book: str | None = None,
        mode: Annotated[Literal["hand", "ghosts"], Field(description="hand = you build it; ghosts = robots build it")] = "hand",
        stop_on_error: bool = False,
        wait_s: WaitS = None,
        replace: Replace = False,
    ) -> str:
        if not string and not label:
            raise ValueError("give a blueprint export string, or the label of a carried blueprint")
        if mode == "ghosts":
            r = await game.call("place_blueprint_ghosts", {"string": string, "label": label, "book": book,
                                                           "anchor": {"x": anchor_x, "y": anchor_y}})
            blocked = as_list(r.get("blocked"))
            lines = [f"Placed {r.get('placed', 0)} ghost(s) of {r.get('entities', 0)} entities"
                     + (f" from '{r['label']}'" if r.get("label") else "")
                     + (f"; {r['already']} already built there" if r.get("already") else "")
                     + (f"; {r['trees_marked']} tree(s)/rock(s) marked for removal" if r.get("trees_marked") else "") + "."]
            if blocked:
                lines.append(f"Didn't fit ({len(blocked)}): " + "; ".join(blocked[:12]) + (" …" if len(blocked) > 12 else ""))
            if r.get("placed"):
                lines.append(f"Robot coverage: {r.get('covered', 0)} inside a logistic network, {r.get('uncovered', 0)} outside "
                             f"({r.get('construction_robots', 0)} construction robots there, {r.get('available_robots', 0)} idle). "
                             "Robots take the items from the network's storage; ghosts outside any network wait for one.")
            return "\n".join(lines)
        task = {"type": "build_blueprint", "string": string, "label": label, "book": book,
                "anchor": {"x": anchor_x, "y": anchor_y}, "stop_on_error": stop_on_error}
        return await run_job(task, wait_s, replace)

    @tool("Queue a sequence of actions (craft, insert, extract, mine, place, set_recipe, rotate, walk_to, pick_up, "
          "distribute = distribute_items) as chained jobs. Step minimums: pick_up needs mod 0.2.18, distribute needs "
          "mod 0.4.0; against an older mod an unsupported step refuses the whole plan before anything is queued or "
          "replaced, and with replace=true while the mod version is unknown such a step refuses it too (the old "
          "queue stays). If one fails, the rest is cancelled, except that a step marked optional only reports its "
          "failure. Place steps for inserters can give drop_to / pickup_from instead of a direction (an inserter's "
          "direction is the side it PICKS UP FROM — facing north it picks from the north tile and drops south, not "
          "where it drops). Waits for the last one up to wait_s and then lists every step's outcome.")
    async def run_plan(steps: Annotated[list[PlanStep], Field(min_length=1, max_length=25)],
                       wait_s: WaitS = None, replace: Replace = False) -> str:
        # piece counts -> recipe runs, all resolved before anything is queued
        craft_counts: dict[int, int] = {}
        craft_lines: list[str] = []
        for i, s in enumerate(steps):
            if s.type == "craft" and s.item_count is not None:
                if not s.recipe:
                    raise ValueError(f"step {i + 1}: a craft step needs a recipe")
                craft_counts[i], line = await craft_plan(s.recipe, None, s.item_count)
                craft_lines.append(f"Step {i + 1} plan: {line}")
        try:
            out = await queue_plan(steps, craft_counts, wait_s, replace)
        except (ToolError, ModError) as e:
            if not craft_lines:
                raise
            raise ToolError(f"{e}\n" + "\n".join(ln.replace(" plan: ", " plan was: ", 1) for ln in craft_lines)) from e
        return "\n".join(craft_lines + [out])

    async def queue_plan(steps: list[PlanStep], craft_counts: dict[int, int], wait_s: WaitS, replace: Replace) -> str:
        b = await game.bridge()
        for s in steps:
            if s.type in STEP_TOOL:
                mod_gate(STEP_TOOL[s.type])  # before replace drops the queue or any step runs
        if replace and getattr(game, "mod_version", None) is None:
            # unknown version = allowed, except when replace would drop the queue
            # first: an older mod refusing a later step would lose the old jobs
            gated = sorted({s.type for s in steps if s.type in STEP_TOOL})
            if gated:
                raise ToolError(f"mod version unknown; can't confirm {', '.join(gated)} is supported, refusing to "
                                "replace your queue — retry without replace or after reconnect")
        distribute: dict[int, dict[str, Any]] = {}
        for i, s in enumerate(steps):
            if s.type == "distribute":
                try:
                    distribute[i] = distribute_task(s.item, s.entity_name, s.entity_type, s.count, s.fill_to, s.x, s.y,
                                                    s.radius, s.x1, s.y1, s.x2, s.y2)
                except ValueError as e:
                    raise ValueError(f"step {i + 1}: {e}") from e
        if any(s.clear for s in steps):
            await need_recipe_clear_mod()  # before replace drops the queue or any step runs
        if any(s.type == "set_recipe" and s.direction is not None for s in steps):
            need_set_recipe_direction("use a rotate step after set_recipe")
        if replace:
            game.new_queue()
        chain = game.queue
        ids: list[int] = []
        for i, s in enumerate(steps):
            d = s.model_dump(exclude_none=True)
            optional = bool(d.pop("optional", False))
            if i in distribute:
                d = distribute[i]
            d.pop("drop_to", None), d.pop("pickup_from", None)
            if s.type == "place" and (s.drop_to or s.pickup_from):
                if s.x is None or s.y is None:
                    raise ValueError(f"step {i + 1}: give x and y with drop_to / pickup_from")
                d["direction"] = resolve_direction(s.x, s.y, s.direction, s.drop_to, s.pickup_from)
            if i in craft_counts:
                d["count"] = craft_counts[i]
            x, y = d.pop("x", None), d.pop("y", None)
            if x is not None and y is not None and i not in distribute:
                d["position" if s.type == "place" else ("at" if s.type == "wait_until" else "target")] = {"x": x, "y": y}
            r = await b.enqueue(d, replace=replace and i == 0, quiet=i < len(steps) - 1, chain=chain, optional=optional)
            if r.get("cancelled"):
                if not ids:
                    raise skipped()
                game.new_queue()
                raise ToolError(f"queued {len(ids)} step(s), then an earlier step failed; the rest was skipped — see get_events")
            ids.append(int(r["task_id"]))
        waited = wait_default(wait_s)
        head = "Plan queued: " + ", ".join(f"#{jid} {st.type}" for jid, st in zip(ids, steps)) + "."
        if waited <= 0:
            return head
        res = await b.wait_job(ids[-1], waited)
        if not res.finished:
            states = [await b.job(jid) for jid in ids]
            running = next((j for j in states if j.status == "running"), None)
            left = sum(1 for j in states if j.status == "queued")
            now = f"job #{running.job_id} ({running.type}) is running" if running else "the plan is still running"
            return head + f"\nStill working after {waited:g}s: {now}, {left} step(s) queued behind it. " \
                          f"Use job_status / job_wait, or job_cancel."
        outcomes = [await b.job(jid) for jid in ids]
        lines = [head] + [f"  #{jr.job_id} {jr.type}: {jr.status}{' — ' + jr.detail if jr.detail else ''}"
                          for jr in outcomes]
        failed = next((jr for jr in outcomes if jr.status == "failed" and not steps[ids.index(jr.job_id)].optional), None)
        if failed:
            game.new_queue()
            raise ToolError("\n".join(lines) + f"\nJob #{failed.job_id} ({failed.type}) failed; the steps after it were cancelled.")
        return "\n".join(lines)

    ROBOTS_MIN_MOD = (0, 3, 3)

    def robot_targets(x: float, y: float, area_radius: float | None, points: list[Point] | None,
                      include_natural: bool) -> dict[str, Any]:
        p: dict[str, Any] = {}
        if area_radius:
            p["area"] = {"center": {"x": x, "y": y}, "radius": area_radius}
            if points:
                p["targets"] = [{"x": q.x, "y": q.y} for q in points]
        else:
            p["targets"] = [{"x": x, "y": y}] + [{"x": q.x, "y": q.y} for q in points or []]
        if include_natural:
            p["include_natural"] = True
        return p

    def need_robot_mod(what: str) -> None:
        v = getattr(game, "mod_version", None)
        if v is not None and v < ROBOTS_MIN_MOD:
            raise ToolError(f"{what} needs factorio-mcp mod {fmt_version(ROBOTS_MIN_MOD)} on the game server "
                            f"(it runs {fmt_version(v)})")

    def by_name_text(by_name: Any) -> str:
        if not isinstance(by_name, dict) or not by_name:
            return ""
        parts = sorted(by_name.items(), key=lambda kv: (-kv[1], kv[0]))
        return " (" + ", ".join(f"{n} x {name}" for name, n in parts) + ")"

    def capped(items: list[Any], n: int = 12) -> str:
        return "; ".join(str(i) for i in items[:n]) + (" …" if len(items) > n else "")

    @tool("Take down your force's own buildings at x,y (the one covering that point) or all within area_radius. "
          "mode=\"hand\" (default): a job — walk there and mine them into your inventory (vanilla mining time; "
          "area_radius max 10 tiles, 50 buildings). mode=\"robots\": instantly mark them for construction robots, "
          "like a deconstruction planner in map view — any distance, no planner item, explored ground only "
          "(area_radius max 32, up to 1000 targets; points adds more single points); robots carry the items to "
          "the network's storage chests. The answer names targets outside every construction robot area and the "
          "robots available. include_natural (robots only) marks trees and rocks too. Power guard: a pole that "
          "is the only wire link of its network or the only pole powering a building that stays is refused "
          "(single point) or kept and reported unless allow_power_cut=true.")
    async def deconstruct(x: Coord, y: Coord, area_radius: Annotated[float | None, Field(ge=1, le=32)] = None,
                          allow_power_cut: Annotated[bool, Field(description="take down poles even if that cuts power")] = False,
                          mode: Annotated[Literal["hand", "robots"], Field(description="hand = you mine them; robots = mark them for construction robots")] = "hand",
                          points: Annotated[list[Point] | None, Field(max_length=100, description="mode=robots: more single points to mark in the same call")] = None,
                          include_natural: Annotated[bool, Field(description="mode=robots: also mark trees and rocks")] = False,
                          wait_s: WaitS = None, replace: Replace = False) -> str:
        if mode == "robots":
            need_robot_mod('deconstruct mode="robots"')
            p = robot_targets(x, y, area_radius, points, include_natural)
            if allow_power_cut:
                p["allow_power_cut"] = True
            r = await game.call("order_deconstruction", p)
            lines = [f"Marked {r.get('marked', 0)} for robot deconstruction{by_name_text(r.get('by_name'))}"
                     + (f"; {r['already']} already marked" if r.get("already") else "") + "."]
            kept = as_list(r.get("kept"))
            if kept:
                lines.append(f"Kept {len(kept)} pole(s) that carry power: {capped(kept, 6)} "
                             "(allow_power_cut=true to mark them anyway).")
            if r.get("outside_count"):
                lines.append(f"Outside every construction robot area ({r['outside_count']}, robots won't come): "
                             + capped(as_list(r.get("outside"))) + ".")
            lines.append(f"{r.get('construction_robots', 0)} construction robot(s) in the covering network(s), "
                         f"{r.get('available_robots', 0)} idle. Robots carry the items to the network's storage; "
                         "cancel_deconstruction takes the marks back.")
            notes = []
            if r.get("unexplored"):
                notes.append(f"{r['unexplored']} skipped on unexplored ground")
            if r.get("truncated"):
                notes.append(f"{r['truncated']} beyond the 1000-target limit left alone")
            if as_list(r.get("refused")):
                notes.append("refused by the game: " + capped(as_list(r.get("refused"))))
            if as_list(r.get("missed")):
                notes.append("not found: " + capped(as_list(r.get("missed"))))
            if notes:
                lines.append("Note: " + "; ".join(notes) + ".")
            return "\n".join(lines)
        if area_radius and area_radius > 10:
            raise ValueError('area_radius above 10 needs mode="robots" (hand demolition reaches 10 tiles)')
        if points or include_natural:
            raise ValueError('points and include_natural need mode="robots"; hand demolition takes buildings only '
                             "(trees and rocks: mine)")
        task = ({"type": "deconstruct", "area": {"center": {"x": x, "y": y}, "radius": area_radius}}
                if area_radius else {"type": "deconstruct", "target": {"x": x, "y": y}})
        if allow_power_cut:
            task["allow_power_cut"] = True
        return await run_job(task, wait_s, replace)

    @tool("Take back robot deconstruction marks (from deconstruct mode=robots or a player's planner) at x,y (the marked building covering "
          "that point), extra points, or all within area_radius (max 32). Instant, any distance, explored ground "
          "only; own buildings, plus trees and rocks with include_natural.")
    async def cancel_deconstruction(x: Coord, y: Coord, area_radius: Annotated[float | None, Field(ge=1, le=32)] = None,
                                    points: Annotated[list[Point] | None, Field(max_length=100, description="more single points")] = None,
                                    include_natural: Annotated[bool, Field(description="also unmark trees and rocks")] = False) -> str:
        r = await game.call("cancel_deconstruction", robot_targets(x, y, area_radius, points, include_natural))
        lines = [f"Unmarked {r.get('cancelled', 0)}{by_name_text(r.get('by_name'))}."]
        if as_list(r.get("missed")):
            lines.append("Not found: " + capped(as_list(r.get("missed"))) + ".")
        if r.get("unexplored"):
            lines.append(f"{r['unexplored']} skipped on unexplored ground.")
        return "\n".join(lines)

    @tool("Fight visible enemies around a point. On foot: with your equipped gun (walks into range, shoots, next "
          "target); retreats below flee_below of your health. In a car or tank (drive_to first): with the vehicle's "
          "guns and ammo — spawners and worms are shot from a stand-off point just inside the weapon's range, "
          "outside every known worm's range (+3 tiles) and reached on a line that stays outside them; a worm that "
          "outranges the weapon is left and named; units are shot where they are (idle ones out of range: it closes in); "
          "below flee_below of the VEHICLE's health it drives back to where the fight began. Mod 0.3.8+ (older mods "
          "fire on range alone): never fires where a shot would hit our own entities (explosive blast radius at the "
          "target, or anything in a cannon shell's path — auto falls back to the machine gun, else the target is "
          "left and named); enemy buildings on the map but out of sight are approached and only shot once seen, and "
          "an area beyond view is reported as out of sight, not cleared. Anchored to the radius.")
    async def fight(x: float | None = None, y: float | None = None, radius: Annotated[float, Field(ge=5, le=60)] = 20,
                    flee_below: Annotated[float | None, Field(ge=0.05, le=0.9, description="default 0.3 on foot, 0.35 in a vehicle")] = None,
                    vehicle_weapon: VehicleWeapon = "auto",
                    wait_s: WaitS = None, replace: Replace = False) -> str:
        task: dict[str, Any] = {"type": "fight", "target": xy(x, y), "radius": radius, "vehicle_weapon": vehicle_weapon}
        if flee_below is not None:
            task["flee_below"] = flee_below
        return await run_job(task, wait_s, replace)

    @tool("Persistent job: guard an area — shoot enemies that come near, refill ammo turrets and repair structures "
          "from your inventory — until cancelled. In a car or tank: the parked vehicle shoots enemies within its "
          "guns' range and does not drive (no turret service or repairs from the seat); mod 0.3.8+: never where a shot "
          "would hit our own entities — it holds fire and says so once. On foot, mod 0.5.0+: a turret is only "
          "visited when your main inventory holds ammo it takes (your gun's own ammo is never handed out) and "
          "damage only with repair packs; otherwise you are told once and it is passed over until that changes, "
          "and a target you can't reach is passed over for 30 s, so the rest of the duty goes on. Mod 0.5.0+: an "
          "enemy you can't walk to (water, cliffs) is left out for 30 s unless it comes into gun range, and named "
          "once; with only such enemies left you are told how many, never that the area is clear. Replaces your "
          "current jobs.")
    async def defend_area(x: float | None = None, y: float | None = None, radius: Annotated[float, Field(ge=8, le=32)] = 16,
                          vehicle_weapon: VehicleWeapon = "auto") -> str:
        return await run_job({"type": "defend_area", "center": xy(x, y), "radius": radius,
                              "vehicle_weapon": vehicle_weapon}, 0, True)

    @tool("Service a vehicle (car, tank, locomotive...): fuel and ammo from your main inventory into it (your "
          "equipped gun ammo, armor and trash are never handed out; mod 0.5.0+, older mods may also take from "
          "your ammo slots), and repair it "
          "with repair packs. Without x, y: the vehicle you sit in, else ours within 10 tiles. Walks within reach; "
          "fuel and ammo also go in from the driver's seat; repairing is done on foot — a driver gets out, repairs "
          "to full (or until the packs run out) and gets back in. A vehicle left below full health (no packs, packs "
          "ran out) fails the job unless fuel or ammo actually went in (more than 0 items): then it is done and says "
          "NOT at full health. A refusal after earlier steps (vehicle gone or moved, can't reach it) still says "
          "what was already loaded and repaired.")
    async def service_vehicle(
        x: float | None = None, y: float | None = None,
        fuel: Annotated[dict[str, int] | None, Field(description='e.g. {"coal": 50}')] = None,
        ammo: Annotated[dict[str, int] | None, Field(description='e.g. {"cannon-shell": 30, "piercing-rounds-magazine": 50}')] = None,
        repair: bool = True,
        wait_s: WaitS = None, replace: Replace = False,
    ) -> str:
        if not (fuel or ammo or repair):
            raise ValueError("give fuel, ammo and/or repair")
        task: dict[str, Any] = {"type": "service_vehicle", "repair": repair}
        if fuel:
            task["fuel"] = fuel
        if ammo:
            task["ammo"] = ammo
        t = xy(x, y, "vehicle")
        if t:
            task["target"] = t
        return await run_job(task, wait_s, replace)

    @tool("Limit a chest or cargo wagon to its first N inventory slots (the red bar in its GUI; inserters and robots "
          "fill no further). Without slots: remove the limit. Walks within reach.")
    async def set_chest_limit(x: Coord, y: Coord,
                              slots: Annotated[int | None, Field(ge=0, le=1000, description="usable slots; omit to remove the limit")] = None,
                              wait_s: WaitS = None, replace: Replace = False) -> str:
        task: dict[str, Any] = {"type": "set_chest_limit", "target": {"x": x, "y": y}}
        if slots is not None:
            task["slots"] = slots
        return await run_job(task, wait_s, replace)

    @tool("Set logistic requests of a requester or buffer chest at x, y (walks within reach) — or, without x, y, "
          "your own character's requests (needs the force's personal logistics). Each request sets its item's slot; "
          "other requests stay unless clear=true (clear with no requests removes them all). max (buffer chests, "
          "characters) is the trash threshold. request_from_buffers: requester chests also take from buffer chests.")
    async def set_logistic_request(
        requests: Annotated[list[LogisticRequest] | None, Field(max_length=40)] = None,
        x: float | None = None, y: float | None = None,
        clear: bool = False,
        request_from_buffers: bool | None = None,
        wait_s: WaitS = None, replace: Replace = False,
    ) -> str:
        if not requests and not clear:
            raise ValueError("give requests, or clear=true to remove them all")
        task: dict[str, Any] = {"type": "set_logistic_request",
                                "requests": [r.model_dump(exclude_none=True) for r in (requests or [])]}
        t = xy(x, y, "chest")
        if t:
            task["target"] = t
        if clear:
            task["clear"] = True
        if request_from_buffers is not None:
            task["request_from_buffers"] = request_from_buffers
        return await run_job(task, wait_s, replace)

    @tool("Set an inserter's item filters (walks within reach): items in filter-slot order, mode whitelist (only "
          "these) or blacklist (all but these); an empty list clears the filters. Fails on inserters without "
          "filter slots.")
    async def set_inserter_filter(x: Coord, y: Coord,
                                  items: Annotated[list[str], Field(max_length=5, description="item names; [] clears")],
                                  mode: Literal["whitelist", "blacklist"] | None = None,
                                  wait_s: WaitS = None, replace: Replace = False) -> str:
        task: dict[str, Any] = {"type": "set_inserter_filter", "target": {"x": x, "y": y}, "items": items}
        if mode:
            task["mode"] = mode
        return await run_job(task, wait_s, replace)

    @tool("Set a train stop's name, train limit and/or priority (walks within reach, like its GUI). Find it by "
          "x, y or by its current name (stop; must be unique). trains_limit: how many trains may head there at "
          "once (\"off\" removes the limit); priority 0–255 (default 50; trains prefer higher among stops of the "
          "same name). Renaming does not change schedules naming the old name — the reply lists those trains of "
          "your force (interrupts included); update_schedules=true renames the station in them too.")
    async def set_train_stop(
        x: float | None = None, y: float | None = None,
        stop: Annotated[str | None, Field(description="the stop's current name, instead of x, y")] = None,
        name: Annotated[str | None, Field(min_length=1, max_length=199, description="new name")] = None,
        trains_limit: Annotated[int | Literal["off"] | None, Field(description='whole number >= 0, or "off"')] = None,
        priority: Annotated[int | None, Field(ge=0, le=255)] = None,
        update_schedules: bool = False,
        wait_s: WaitS = None, replace: Replace = False,
    ) -> str:
        if name is None and trains_limit is None and priority is None:
            raise ValueError("give a name, trains_limit and/or priority to set")
        if isinstance(trains_limit, int) and trains_limit < 0:
            raise ValueError('trains_limit must be >= 0, or "off" to remove the limit')
        t = xy(x, y, "train stop")
        if t and stop:
            raise ValueError("give the stop's x, y or stop (its current name), not both")
        if not t and not stop:
            raise ValueError("give the stop's x, y or stop (its current name)")
        task: dict[str, Any] = {"type": "set_train_stop"}
        if t:
            task["target"] = t
        else:
            task["stop"] = stop
        if name is not None:
            task["name"] = name
        if trains_limit is not None:
            task["trains_limit"] = trains_limit
        if priority is not None:
            task["priority"] = priority
        if update_schedules:
            task["update_schedules"] = True
        return await run_job(task, wait_s, replace)

    @tool("Place a rail signal (chain=true: chain signal) beside a straight north-south or east-west rail, for "
          "trains travelling `travel` past it. Give a point on the track (x, y); the signal goes on the right-hand "
          "side of that travel direction, facing the oncoming trains, exactly where the game takes it — a signal "
          "only holds trains going its way, so two-way track needs one per direction. Checks the spot first "
          "(dry_run=true only reports it). Builds as a job: walking, reach, the signal from your inventory "
          "(auto-crafted if missing), trees felled.")
    async def place_rail_signal(
        x: Coord, y: Coord,
        travel: Annotated[Literal["north", "east", "south", "west"], Field(
            description="direction the trains drive when they pass the signal")],
        chain: bool = False,
        dry_run: bool = False,
        wait_s: WaitS = None, replace: Replace = False,
    ) -> str:
        travel_dir = {"north": 0, "east": 4, "south": 8, "west": 12}[travel]
        r = await game.call("plan_rail_signal", {"x": x, "y": y, "travel": travel_dir, "chain": chain})
        names = {0: "north", 4: "east", 8: "south", 12: "west"}
        rail = r.get("rail") or {}
        lines = [f"{r['entity']} at ({r['x']:g}, {r['y']:g}) on the {r.get('side')} side of the rail at "
                 f"({rail.get('x'):g}, {rail.get('y'):g}), facing {names.get(r.get('direction'), r.get('direction'))}: "
                 f"holds trains travelling {r.get('travel')}."]
        opp = r.get("opposite")
        if opp:
            lines.append(f"Opposite direction: a {opp['entity']} at ({opp['x']:g}, {opp['y']:g}) on the other side.")
        status = r.get("status")
        if status == "built":
            lines.append("That signal is already there; nothing to do.")
            return "\n".join(lines)
        if status == "blocked":
            raise ToolError("\n".join(lines) + f"\nNot placing: {r.get('reason') or 'the spot is blocked'}.")
        have = int(r.get("have") or 0)
        if have < 1:
            lines.append(f"{r['item']}: not carried" + ("; will be hand-crafted." if r.get("craftable") else "."))
        if status == "fell":
            lines.append("A tree or rock is in the way; it is felled first.")
        if dry_run:
            lines.append("Dry run: nothing was built.")
            return "\n".join(lines)
        if have < 1 and not r.get("craftable"):
            raise ToolError("\n".join(lines) + f"\nNot placing: you neither carry nor can craft a {r['item']}.")
        task = {"type": "build_plan", "stop_on_error": True, "auto_craft": True, "steps": [
            {"item": r["item"], "entity": r["entity"], "position": {"x": r["x"], "y": r["y"]},
             "direction": r["direction"]}]}
        return "\n".join(lines) + "\n" + await run_job(task, wait_s, replace)

    @tool("Persistent job: keep burner machines around a point fuelled from your main inventory (never the "
          "trash slots; mod 0.5.0+, older mods may also take from the trash) until cancelled. "
          "Replaces your current jobs.")
    async def keep_fueled(x: float | None = None, y: float | None = None, radius: Annotated[float, Field(ge=5, le=40)] = 24,
                          fuel: str | None = None) -> str:
        return await run_job({"type": "keep_fueled", "center": xy(x, y), "radius": radius, "fuel": fuel}, 0, True)

    def segments(steps: list[dict[str, Any]]) -> list[str]:
        """Run-length summary: consecutive same item+direction on one line."""
        names = {0: "north", 4: "east", 8: "south", 12: "west"}
        out, run = [], []
        def flush():
            if run:
                a, b = run[0], run[-1]
                kind = a.get("underground_type")
                label = f"{a['item']}{' ' + ('entrance' if kind == 'input' else 'exit') if kind else ''}"
                where = f"({a['x']}, {a['y']})" if len(run) == 1 else f"({a['x']}, {a['y']})–({b['x']}, {b['y']})"
                facing = "" if a["item"] == "pipe" else f" facing {names.get(a['direction'], a['direction'])}"
                out.append(f"  {len(run)} x {label}{facing} {where}")
        for st in steps:
            if run and st["item"] == run[-1]["item"] and (st["direction"] == run[-1]["direction"] or st["item"] == "pipe") \
                    and not st.get("underground_type") and not run[-1].get("underground_type"):
                run.append(st)
            else:
                flush()
                run = [st]
        flush()
        return out

    async def route(kind: str, params: dict[str, Any], build: bool, wait_s: float | None, replace: bool) -> str:
        r = await game.call(f"route_{kind}", params)
        steps = as_list(r.get("steps"))
        lines = [f"Route {r['from']} -> {r['to']}: {r['length']} placements, {r.get('turns', 0)} turns, "
                 f"{r.get('underground_pairs', 0)} underground pair(s); {r.get('expansions')} search expansions."]
        if kind == "pipe":
            lines.append(f"Fluid: {r['fluid']}." if r.get("fluid") else
                         "Fluid: unknown (no line at either end says; every existing line was treated as foreign).")
        lines.extend(segments(steps))
        lines.append("Bill: " + fmt.items_text(r.get("bill")) + ".")
        if r.get("missing"):
            lines.append("Missing from your inventory: " + fmt.items_text(r["missing"]) + ".")
        unavailable = as_list(r.get("unavailable"))
        if unavailable:
            lines.append("Not craftable now (recipe not unlocked) and not carried: " + ", ".join(unavailable) + ".")
        if not r.get("underground_used"):
            lines.append("Undergrounds were not used (disabled, or not carried and not craftable).")
        mine_first = as_list(r.get("mine_first"))
        if mine_first:
            lines.append(f"{len(mine_first)} tree(s)/rock(s) on the path must be mined first: "
                         + ", ".join(f"{o['name']} ({o['x']:.1f}, {o['y']:.1f})" for o in mine_first[:10])
                         + ("…" if len(mine_first) > 10 else ""))
        for e in as_list(r.get("effects")):
            lines.append("Effect: " + e)
        for w in as_list(r.get("warnings")):
            lines.append("Warning: " + w)
        if kind == "belt" and "overbuild" not in r:
            lines.append(f"Warning: the game server's factorio-mcp mod is older than "
                         f"{fmt_version(ROUTE_BELT_OVERBUILD_MIN_MOD)}: this plan only avoided built belts (not ghosts "
                         "or belts queued in build jobs) and had no final overbuild check — check the placements "
                         "before building, or update the server mod.")
        if not build:
            lines.append("Nothing was built. Call again with build=true, or pass the placements to build_plan.")
            return "\n".join(lines)
        if unavailable:
            raise ToolError("\n".join(lines) + "\nNot building: the route needs items you neither carry nor can craft.")
        if as_list(r.get("overbuild")):
            raise ToolError("\n".join(lines) + "\nNot building: the route would build over a belt that is not part of it.")
        b = await game.bridge()
        if replace:
            game.new_queue()
        chain = game.queue
        ids: list[int] = []
        tasks: list[dict[str, Any]] = [{"type": "mine", "target": {"x": o["x"], "y": o["y"]}} for o in mine_first]
        for i in range(0, len(steps), 100):
            tasks.append({"type": "build_plan", "stop_on_error": True, "auto_craft": True, "steps": [
                {"item": s_["item"], "position": {"x": s_["x"], "y": s_["y"]}, "direction": s_["direction"],
                 "underground_type": s_.get("underground_type")} for s_ in steps[i:i + 100]]})
        for k, t in enumerate(tasks):
            res = await b.enqueue(t, replace=replace and k == 0, quiet=k < len(tasks) - 1, chain=chain)
            if res.get("cancelled"):
                if not ids:
                    raise skipped()
                game.new_queue()
                raise ToolError("an earlier step of the route build failed; the rest was cancelled — see get_events")
            ids.append(int(res["task_id"]))
        lines.append(f"Building as jobs #{ids[0]}–#{ids[-1]} ({len(tasks)} job(s)).")
        waited = wait_default(wait_s)
        if waited <= 0:
            return "\n".join(lines)
        res = await b.wait_job(ids[-1], waited)
        if res.status == "cancelled":
            for jid in ids:
                jr = await b.job(jid)
                if jr.status == "failed":
                    game.new_queue()
                    raise ToolError("\n".join(lines) + f"\nJob #{jid} ({jr.type}) failed: {jr.detail}; the rest was cancelled.")
        lines.append(describe(res, waited))
        return "\n".join(lines)

    @tool("Check a belt line: follows it both ways from the belt at x,y (through turns, undergrounds and splitters) and "
          "lists its legs (which way items move), how it starts and ends (dead end, side-load, a building it can't "
          "feed), what feeds it (inserters, drills, side-loads) and what takes from it, and the items on each lane "
          "with fill % — counted once per transport line (a 2.0 line can span multiple tiles; every tile of a line "
          "reports the same items). Use after building a belt; measure_belt checks real throughput.")
    async def trace_belt(x: Coord, y: Coord) -> str:
        return fmt.belt_trace(await game.call("trace_belt", {"position": {"x": x, "y": y}}))

    @tool("Predict which belt LANE gets the items, for buildings that stand and for planned ones. At x,y: an "
          "inserter or mining drill -> the lane it fills (left/right of travel and the compass side); a belt -> what "
          "it does to its lanes where it hands over (side-load: both lanes onto the near lane; only input from the "
          "side: a curve, lanes keep their side; into the side of an underground: only one lane gets in; splitters "
          "take nothing from the side) plus everything that fills that belt tile, per lane. `planned` takes "
          "build_plan steps laid over the ground (they replace what stands on their tiles); without x,y every "
          "planned inserter, drill and lane-changing hand-over is answered. Rules: inserters fill the FAR lane, "
          "drills the NEAR lane, dropping along the belt fills the right lane, onto a curve the inner lane.")
    async def predict_lane(x: Coord | None = None, y: Coord | None = None,
                           planned: Annotated[list[BuildStep] | None, Field(max_length=100)] = None) -> str:
        p = xy(x, y)
        if p is None and not planned:
            raise ValueError("give x and y of an inserter, drill or belt, or planned build_plan steps (or both)")
        params: dict[str, Any] = {}
        if p is not None:
            params["position"] = p
        if planned:
            params["planned"] = plan_steps(planned)
        return fmt.lane_prediction(await game.call("predict_lane", params))

    @tool("Queue a job that watches the belt at x,y for `seconds` and counts the items that actually pass, per lane, "
          "against the belt's capacity (a yellow belt: 450/min per lane, 900/min in total). It says whether the belt "
          "is flowing, backed up (items not moving) or empty — and when it says empty while items sit on the belt, "
          "that nothing new entered its transport line (lane reads are line-scoped, not tile-wide). "
          "Waits for the result by default.")
    async def measure_belt(x: Coord, y: Coord, seconds: Annotated[float, Field(ge=2, le=120)] = 10,
                           wait_s: WaitS = None, replace: Replace = False) -> str:
        return await run_job({"type": "measure_belt", "target": {"x": x, "y": y}, "seconds": seconds},
                             seconds + 20 if wait_s is None else wait_s, replace)

    @tool("Plan a belt route between two points on explored ground and optionally build it (build=true queues normal "
          "build jobs: items from your inventory, auto-crafted if missing). A* over tiles and facings with underground "
          "belts to cross obstacles and other belts. Never builds over a belt that is not part of the route: built "
          "belts, belt ghosts and belts queued in build jobs of your force's characters; never placed where a foreign belt, inserter or "
          "drill would interact with it; checked for self side-loading. Join an existing belt only on purpose, with "
          "port \"belt\" at the start (continue it) or the end (join it). Returns placements, bill of materials, "
          "trees to mine, the effect on a joined belt and warnings; a refusal says what blocked it. The belt checks "
          f"run at planning time and need mod {fmt_version(ROUTE_BELT_OVERBUILD_MIN_MOD)}+ (older mods only avoid "
          "built belts; the reply warns); a build step whose tile holds a belt by then fails instead of building "
          "over it.")
    async def route_belt(
        start: Endpoint,
        end: Endpoint,
        belt: Literal["transport-belt", "fast-transport-belt", "express-transport-belt", "turbo-transport-belt"] = "transport-belt",
        allow_underground: Annotated[bool | None, Field(description="default: only if you carry underground belts or can craft them")] = None,
        clear_obstacles: Annotated[bool, Field(description="fell trees/rocks on the path instead of routing around them (default; they are mined first when building)")] = True,
        margin: Annotated[int, Field(ge=2, le=40, description="tiles of search space around the endpoints")] = 12,
        avoid: Annotated[list[list[float]] | None, Field(description="rectangles [x1,y1,x2,y2] to keep free")] = None,
        planned_belts: Annotated[list[list[float]] | None, Field(description="belts planned but not built yet: [x,y,direction16]")] = None,
        through_inserters: Annotated[bool, Field(description="let the belt pass inserter pickup/drop and drill drop tiles "
                                                 "(by default it detours around them; a belt through an inserter's "
                                                 "pickup tile feeds that inserter)")] = False,
        build: bool = False,
        wait_s: WaitS = None,
        replace: Replace = False,
    ) -> str:
        params: dict[str, Any] = {
            "from": start.model_dump(exclude_none=True), "to": end.model_dump(exclude_none=True), "belt": belt,
            "allow_underground": allow_underground, "clear_obstacles": clear_obstacles, "margin": margin,
            "avoid": avoid, "planned_belts": planned_belts, "through_inserters": through_inserters}
        if build and replace:
            # the build cancels this character's queue first: its queued belts don't block the route
            params["replace_queue"] = True
        return await route("belt", params, build, wait_s, replace)

    @tool("Plan a pipe route between two points on explored ground and optionally build it (build=true queues normal "
          "build jobs). Never connects to a line of another fluid, nor to an empty one (unknown fluid); joins an "
          "existing line of the route's fluid: start or end on one of your pipes, or on a tile next to it. "
          "Pipe-to-ground pairs pass obstacles and foreign lines. Use port \"fluid\" to start or end at an entity's "
          "free fluid connection. A refusal says why (blocked end, foreign fluid next to it, search limit).")
    async def route_pipe(
        start: Endpoint,
        end: Endpoint,
        fluid: Annotated[str | None, Field(description="the fluid the route carries (e.g. \"water\"); default: taken "
                                           "from the lines/connections at the endpoints")] = None,
        allow_underground: Annotated[bool | None, Field(description="default: only if you carry pipe-to-ground or can craft it")] = None,
        clear_obstacles: Annotated[bool, Field(description="fell trees/rocks on the path (default)")] = True,
        margin: Annotated[int, Field(ge=2, le=40)] = 12,
        avoid: Annotated[list[list[float]] | None, Field(description="rectangles [x1,y1,x2,y2] to keep free")] = None,
        max_expansions: Annotated[int | None, Field(ge=1000, le=200000, description="search budget (default 60000)")] = None,
        build: bool = False,
        wait_s: WaitS = None,
        replace: Replace = False,
    ) -> str:
        params: dict[str, Any] = {"from": start.model_dump(exclude_none=True), "to": end.model_dump(exclude_none=True),
                                  "allow_underground": allow_underground, "clear_obstacles": clear_obstacles,
                                  "margin": margin, "avoid": avoid}
        if fluid:
            # bind first: the version is known after it even if the earlier probe failed
            await game.bridge()
            v = getattr(game, "mod_version", None)
            if v is not None and v < ROUTE_PIPE_FLUID_MIN_MOD:
                raise ToolError(f"route_pipe fluid= needs factorio-mcp mod {fmt_version(ROUTE_PIPE_FLUID_MIN_MOD)} on "
                                f"the game server (it runs {fmt_version(v)}, which would ignore it); leave fluid out")
            params["fluid"] = fluid
        if max_expansions is not None:
            params["max_expansions"] = max_expansions
        return await route("pipe", params, build, wait_s, replace)

    def rail_lines(r: dict[str, Any]) -> list[str]:
        """The route_rail report: counts by rail type, legs and corners, bill,
        trees to fell and what blocks the line."""
        pl = as_list(r.get("placements"))
        legs, corners = as_list(r.get("legs")), as_list(r.get("corners"))
        counts = r.get("counts") or {}
        rails = [n for n in ("straight-rail", "half-diagonal-rail", "curved-rail-a", "curved-rail-b") if counts.get(n)]
        first, last = (legs[0]["from"], legs[-1]["to"]) if legs else ({}, {})
        n_rails = sum(int(counts[n]) for n in rails)
        stops = int(counts.get("train-stop") or 0)
        todo = sum(1 for p in pl if p.get("status") in ("free", "fell"))
        lines = [f"Rail line ({first.get('x')}, {first.get('y')}) -> ({last.get('x')}, {last.get('y')}): "
                 f"{len(legs)} leg(s), {len(corners)} corner(s), {n_rails} pieces: "
                 + ", ".join(f"{counts[n]} x {n}" for n in rails)
                 + (f" (+ {stops} train-stop)" if stops else "") + "."]
        n_blocked = r.get("blocked_count") or len(as_list(r.get("blocked")))
        lines.append(f"To place: {todo}{f' (+ {n_blocked} blocked)' if n_blocked else ''}; "
                     f"already built: {r.get('already_built', 0)}"
                     + (f"; ghosts already there: {r['already_ghosts']}" if r.get("already_ghosts") else "") + ".")
        for i, leg in enumerate(legs, start=1):
            run = [p for p in pl if p.get("kind") == "straight" and p.get("leg") == i]
            if run:
                a, b = run[0], run[-1]
                lines.append(f"  {len(run)} x straight-rail {leg.get('heading')} ({a['x']}, {a['y']})–({b['x']}, {b['y']})")
            if i <= len(corners):
                k = corners[i - 1]
                parts = [f"{p['entity']} ({p['x']}, {p['y']}) dir {p['direction']}" for p in pl if p.get("corner") == i]
                lines.append(f"  corner ({k['x']}, {k['y']}): {k['turn']} turn {k['from']} -> {k['to']}: " + "; ".join(parts))
        for p in pl:
            if p.get("kind") == "stop":
                lines.append(f"  train-stop ({p['x']}, {p['y']}) facing {p.get('direction')} at the {p.get('at')} "
                             "(right-hand side of arriving trains)")
        lines.append("Bill: " + (fmt.items_text(r.get("bill")) or "nothing") + ".")
        if r.get("missing"):
            lines.append("Missing from your inventory: " + fmt.items_text(r["missing"]) + ".")
        unavailable = as_list(r.get("unavailable"))
        if unavailable:
            lines.append("Not craftable now (recipe not unlocked) and not carried: " + ", ".join(unavailable) + ".")
        trees = as_list(r.get("trees"))
        if trees:
            lines.append(f"{len(trees)} tree(s)/rock(s) to fell (felled while building; robots get them marked): "
                         + ", ".join(f"{t['name']} ({t['x']:.1f}, {t['y']:.1f})" for t in trees[:10])
                         + ("…" if len(trees) > 10 else ""))
        blocked = as_list(r.get("blocked"))
        if blocked:
            n = r.get("blocked_count") or len(blocked)
            lines.append(f"Blocked ({n}):")
            lines.extend("  " + b for b in blocked[:20])
            if n > 20:
                lines.append(f"  … and {n - 20} more")
        return lines

    @tool("Lay a railway along waypoints: straight legs along x or y joined by 90° curves (each curve = curved-rail-a, "
          "curved-rail-b, curved-rail-b, curved-rail-a; a curve reaches 13 tiles along each arm from its corner). "
          "Waypoints are track centre points on the 2x2 rail grid — ODD x and y, like the existing track: the first "
          "and last are the end rails' centres, the ones between are corners (legs >= 14 from an end to a corner, "
          ">= 26 between corners). dry_run=true lists every placement, counts by rail type, the bill, trees/rocks to "
          "fell and the buildings in the way, and builds nothing. mode=\"hand\": build jobs like build_plan (walking, "
          "reach, rails from your inventory — a curve piece takes 3 — auto-crafted if missing, trees felled). "
          "mode=\"ghosts\": lay the line as ghosts for construction robots. A blocked line is never built. Pieces "
          "already there are skipped, so a call can continue an earlier one. train_stop places a train stop beside "
          "the end rail(s), on the right-hand side of arriving trains.")
    async def route_rail(
        waypoints: Annotated[list[Point], Field(min_length=2, max_length=20, description="start, corners..., end (odd x/y)")],
        mode: Annotated[Literal["hand", "ghosts"], Field(description="hand = you build it; ghosts = robots build it")] = "hand",
        train_stop: Annotated[Literal["none", "start", "end", "both"], Field(
            description="place a train stop beside the start and/or end rail for trains arriving there")] = "none",
        dry_run: bool = False,
        wait_s: WaitS = None,
        replace: Replace = False,
    ) -> str:
        params = {"waypoints": [{"x": p.x, "y": p.y} for p in waypoints], "train_stop": train_stop,
                  "mode": "ghosts" if mode == "ghosts" and not dry_run else "plan"}
        r = await game.call("route_rail", params)
        lines = rail_lines(r)
        if dry_run:
            lines.append("Dry run: nothing was built. Call again without dry_run to build (mode hand or ghosts).")
            return "\n".join(lines)
        if mode == "ghosts":
            if r.get("refused"):
                raise ToolError("\n".join(lines) + f"\nNo ghosts placed: {r['refused']}.")
            lines.append(f"Placed {r.get('placed', 0)} ghost(s)"
                         + (f"; {r['trees_marked']} tree(s)/rock(s) marked for removal" if r.get("trees_marked") else "")
                         + ".")
            failed = as_list(r.get("failed"))
            if failed:
                lines.append(f"Ghost placement failed ({len(failed)}): " + "; ".join(failed[:10]))
            if r.get("placed"):
                lines.append(f"Robot coverage: {r.get('covered', 0)} inside a logistic network, {r.get('uncovered', 0)} "
                             f"outside ({r.get('construction_robots', 0)} construction robots there, "
                             f"{r.get('available_robots', 0)} idle). Ghosts outside any network wait for one.")
            return "\n".join(lines)
        if as_list(r.get("blocked")):
            raise ToolError("\n".join(lines) + "\nNot building: the line is blocked — clear it, or move the waypoints.")
        if as_list(r.get("unavailable")):
            raise ToolError("\n".join(lines) + "\nNot building: the line needs items you neither carry nor can craft.")
        todo = [p for p in as_list(r.get("placements")) if p.get("status") in ("free", "fell")]
        if not todo:
            lines.append("Nothing to build: every piece is already there.")
            return "\n".join(lines)
        b = await game.bridge()
        if replace:
            game.new_queue()
        chain = game.queue
        ids: list[int] = []
        tasks = [{"type": "build_plan", "stop_on_error": True, "auto_craft": True, "steps": [
            {"item": p["item"], "entity": p["entity"], "position": {"x": p["x"], "y": p["y"]}, "direction": p["direction"]}
            for p in todo[i:i + 100]]} for i in range(0, len(todo), 100)]
        for k, t in enumerate(tasks):
            res = await b.enqueue(t, replace=replace and k == 0, quiet=k < len(tasks) - 1, chain=chain)
            if res.get("cancelled"):
                if not ids:
                    raise skipped()
                game.new_queue()
                raise ToolError("an earlier step of the rail build failed; the rest was cancelled — see get_events")
            ids.append(int(res["task_id"]))
        lines.append(f"Building as jobs #{ids[0]}–#{ids[-1]} ({len(tasks)} job(s)).")
        waited = wait_default(wait_s)
        if waited <= 0:
            return "\n".join(lines)
        res = await b.wait_job(ids[-1], waited)
        if res.status == "cancelled":
            for jid in ids:
                jr = await b.job(jid)
                if jr.status == "failed":
                    game.new_queue()
                    raise ToolError("\n".join(lines) + f"\nJob #{jid} ({jr.type}) failed: {jr.detail}; the rest was cancelled.")
        lines.append(describe(res, waited))
        return "\n".join(lines)

    @tool("Status of one of your jobs, or (without job_id) your running job, queue and recently finished jobs.")
    async def job_status(job_id: int | None = None) -> str:
        b = await game.bridge()
        if job_id is not None:
            r = await b.job(job_id)
            return f"Job #{r.job_id} ({r.type}): {r.status}{' — ' + r.detail if r.detail else ''}"
        r = await game.call("list_tasks", {"limit": 10})
        lines = []
        a = r.get("active")
        lines.append(f"Running: job #{a['id']} ({a['type']}) for {a['running_s']}s." if a else "Running: nothing.")
        q = as_list(r.get("queued"))
        lines.append("Queued: " + ", ".join(f"#{j['id']} ({j['type']})" for j in q) + "." if q else "Queued: nothing.")
        for j in as_list(r.get("recent")):
            lines.append(f"#{j['id']} ({j['type']}) {j['status']} {j['ago_s']}s ago{' — ' + j['detail'] if j.get('detail') else ''}")
        return "\n".join(lines)

    @tool("Wait up to timeout_s for one of your jobs to finish.")
    async def job_wait(job_id: int, timeout_s: Annotated[float, Field(ge=0, le=3600)] = 60) -> str:
        b = await game.bridge()
        return describe(await b.wait_job(job_id, timeout_s), timeout_s)

    @tool("Cancel one of your jobs, or all of them (all=true), stopping your character.")
    async def job_cancel(job_id: int | None = None, all: bool = False) -> str:
        if job_id is None and not all:
            raise ValueError("give job_id, or all=true")
        r = await game.call("cancel", {"all": True} if all else {"task_id": job_id})
        if all:
            game.new_queue()
        return f"Cancelled {r['cancelled']} job(s)."
