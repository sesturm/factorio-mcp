"""Typed wrapper over RCON -> remote.call("factorio_mcp", "rpc", ...).

One Bridge = one MCP instance = one bound character. Every scoped call carries
{companion: <character>, session: <token>}; the mod checks the binding.
See docs/PROTOCOL.md.
"""

from __future__ import annotations

import asyncio
import json
import re
import time
import uuid
from collections.abc import Awaitable, Callable
from contextvars import ContextVar
from dataclasses import dataclass, field
from typing import Any

from .rcon import RconClient, RconError

PROTOCOL_VERSION = 6
UNSCOPED = {"ping", "echo", "get_chunk", "bind"}
# Safe to send again when the reply was lost: they change nothing, or they
# are idempotent (enqueue carries a request_id the mod de-duplicates).
# get_chat/get_events are not: they advance read cursors.
RETRY_SAFE = {
    "ping", "echo", "get_chunk", "bind", "heartbeat", "set_status", "enqueue",
    "get_state", "check_inventory", "inspect", "analyze_factory", "scan_area", "can_place",
    "find_buildable_area", "describe_prototype", "production_stats", "list_trains", "list_blueprints",
    "read_blueprint", "import_blueprint", "export_blueprint", "route_belt", "route_pipe", "get_task",
    "list_tasks", "layout_context", "map_overview", "plan_rail_signal", "take_pending", "scan_result",
}
# Queries the mod spreads over game ticks (its rpc.register_sliced, mod
# 0.5.0+): asked with async = true, they answer {"pending_scan": id} when the
# result needs more than one tick, and it is collected with scan_result. An
# older mod ignores the flag and answers at once.
SCAN_METHODS = frozenset({
    "get_state", "analyze_factory", "factory_overview", "area_report", "map_warnings", "battle_report", "scan_area",
    "layout_context", "map_overview", "trace_belt", "find_buildable_area", "production_stats", "route_belt",
    "route_pipe", "resource_report", "enemy_overview", "find_items",
})
SCAN_POLL_S = (0.05, 0.05, 0.1, 0.1, 0.2)  # waits between two looks; the last one repeats
SCAN_TIMEOUT_S = 120.0
# Never sent twice: the ack is the last step before a reply goes out, and a
# lost one only leaves a stale note behind (reported once later), so it must
# not hold the reply up with the retry waits below.
NO_RETRY = {"ack_pending"}
# Waits between attempts after a connection failure: covers a server restart (~15 s).
RETRY_DELAYS_S = (0.5, 2.0, 5.0, 10.0)
TERMINAL = {"done", "failed", "cancelled"}
# The first mod version that keeps reply-pending notes (#62).
NOTES_MIN_MOD: tuple[int, ...] = (0, 4, 0)


# Interrupted calls (#62, mod 0.4.0+): every RPC method of the mod is in
# exactly one of these classes (tests/test_pending_calls.py checks them
# against the mod's registrations). A tool call sends its "reply pending"
# note with each ACTION request; the mod writes it in that same request.
# The set of world-changing tools is not kept anywhere else: a tool call is
# one as soon as it sends an action.
READ_METHODS = frozenset({
    "get_chat", "get_events", "get_state", "check_inventory", "inspect", "analyze_factory", "factory_overview",
    "area_report", "map_warnings", "alerts", "battle_report", "scan_area", "can_place", "layout_context",
    "map_overview", "trace_belt", "predict_lane", "find_buildable_area", "describe_prototype", "production_stats",
    "list_trains", "import_blueprint", "list_blueprints", "read_blueprint", "export_blueprint", "route_belt",
    "route_pipe", "resource_report", "enemy_overview", "logistic_network", "find_items", "trace_rail",
    "plan_rail_signal", "plan_distribution", "list_technologies", "get_task", "list_tasks",
    "scan_result",
})
# transport and binding: never part of what a tool did
SESSION_METHODS = frozenset(UNSCOPED | {"heartbeat", "unbind", "retire", "take_pending", "ack_pending"})
ACTION_METHODS = frozenset({
    "enqueue", "cancel", "say", "set_status", "start_research", "cancel_research", "reorder_research", "equip",
    "exit_vehicle", "set_train_schedule", "respawn", "place_blueprint_ghosts", "order_deconstruction",
    "cancel_deconstruction", "route_rail",
})


