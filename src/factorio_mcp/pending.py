"""Interrupted calls (#62), server side; the mod side is scripts/pending.lua.

Every tool call that changes the game leaves a "reply pending" note in the
mod: Bridge.call sends it with each of the call's action requests (bridge.py
classifies the mod's methods). Right before the reply goes out the note is
acked. An interrupted call (client cancel, process killed, connection lost)
keeps its note, and the next call for the character, from this or a new
process, reads the open notes and puts them at the top of its reply; its own
ack then clears what it showed. So a report is shown again when its reply is
lost before that ack (the call is interrupted, or the ack fails), not when
the reply is lost after the ack went through. No note does not prove that
an action did not run: a note whose write failed lets the action run without
one, and only the last MAX_NOTES per character are kept.

Within one process, calls run concurrently: reading the report is serialized,
a call still running and the notes another call is showing are never shown,
and only one call at a time owns (shows and acks) the dropped count.
Against mods older than MIN_MOD nothing of this happens; Bridge follows the
version of every (re)bind, so a server restarted with a newer mod in the
middle of a call gets the note with the requests re-sent after the rebind.
"""

from __future__ import annotations

import asyncio
import functools
import inspect
import json
import re
import uuid
from dataclasses import dataclass, field
from typing import Any

from mcp.server.mcpserver.exceptions import ToolError
from pydantic import BaseModel

from . import format as fmt
from .bridge import CURRENT_CALL, NOTES_MIN_MOD, ModError, PendingCall, as_list
from .rcon import EXCHANGE_STARTED, REQUIRE_CONNECTION

MIN_MOD: tuple[int, ...] = NOTES_MIN_MOD
ARGS_MAX = 200  # bytes of the argument summary; the mod cuts at the same (scripts/pending.lua ARGS_MAX)
STR_MAX = 40  # characters of one string argument in the summary
DICT_MAX = 60  # characters of one dict argument in the summary
ACK_TIMEOUT_S = 2.0  # the ack never holds a reply up longer


def cut_utf8(s: str, n: int) -> str:
    """At most n UTF-8 bytes, whole characters only (as the mod cuts)."""
    return s.encode("utf-8")[:n].decode("utf-8", "ignore")


def _arg_text(v: Any) -> str:
    if isinstance(v, BaseModel):
        v = v.model_dump(exclude_none=True)
    if isinstance(v, str):
        return repr(v if len(v) <= STR_MAX else v[:STR_MAX] + "…")
    if isinstance(v, bool):
        return str(v)
    if isinstance(v, float):
        return str(int(v)) if v.is_integer() else repr(v)
    if isinstance(v, (list, tuple)):
        return f"[{len(v)} item{'' if len(v) == 1 else 's'}]"
    if isinstance(v, dict):
        t = json.dumps(v, separators=(",", ":"), ensure_ascii=False, default=str)
        return t if len(t) <= DICT_MAX else t[:DICT_MAX] + "…"
    return str(v)


def _same(a: Any, b: Any) -> bool:
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b
    try:
        return bool(a == b)
    except Exception:
        return False


def args_summary(fn: Any, kwargs: dict[str, Any]) -> str:
    """The short form of a call's arguments for its note: in signature order,
    leaving out None and defaults; cut to ARGS_MAX bytes."""
    try:
        params = dict(inspect.signature(fn).parameters)
    except (TypeError, ValueError):
        params = {}
    order = [n for n in params if n in kwargs] + [n for n in kwargs if n not in params]
    parts = []
    for name in order:
        v = kwargs[name]
        p = params.get(name)
        if v is None or (p is not None and p.default is not inspect.Parameter.empty and _same(v, p.default)):
            continue
        parts.append(f"{name}={_arg_text(v)}")
    return cut_utf8(", ".join(parts), ARGS_MAX)


def told_everything(call: PendingCall, error: str) -> bool:
    """Whether an error reply leaves nothing of the call untold: every
    action request got a readable answer, none of them did something without
    saying so in this reply (a direct action that went through), none was
    answered with an error (its handler may have done part of its work
    before it raised), none cancelled older jobs (replace=true: no error text
    names those), and every job it queued is named. Otherwise its note stays
    for the next call."""
    if call.unanswered > 0 or call.direct_ok > 0 or call.action_errors > 0 or call.replaced > 0:
        return False
    return all(re.search(rf"#{j}\b", error) for j in call.job_ids)


@dataclass
class Ticket:
    """One tool call's part in the bookkeeping."""
    call: PendingCall | None = None
    report: str = ""
    shown: list[str] = field(default_factory=list)
    dropped: int = 0  # >0 only for the call that owns the dropped count
    generation: int | None = None  # the binding that read it (only that one acks the dropped count)
    connection: int | None = None  # the RCON connection it was read on (likewise)

    def prefix(self) -> str:
        return (self.report + "\n\n") if self.report else ""