def carries_note(method: str, params: dict[str, Any] | None) -> bool:
    """Whether this request changes the game, so a tool call sends its note
    with it. Unclassified methods count as actions (a note too many is
    harmless; a missing one hides an action)."""
    if method in READ_METHODS or method in SESSION_METHODS:
        return False
    if method == "route_rail":
        return (params or {}).get("mode") != "plan"  # plan = only computes the line
    return True


@dataclass
class PendingCall:
    """The note of one tool call: sent with each of its action requests.
    Bridge.call keeps the tally the server needs to decide whether an error
    reply told the agent everything (src/factorio_mcp/pending.py)."""
    id: str
    tool: str
    args: str
    sent: bool = False  # an action request carried it (the mod may hold the note)
    unanswered: int = 0  # action requests without a decoded reply (none, empty or unreadable)
    direct_ok: int = 0  # action requests other than enqueue the game answered with ok
    action_errors: int = 0  # action requests the game answered with an error (the handler may have done part)
    replaced: int = 0  # running/queued jobs its enqueues cancelled (replace=true); no reply names them
    job_ids: list[int] = field(default_factory=list)  # jobs its enqueues created

    def payload(self) -> dict[str, str]:
        return {"id": self.id, "tool": self.tool, "args": self.args}


# The tool call running in this task (set by the tools layer, per call).
CURRENT_CALL: ContextVar[PendingCall | None] = ContextVar("factorio_mcp_current_call", default=None)


class ModError(Exception):
    """An error reported by the game side (or a protocol failure)."""


def escape_lua_string(s: str) -> str:
    # JSON output never contains raw control characters, so escaping
    # backslash and double quote is enough for a double-quoted Lua string.
    return s.replace("\\", "\\\\").replace('"', '\\"')


def parse_envelope(raw: str) -> dict[str, Any]:
    try:
        env = json.loads(raw)
    except json.JSONDecodeError as e:
        raise ModError(f"invalid protocol response from the game: {raw[:200]!r}") from e
    if not isinstance(env, dict) or "ok" not in env:
        raise ModError(f"invalid protocol envelope: {raw[:200]!r}")
    return env


@dataclass
class JobResult:
    job_id: int
    type: str
    status: str  # queued | running | done | failed | cancelled
    detail: str

    @property
    def finished(self) -> bool:
        return self.status in TERMINAL


class Bridge:
    def __init__(self, rcon: RconClient, character: str, session: str | None = None):
        self.rcon = rcon
        self.character = character
        self.session = session or uuid.uuid4().hex
        # Set by Game: re-bind after the binding was lost (taken over, lease
        # expired, the other session ended). Scoped calls then retry once.
        self.rebind: Callable[[], Awaitable[None]] | None = None
        # Ambient alerts (mod 0.2.19+): one-line warning digests the mod
        # attaches to scoped responses. Collected here, drained by the tools
        # layer so every tool result ends with them; empty against older mods.
        self.pending_alerts: list[str] = []
        # Interrupted calls (#62): whether the game bound last keeps notes
        # (set by every bind from its ping, so a restart with another mod
        # version is followed), and which bind that was (a dropped count read
        # under one binding is acked only by the same one).
        self.notes_supported = False
        self.bind_generation = 0

    def drain_alerts(self) -> list[str]:
        """Takes the ALERTS lines collected since the last drain."""
        lines, self.pending_alerts = self.pending_alerts, []
        return lines

    # ------------------------------------------------------------ transport

    async def _exec(self, method: str, cmd: str) -> str:
        """Runs one RPC command. After a dropped connection it retries when that
        is safe: always if the command never reached the server, otherwise only
        for RETRY_SAFE methods."""
        attempt = 0
        while True:
            try:
                return (await self.rcon.exec(cmd)).strip()
            except RconError as e:
                safe = ((not e.sent) or method in RETRY_SAFE) and method not in NO_RETRY
                if not safe or attempt >= len(RETRY_DELAYS_S):
                    if e.sent:
                        raise ModError(f"{e} — the connection dropped after the command was sent, so it may or may "
                                       f"not have run; check (job_status, check_inventory) before repeating it") from e
                    raise ModError(str(e)) from e
                await asyncio.sleep(RETRY_DELAYS_S[attempt])
                attempt += 1

    async def call(self, method: str, params: dict[str, Any] | None = None, _rebound: bool = False) -> Any:
        """One RPC; a query the mod works on over several ticks is waited for."""
        if method not in SCAN_METHODS:
            return await self._call(method, params, _rebound)
        for attempt in (1, 2):
            data = await self._call(method, {**(params or {}), "async": True}, _rebound)
            if not (isinstance(data, dict) and "pending_scan" in data):
                return data
            try:
                return await self._scan_result(method, data["pending_scan"])
            except ModError as e:
                # the game restarted or the mod was updated meanwhile: ask again, once
                if attempt == 2 or "unknown scan" not in str(e):
                    raise
        raise AssertionError("unreachable")

    async def _scan_result(self, method: str, scan_id: Any) -> Any:
        deadline = time.monotonic() + SCAN_TIMEOUT_S
        looks = 0
        while True:
            await asyncio.sleep(SCAN_POLL_S[min(looks, len(SCAN_POLL_S) - 1)])
            looks += 1
            data = await self._call("scan_result", {"id": scan_id})
            if not (isinstance(data, dict) and "pending_scan" in data):
                return data
            if time.monotonic() > deadline:
                raise ModError(f"{method} is still being worked on after {SCAN_TIMEOUT_S:.0f} s — the game is "
                               "very busy; try again, or ask about a smaller area")

    async def _call(self, method: str, params: dict[str, Any] | None = None, _rebound: bool = False) -> Any:
        body = dict(params or {})
        if method not in UNSCOPED:
            body["companion"] = self.character
            body["session"] = self.session
        call = CURRENT_CALL.get() if method not in UNSCOPED else None
        if call is not None and not (self.notes_supported and carries_note(method, body)):
            call = None
        if call is not None:
            body["pending"] = call.payload()
            call.sent = True  # from here on the mod may hold the note
            call.unanswered += 1
        payload = escape_lua_string(json.dumps(body, separators=(",", ":")))
        cmd = f'/silent-command remote.call("factorio_mcp","rpc","{method}","{payload}")'
        raw = await self._exec(method, cmd)
        if not raw:
            raise ModError(
                "empty response from the game — is the factorio-mcp mod installed and enabled on the server?"
            )
        env = parse_envelope(raw)
        if env.get("ok") and env.get("chunked"):
            assembled = env["data"]
            for part in range(2, int(env["parts"]) + 1):
                chunk = await self.call("get_chunk", {"id": env["id"], "part": part})
                assembled += chunk["data"]
            env = parse_envelope(assembled)
        if call is not None:
            call.unanswered -= 1  # a whole, readable answer came back (ok or an error the caller sees)
        if method not in UNSCOPED and env.get("alerts"):
            self.pending_alerts.append(str(env["alerts"]))
        if call is not None and env.get("ok"):
            data = env.get("data") or {}
            if method == "enqueue" and isinstance(data, dict) and data.get("task_id") is not None:
                call.job_ids.append(int(data["task_id"]))
                call.replaced += int(data.get("replaced") or 0)
            elif method != "enqueue":
                call.direct_ok += 1
        if not env.get("ok"):
            err = str(env.get("error") or "unknown mod error")
            # The binding check runs before the handler, so nothing happened:
            # bind again and repeat the call once.
            held = "does not hold character" in err
            if call is not None and not held:
                call.action_errors += 1
            if (not _rebound and self.rebind is not None and method not in UNSCOPED and held):
                await self.rebind()
                return await self._call(method, params, _rebound=True)
            raise ModError(err)
        return env.get("data") or {}

    async def call_once(self, method: str, params: dict[str, Any] | None = None) -> Any:
        """One attempt with the current binding: no rebind (for the ack,
        which must never hold a reply up); retries only per NO_RETRY rules."""
        return await self.call(method, params, _rebound=True)

    async def unlock(self) -> dict[str, Any]:
        """The first Lua command on a fresh save returns nothing (Factorio's
        achievements warning). Send a harmless ping up to twice to get past it."""
        last: Exception | None = None
        for _ in range(2):
            try:
                return await self.call("ping")
            except ModError as e:
                if "empty response" not in str(e):
                    raise
                last = e
        raise ModError(
            "the game did not accept Lua commands — is the factorio-mcp mod installed and enabled?"
        ) from last

    async def connect_and_bind(self, takeover: bool = False) -> dict[str, Any]:
        ping = await self.unlock()
        if ping.get("protocol_version") != PROTOCOL_VERSION:
            raise ModError(
                f"protocol mismatch: mod speaks v{ping.get('protocol_version')}, this server v{PROTOCOL_VERSION}"
                " — install the matching factorio-mcp mod version on the game server"
            )
        body = await self.call(
            "bind", {"name": self.character, "session": self.session, "takeover": takeover}
        )
        self.notes_supported = mod_at_least(ping.get("mod_version"), NOTES_MIN_MOD)
        self.bind_generation += 1
        return {"ping": ping, "body": body}

    # ----------------------------------------------------------------- jobs

    async def enqueue(
        self,
        task: dict[str, Any],
        *,
        replace: bool = False,
        quiet: bool = False,
        chain: str | None = None,
        optional: bool = False,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {"task": task, "replace": replace, "quiet": quiet,
                                  "request_id": uuid.uuid4().hex}
        if chain:
            params["chain"] = chain
        if optional:
            params["optional"] = True
        return await self.call("enqueue", params)

    async def job(self, job_id: int) -> JobResult:
        st = await self.call("get_task", {"task_id": job_id})
        return JobResult(job_id, str(st.get("type") or "?"), str(st.get("status")), str(st.get("detail") or ""))

    async def wait_job(self, job_id: int, timeout_s: float, poll_s: float = 0.5) -> JobResult:
        """Polls until the job finishes or timeout_s passes. Never cancels."""
        deadline = time.monotonic() + max(0.0, timeout_s)
        res = await self.job(job_id)
        while not res.finished and time.monotonic() < deadline:
            await asyncio.sleep(min(poll_s, max(0.05, deadline - time.monotonic())))
            res = await self.job(job_id)
        return res

    # --------------------------------------------------------- chat/events

    # The read cursors live in the mod, per character: a new MCP session for
    # the same character continues where the previous one stopped reading.
    async def read_chat(self, since_id: int | None = None, include_self: bool = False) -> dict[str, Any]:
        params: dict[str, Any] = {} if since_id is None else {"since_id": since_id}
        if include_self:
            params["include_self"] = True
        return await self.call("get_chat", params)

    async def read_events(self, since_id: int | None = None) -> dict[str, Any]:
        return await self.call("get_events", {} if since_id is None else {"since_id": since_id})


def mod_at_least(version: Any, need: tuple[int, ...]) -> bool:
    """'0.4.0' >= (0, 4, 0); anything unparsable counts as older."""
    m = re.search(r"(\d+)\.(\d+)\.(\d+)", version) if isinstance(version, str) else None
    return m is not None and tuple(int(x) for x in m.groups()) >= need


def as_list(v: Any) -> list[Any]:
    """Factorio serializes empty tables as {} — normalize to a list."""
    if isinstance(v, list):
        return v
    if isinstance(v, dict) and not v:
        return []
    if isinstance(v, dict):
        return list(v.values())
    return []