class Notes:
    """This process's side of the notes, for the one character it plays."""

    def __init__(self, game: Any):
        self.game = game
        self.inflight: set[str] = set()  # note ids of this process's calls still running
        self.showing: set[str] = set()  # notes a running call is showing
        self.dropped_owner: str | None = None  # the call showing the dropped count
        self.background: set[asyncio.Task[Any]] = set()  # acks still finishing after the reply went out
        self.lock = asyncio.Lock()

    def on(self) -> bool:
        v = getattr(self.game, "mod_version", None)
        return v is not None and tuple(v) >= MIN_MOD

    async def begin(self, t: Ticket, original: Any, kwargs: dict[str, Any],
                    unbound: ModError | None = None) -> None:
        # Always: Bridge decides per request whether the game it is bound to
        # keeps notes (it may restart with a newer mod during this call).
        t.call = PendingCall(uuid.uuid4().hex, original.__name__, args_summary(original, kwargs))
        self.inflight.add(t.call.id)
        if unbound is not None:
            t.report = f"(couldn't read interrupted-call notes: {unbound})"
            return
        if not self.on():
            return
        async with self.lock:  # one report read at a time: no two calls show the same note
            await self._read(t)
            self.showing.update(t.shown)
            if t.dropped:
                self.dropped_owner = t.call.id

    async def _read(self, t: Ticket) -> None:
        try:
            # Taken before the read waits: an owner that acks and ends while
            # this read is on its way must not leave its count to this call.
            # (Only begin sets an owner, under the lock this read holds.)
            owned = self.dropped_owner is not None
            r = await self.game.call("take_pending", {"exclude": sorted(self.inflight | self.showing)})
            b = self.bound()
            # the answer may still hold a running call's note (a request re-sent
            # after a dropped connection carries the exclude list it was built with)
            notes = [n for n in as_list(r.get("notes"))
                     if isinstance(n, dict) and n.get("id") is not None
                     and str(n["id"]) not in self.inflight and str(n["id"]) not in self.showing]
            dropped = 0 if owned else int(r.get("dropped") or 0)
            report = fmt.pending_report({"notes": notes, "dropped": dropped})
            shown = [str(n["id"]) for n in notes]
        except Exception as e:
            # nothing shown, nothing acked: the notes stay for a later call
            t.report = f"(couldn't read interrupted-call notes: {e})"
            return
        t.report, t.shown, t.dropped = report, shown, dropped
        t.generation = b.bind_generation if b is not None else None
        t.connection = getattr(getattr(b, "rcon", None), "generation", None)

    def bound(self) -> Any:
        getter = getattr(self.game, "bound_bridge", None)
        return getter() if getter is not None else getattr(self.game, "_bridge", None)

    def end(self, t: Ticket) -> None:
        if t.call is not None:
            self.inflight.discard(t.call.id)
            if self.dropped_owner == t.call.id:
                self.dropped_owner = None
        self.showing.difference_update(t.shown)

    async def ack(self, t: Ticket, *, error: str | None = None, shown: bool = True) -> None:
        """Right before the reply goes out: the call's own note (unless an
        error reply leaves something of it untold) and, if the reply carries
        the report, the notes it showed; the dropped count only through the
        binding that read it. On the bound bridge, once, waiting at most
        ACK_TIMEOUT_S. The exchange itself is never cut off midway (that
        would leave half a reply on the connection for the next command):
        past the wait it finishes in the background. If the call is
        cancelled before the ack went on the wire, no ack is sent. Any
        failure only leaves notes to be reported later."""
        b = self.bound()
        if b is None or not getattr(b, "notes_supported", False):
            return  # the binding is gone (rebinding here would hold the reply up), or an older mod
        ids: list[str] = []
        c = t.call
        if c is not None and c.sent and (error is None or told_everything(c, error)):
            ids.append(c.id)
        dropped = 0
        if shown:
            ids += t.shown
            # The count is only known for the save and connection that read
            # it: after a rebind or a reconnect (a restored save may still
            # know this session) it may be another history. Then it stays,
            # to be shown again (at least once).
            if t.generation is not None and t.generation == b.bind_generation:
                dropped = t.dropped
        if not ids and not dropped:
            return
        started = asyncio.Event()  # set by RconClient.exec when the ack goes on the wire
        same_connection = t.connection if dropped else None

        async def send() -> Any:
            EXCHANGE_STARTED.set(started)
            if same_connection is not None:
                REQUIRE_CONNECTION.set(same_connection)  # else exec refuses: nothing acked, all shown again
            return await b.call_once("ack_pending", {"ids": ids, "dropped": dropped})

        task = asyncio.ensure_future(send())
        self.background.add(task)
        task.add_done_callback(self._ack_done)
        try:
            await asyncio.wait_for(asyncio.shield(task), ACK_TIMEOUT_S)
        except asyncio.CancelledError:
            # The client cancelled this call: its reply will not go out. An
            # ack not yet on the wire is dropped (the notes stay); one already
            # sent finishes, so the connection stays in step.
            if not started.is_set():
                task.cancel()
            raise
        except Exception:
            pass

    def _ack_done(self, task: asyncio.Task[Any]) -> None:
        self.background.discard(task)
        if not task.cancelled():
            task.exception()  # retrieved: a failed ack only leaves notes for later

    def wrap(self, fn: Any, original: Any) -> Any:
        """The outermost layer of every tool: report first, ack last."""

        @functools.wraps(fn)
        async def wrapper(*args: Any, **kwargs: Any) -> Any:
            t = Ticket()
            unbound: ModError | None = None
            try:
                await self.game.bridge()  # binds first, so a new session's first call reports too
            except ModError as e:
                # No game now: say the notes could not be read, and still run
                # the tool body, so a local argument error is the reply (its
                # first game call reports the connection error).
                unbound = e
            try:
                await self.begin(t, original, kwargs, unbound)
                token = CURRENT_CALL.set(t.call)
                try:
                    try:
                        out = await fn(*args, **kwargs)
                    except ToolError as e:
                        msg = t.prefix() + str(e)
                        await self.ack(t, error=str(e))  # its own text: the report may name other jobs
                        raise ToolError(msg) from e
                    except Exception as e:
                        # an unexpected error: its reply does not carry the report
                        await self.ack(t, error=str(e), shown=False)
                        raise
                    if not isinstance(out, str):
                        await self.ack(t, shown=False)
                        return out
                    await self.ack(t)
                    return t.prefix() + out
                finally:
                    CURRENT_CALL.reset(token)
            finally:
                self.end(t)

        return wrapper
