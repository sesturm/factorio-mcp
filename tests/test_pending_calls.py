"""Offline tests for interrupted calls (#62): a tool call that changes the game
sends a "reply pending" note with its action requests; the server acks it
right before the reply is returned; a call that is cancelled or whose
process ends keeps its note, and the next call for the character (same or
new session) reports it at the top of its reply, once.

FakeMod models the mod's side (scripts/pending.lua) in Python, the same way
the Lua test (tests/mod/pending_test.lua) checks the real module."""

from __future__ import annotations

import asyncio
import json
import os
import re
import signal
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import bridge as B
from factorio_mcp import pending as P
from factorio_mcp import tools as T
from factorio_mcp.game import Config, Game
from factorio_mcp.rcon import EXCHANGE_STARTED
from test_bridge import FakeFactorio
from test_research_tools import FakeApp

MOD = Path(__file__).resolve().parents[1] / "mod" / "factorio-mcp"


@pytest.fixture(autouse=True)
def state_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    return tmp_path


# ------------------------------------------------------------------ fake mod

class FakeMod:
    """The game side: jobs, and the pending notes of scripts/pending.lua."""

    def __init__(self, mod_version="0.4.0"):
        self.mod_version = mod_version
        self.notes: dict[str, list[dict]] = {}
        self.dropped: dict[str, int] = {}
        self.jobs: dict[int, dict] = {}
        self.next_job = 1
        self.fail: dict[str, str] = {}  # method -> error the handler raises
        self.said: list[str] = []
        self.ignore_exclude = False  # answer take_pending as if the exclude list were stale
        self.refuse_once: set[str] = set()  # binding check fails once (the session lost the character)
        self.binds = 0
        self.tick = 1000
        self.request_ids: dict[str, dict] = {}

    def _note(self, who, p):
        if not self.has_notes or not isinstance(p, dict) or not p.get("id"):
            return None
        lst = self.notes.setdefault(who, [])
        for n in lst:
            if n["id"] == p["id"]:
                return n
        n = {"id": p["id"], "tool": p.get("tool"), "args": p.get("args", ""), "jobs": [], "jobs_total": 0,
             "cancelled": 0, "done": [], "errors": []}
        lst.append(n)
        while len(lst) > 20:
            lst.pop(0)
            self.dropped[who] = self.dropped.get(who, 0) + 1
        return n

    @property
    def has_notes(self):
        return tuple(int(x) for x in self.mod_version.split(".")) >= (0, 4, 0)

    def handle(self, method, params):
        if method in self.refuse_once:
            self.refuse_once.discard(method)
            return {"ok": False, "error": f"this MCP session does not hold character '{params.get('companion')}'"}
        who = params.get("companion")
        note = self._note(who, params.get("pending")) if who else None
        if method in self.fail:
            if note is not None:
                note["errors"].append({"method": method, "error": self.fail[method]})
            return {"ok": False, "error": self.fail[method]}
        try:
            data = getattr(self, "m_" + method, lambda p: {})(params)
        except KeyError as e:
            return {"ok": False, "error": f"unknown job #{e}"}
        if note is not None:
            if method == "enqueue" and data.get("duplicate"):
                pass  # the first attempt recorded it
            elif method == "enqueue":
                if data["task_id"] not in note["jobs"]:
                    note["jobs"].append(data["task_id"])
                    note["jobs_total"] += 1
                note["cancelled"] += data.get("replaced") or 0
            elif method == "cancel":
                note["cancelled"] += data.get("cancelled", 0)
            elif method not in note["done"]:
                note["done"].append(method)
        return {"ok": True, "data": data}

    # methods
    def m_ping(self, p):
        return {"protocol_version": B.PROTOCOL_VERSION, "mod_version": self.mod_version, "tick": self.tick}

    def m_bind(self, p):
        self.binds += 1
        return {"position": {"x": 0, "y": 0}}

    def m_get_chat(self, p):
        return {"messages": [], "last_id": 0}

    def m_get_events(self, p):
        return {"events": [], "last_id": 0}

    def m_enqueue(self, p):
        rid = p.get("request_id")
        if rid and rid in self.request_ids:  # a re-sent request: the first attempt's answer
            return dict(self.request_ids[rid], duplicate=True)
        out = self._enqueue(p)
        if rid:
            self.request_ids[rid] = out
        return out

    def _enqueue(self, p):
        replaced = None
        if p.get("replace"):
            replaced = 0
            for j in self.jobs.values():
                if j["status"] in ("queued", "running"):
                    j["status"] = "cancelled"
                    replaced += 1
        jid = self.next_job
        self.next_job += 1
        self.jobs[jid] = {"status": "running", "type": p["task"]["type"], "detail": ""}
        out = {"task_id": jid}
        if replaced is not None:
            out["replaced"] = replaced
        return out

    def m_get_task(self, p):
        j = self.jobs[int(p["task_id"])]
        return {"status": j["status"], "type": j["type"], "detail": j["detail"]}

    def m_list_tasks(self, p):
        return {"queued": [], "recent": []}

    def m_cancel(self, p):
        n = 0
        for j in self.jobs.values():
            if j["status"] in ("queued", "running"):
                j["status"] = "cancelled"
                n += 1
        return {"cancelled": n}

    def m_say(self, p):
        self.said.append(p.get("text"))
        return {}

    def m_check_inventory(self, p):
        return {"owner": p["companion"], "inventory": {"coal": 5}}

    def m_take_pending(self, p):
        who = p["companion"]
        skip = set() if self.ignore_exclude else set(p.get("exclude") or [])
        out = []
        for n in self.notes.get(who, []):
            if n["id"] in skip:
                continue
            jobs = [dict(id=j, **self.jobs[j]) if j in self.jobs else {"id": j, "status": "unknown"} for j in n["jobs"]]
            out.append(dict(n, jobs=jobs, age_s=3))
        return {"notes": out, "dropped": self.dropped.get(who, 0)}

    def m_ack_pending(self, p):
        who = p["companion"]
        ids = set(p.get("ids") or [])
        before = len(self.notes.get(who, []))
        self.notes[who] = [n for n in self.notes.get(who, []) if n["id"] not in ids]
        self.dropped[who] = max(0, self.dropped.get(who, 0) - int(p.get("dropped") or 0))
        return {"removed": before - len(self.notes[who])}


CMD = re.compile(r'/silent-command remote\.call\("factorio_mcp","rpc","(\w+)","(.*)"\)$', re.S)


def parse(cmd):
    m = CMD.match(cmd)
    return m.group(1), json.loads(m.group(2).replace('\\"', '"').replace("\\\\", "\\"))


class ModRcon:
    """In-process RCON: the mod runs each command at once (the game ran it);
    a gate holds the reply back, as a slow or lost reply would."""

    def __init__(self, mod):
        self.mod = mod
        self.calls: list[tuple[str, dict]] = []
        self.gates: dict[str, asyncio.Event] = {}
        self.arrived: dict[str, asyncio.Event] = {}
        self.broken: set[str] = set()  # methods whose reply never comes (connection drops)
        self.hold_once: dict[str, asyncio.Event] = {}  # the first such call's reply waits for the event
        self.hold_at: dict[str, tuple[int, asyncio.Event]] = {}  # the n-th call's reply (1-based) waits
        self.empty: set[str] = set()  # the game ran it but the reply is empty
        self.queued: dict[str, asyncio.Event] = {}  # the request waits for the connection until the event
        self.lose_once: set[str] = set()  # the game runs it, the reply is lost (the connection drops)

    def seen(self, method) -> asyncio.Event:
        return self.arrived.setdefault(method, asyncio.Event())

    async def exec(self, cmd):
        method, params = parse(cmd)
        queued = self.queued.get(method)
        if queued is not None:  # waits for the connection (another exchange holds it)
            self.seen(f"{method}:queued").set()
            await queued.wait()
        started = EXCHANGE_STARTED.get()
        if started is not None:  # as RconClient.exec: the command goes on the wire now
            started.set()
        self.calls.append((method, params))
        if method in self.broken:  # the connection is down: the command never runs
            from factorio_mcp.rcon import RconError
            raise RconError("cannot connect to RCON", sent=False)
        reply = self.mod.handle(method, params)
        self.seen(method).set()
        if method in self.lose_once:
            self.lose_once.discard(method)
            from factorio_mcp.rcon import RconError
            raise RconError("connection reset", sent=True)
        gate = self.gates.get(method) or self.hold_once.pop(method, None)
        nth = self.hold_at.get(method)
        if gate is None and nth is not None and self.methods().count(method) == nth[0]:
            self.seen(f"{method}#{nth[0]}").set()
            gate = nth[1]
        if gate is not None:
            await gate.wait()
        return "" if method in self.empty else json.dumps(reply)

    def close(self):
        pass

    def methods(self):
        return [m for m, _ in self.calls]

    def params_of(self, method):
        return [p for m, p in self.calls if m == method]


class SplitReply(FakeFactorio):
    """TCP fake whose replies to `split` methods come in two parts: the
    length, then (after `pause` s) the rest, as a slow game would send them."""

    def __init__(self, handler, split, pause=0.5):
        super().__init__(handler, noise=False)
        self.split, self.pause = set(split), pause
        self.header_sent: dict[str, asyncio.Event] = {m: asyncio.Event() for m in self.split}

    async def _client(self, reader, writer):
        import struct
        self.writers.add(writer)
        try:
            while True:
                (size,) = struct.unpack("<i", await reader.readexactly(4))
                data = await reader.readexactly(size)
                req_id, kind = struct.unpack("<ii", data[:8])
                body = data[8:-2].decode()
                if kind == 3:
                    writer.write(self._packet(req_id, 2, b""))
                    await writer.drain()
                    continue
                self.commands.append(body)
                pkt = self._packet(req_id, 0, self._respond(body).encode())
                method = body.split('"rpc","', 1)[1].split('"', 1)[0] if '"rpc","' in body else ""
                if method in self.split:
                    writer.write(pkt[:4])  # the length, then a pause
                    await writer.drain()
                    self.header_sent[method].set()
                    await asyncio.sleep(self.pause)
                    writer.write(pkt[4:])
                else:
                    writer.write(pkt)
                await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionResetError, BrokenPipeError):
            pass

    def methods_since(self, n):
        return [c.split('"rpc","', 1)[1].split('"', 1)[0] for c in self.commands[n:] if '"rpc","' in c]


def session(mod, character="coal", inbox=True):
    """One MCP process: a real Game (bind, session file, mod version) on the fake."""
    game = Game(Config(character=character, inbox=inbox))
    rcon = ModRcon(mod)
    game._bridge.rcon = rcon
    app = FakeApp()
    T.register(app, game)
    return app.registry, game, rcon


async def cancel_when(task, event):
    await asyncio.wait_for(event.wait(), 5)
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task


# ------------------------------------------------------------ classification

def registered_methods() -> set[str]:
    names = set()
    for f in (MOD / "control.lua", MOD / "scripts" / "rpc.lua"):
        names |= set(re.findall(r'^\s*(?:rpc|M)\.register(?:_sliced)?\("(\w+)"', f.read_text(), re.M))
    return names


def test_every_mod_method_is_classified_once():
    """A new RPC method must be put in exactly one class (bridge.py): reads
    never carry a note, actions do. A method left out fails here."""
    groups = (B.READ_METHODS, B.SESSION_METHODS, B.ACTION_METHODS)
    names = registered_methods()
    assert len(names) > 50, names
    assert set().union(*groups) == names, (
        f"unclassified: {sorted(names - set().union(*groups))}; "
        f"not in the mod: {sorted(set().union(*groups) - names)}")
    for i, a in enumerate(groups):
        for b in groups[i + 1:]:
            assert not (a & b), a & b


def test_scan_methods_are_the_mods_sliced_ones():
    text = (MOD / "control.lua").read_text()
    sliced = set(re.findall(r'^\s*rpc\.register_sliced\("(\w+)"', text, re.M))
    assert sliced == B.SCAN_METHODS
    assert sliced <= B.READ_METHODS


def test_actions_carry_the_note_reads_never():
    for m in B.ACTION_METHODS:
        assert B.carries_note(m, {"mode": "ghosts"}), m
    for m in B.READ_METHODS | B.SESSION_METHODS:
        assert not B.carries_note(m, {}), m
    assert not B.carries_note("route_rail", {"mode": "plan"})  # a dry run / planning call
    assert B.carries_note("some_new_method", {})  # unknown = an action (the safe side)


def test_every_tool_goes_through_the_pending_wrapper():
    """A tool registered any other way than @tool would send its actions
    without a note: every registered tool must carry the wrapper, and every
    @tool in tools.py must be registered."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    src = (Path(T.__file__)).read_text()
    assert len(reg) == len(re.findall(r"^\s*@tool\(", src, re.M)) > 60
    # the outermost function of every registered tool is the wrapper of pending.py
    missing = [n for n, fn in reg.items() if not fn.__code__.co_filename.endswith(os.path.join("factorio_mcp", "pending.py"))]
    assert not missing, missing


def test_job_tools_all_go_through_enqueue():
    assert "enqueue" in B.ACTION_METHODS and "cancel" in B.ACTION_METHODS


# --------------------------------------------------------------- normal call

async def test_a_normal_call_acks_its_note_and_reports_nothing():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    out = await reg["walk_to"](x=10, y=20)
    assert "Interrupted" not in out
    enq = rcon.params_of("enqueue")[0]
    assert enq["pending"]["tool"] == "walk_to" and enq["pending"]["args"] == "x=10, y=20"
    acks = rcon.params_of("ack_pending")
    assert len(acks) == 1 and acks[0]["ids"] == [enq["pending"]["id"]]
    assert rcon.methods()[-1] == "ack_pending"  # right before the reply
    assert mod.notes["coal"] == []


async def test_read_only_tools_write_no_note_and_send_no_ack():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await reg["check_inventory"]()
    assert all("pending" not in p for _, p in rcon.calls)
    assert "ack_pending" not in rcon.methods()
    assert mod.notes.get("coal", []) == []


async def test_the_report_comes_first_in_every_call():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await reg["check_inventory"]()
    first_scoped = [m for m in rcon.methods() if m not in ("ping", "bind")][0]
    assert first_scoped == "take_pending"


# ------------------------------------------------------------- interruptions

async def test_cancelled_while_queueing_reports_the_job_on_the_next_call():
    """wait_s=0, cancelled while the enqueue reply is on its way: the job
    number never reached the server, but the note did reach the mod."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    rcon.gates["enqueue"] = asyncio.Event()
    task = asyncio.create_task(reg["walk_to"](x=10, y=20))
    await cancel_when(task, rcon.seen("enqueue"))
    assert "ack_pending" not in rcon.methods()
    del rcon.gates["enqueue"]
    out = await reg["check_inventory"]()
    assert out.startswith("Interrupted calls")
    head = out.split("\n\n")[0]
    assert "walk_to(x=10, y=20)" in head and "job #1 (walk_to): running" in head
    again = await reg["check_inventory"]()
    assert "Interrupted" not in again  # exactly once


async def test_cancelled_while_waiting_reports_the_job_once():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    task = asyncio.create_task(reg["walk_to"](x=1, y=2, wait_s=30))
    await asyncio.wait_for(rcon.seen("get_task").wait(), 5)
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task
    mod.jobs[1]["status"], mod.jobs[1]["detail"] = "done", "arrived at (1, 2)"
    out = await reg["job_status"](job_id=1)
    head = out.split("\n\n")[0]
    assert "walk_to(x=1, y=2" in head and "job #1 (walk_to): done: arrived at (1, 2)" in head
    assert "Interrupted" not in await reg["check_inventory"]()


async def test_an_interrupted_direct_action_is_reported_as_carried_out():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    rcon.gates["say"] = asyncio.Event()
    task = asyncio.create_task(reg["say"](text="hello"))
    await cancel_when(task, rcon.seen("say"))
    del rcon.gates["say"]
    out = await reg["check_inventory"]()
    head = out.split("\n\n")[0]
    assert "say(text='hello')" in head and "say request carried out by the game (say)" in head


async def test_a_refused_action_says_the_game_refused_it():
    mod = FakeMod()
    mod.fail["say"] = "chat is off"
    reg, game, rcon = session(mod)
    rcon.gates["say"] = asyncio.Event()
    task = asyncio.create_task(reg["say"](text="hello"))
    await cancel_when(task, rcon.seen("say"))
    del rcon.gates["say"]
    mod.fail.clear()
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "raised an error (part of it may have happened): chat is off" in head


async def test_a_new_session_for_the_character_gets_the_report():
    """The process ends mid-call (no ack, no cleanup): the next process for
    the same character reports it on its first call."""
    mod = FakeMod()
    reg1, game1, rcon1 = session(mod)
    rcon1.gates["enqueue"] = asyncio.Event()
    task = asyncio.create_task(reg1["walk_to"](x=5, y=6, wait_s=10))
    await cancel_when(task, rcon1.seen("enqueue"))  # the process is gone; game1 is never closed
    game1._session.release()  # the OS drops the lock with the process
    reg2, game2, rcon2 = session(mod)
    out = await reg2["check_inventory"]()
    assert "walk_to(x=5, y=6" in out.split("\n\n")[0]
    assert "Interrupted" not in await reg2["check_inventory"]()


async def test_a_killed_process_leaves_its_note_for_the_next_one(state_dir):
    """A real process is SIGKILLed while its walk_to waits; a new process
    for the same character reports the job on its first call."""
    mod = FakeMod()
    fake = FakeFactorio(mod.handle, noise=False)
    port = await fake.start()
    script = textwrap.dedent(f"""
        import asyncio
        from factorio_mcp import tools as T
        from factorio_mcp.game import Config, Game

        class App:
            def __init__(self): self.registry = {{}}
            def tool(self, name=None, description=None):
                def deco(fn):
                    self.registry[name] = fn
                    return fn
                return deco

        async def main():
            game = Game(Config(port={port}, password="pw", character="coal"))
            app = App()
            T.register(app, game)
            await app.registry["walk_to"](x=7, y=8, wait_s=60)

        asyncio.run(main())
    """)
    env = dict(os.environ, XDG_STATE_HOME=str(state_dir))
    p = subprocess.Popen([sys.executable, "-c", script], env=env)
    try:
        for _ in range(200):
            if any(c.startswith('/silent-command remote.call("factorio_mcp","rpc","get_task"') for c in fake.commands):
                break
            await asyncio.sleep(0.05)
        else:
            pytest.fail("the child never started waiting")
        p.send_signal(signal.SIGKILL if hasattr(signal, "SIGKILL") else signal.SIGTERM)
        await asyncio.get_running_loop().run_in_executor(None, p.wait, 10)
        assert not any('"ack_pending"' in c for c in fake.commands)
        game = Game(Config(port=port, password="pw", character="coal"))
        app = FakeApp()
        T.register(app, game)
        try:
            out = await app.registry["check_inventory"]()
            head = out.split("\n\n")[0]
            assert "walk_to(x=7, y=8, wait_s=60)" in head and "job #1 (walk_to): running" in head
            assert "Interrupted" not in await app.registry["check_inventory"]()
        finally:
            await game.close()
    finally:
        if p.poll() is None:
            p.kill()
        await fake.stop()


async def test_a_lost_report_is_shown_again():
    """The call carrying the report is interrupted in turn: nothing was
    acked, so the next call shows it again."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    rcon.gates["say"] = asyncio.Event()
    t1 = asyncio.create_task(reg["say"](text="one"))
    await cancel_when(t1, rcon.seen("say"))
    rcon.arrived.pop("say")
    t2 = asyncio.create_task(reg["say"](text="two"))  # reads the report, then is cut off too
    await cancel_when(t2, rcon.seen("say"))
    del rcon.gates["say"]
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "text='one'" in head and "text='two'" in head


async def test_a_call_in_flight_is_not_reported_by_a_concurrent_call():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    slow = asyncio.create_task(reg["walk_to"](x=1, y=1, wait_s=30))
    await asyncio.wait_for(rcon.seen("get_task").wait(), 5)
    out = await reg["check_inventory"]()
    assert "Interrupted" not in out
    mod.jobs[1]["status"] = "done"
    await slow
    assert mod.notes["coal"] == []


async def test_a_report_on_screen_in_one_call_is_not_repeated_by_a_concurrent_one():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    rcon.gates["say"] = asyncio.Event()
    t = asyncio.create_task(reg["say"](text="lost"))
    await cancel_when(t, rcon.seen("say"))
    del rcon.gates["say"]
    rcon.gates["get_task"] = asyncio.Event()
    mod.jobs[9] = {"status": "running", "type": "walk_to", "detail": ""}
    shows = asyncio.create_task(reg["job_status"](job_id=9))  # takes the report, then waits
    await asyncio.wait_for(rcon.seen("get_task").wait(), 5)
    other = await reg["check_inventory"]()
    assert "Interrupted" not in other
    rcon.gates["get_task"].set()
    assert "text='lost'" in (await shows).split("\n\n")[0]


async def test_the_report_rides_on_an_error_reply_too():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    rcon.gates["say"] = asyncio.Event()
    t = asyncio.create_task(reg["say"](text="hi"))
    await cancel_when(t, rcon.seen("say"))
    del rcon.gates["say"]
    with pytest.raises(ToolError) as ei:
        await reg["job_status"](job_id=77)  # unknown job: the call fails
    assert str(ei.value).startswith("Interrupted calls") and "text='hi'" in str(ei.value)
    assert mod.notes["coal"] == []  # shown (in the error), so acked


async def test_a_failed_ack_still_returns_the_reply():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    rcon.broken.add("ack_pending")
    out = await asyncio.wait_for(reg["walk_to"](x=3, y=4), 3)  # no retry waits before the reply
    assert out.startswith("Job #1 (walk_to) queued.")
    assert rcon.methods().count("ack_pending") == 1
    rcon.broken.clear()
    # the stale note shows up once, harmlessly
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "walk_to(x=3, y=4)" in head
    assert "Interrupted" not in await reg["check_inventory"]()


async def test_dropped_notes_are_counted_in_the_report():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    for i in range(22):
        mod.handle("say", {"companion": "coal", "pending": {"id": f"n{i}", "tool": "say", "args": ""}})
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "2 older interrupted call(s) were dropped" in head
    assert head.count("\n- say") == 20
    assert mod.dropped["coal"] == 0 and mod.notes["coal"] == []


async def test_notes_are_per_character():
    mod = FakeMod()
    mod.handle("say", {"companion": "iron", "pending": {"id": "x", "tool": "say", "args": ""}})
    reg, game, rcon = session(mod, character="coal")
    assert "Interrupted" not in await reg["check_inventory"]()
    assert len(mod.notes["iron"]) == 1


# ---------------------------------------------------------- multi-step tools

async def test_run_plan_gathers_every_step_on_one_note():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    rcon.hold_at["enqueue"] = (2, asyncio.Event())  # the first step goes through, the second reply hangs
    steps = [T.PlanStep(type="walk_to", x=1, y=1), T.PlanStep(type="walk_to", x=2, y=2)]
    t = asyncio.create_task(reg["run_plan"](steps=steps))
    await cancel_when(t, rcon.seen("enqueue#2"))
    first, second = rcon.params_of("enqueue")
    assert first["pending"]["id"] == second["pending"]["id"]
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "run_plan(steps=[2 items])" in head and "job #1 (walk_to)" in head and "job #2 (walk_to)" in head
    assert head.count("\n- ") == 1  # one note for the whole plan


async def test_distribute_items_notes_its_enqueue_not_its_plan():
    mod = FakeMod()
    mod.m_plan_distribution = lambda p: {"item": "coal", "label": "boiler", "count": 5, "held": 5,
                                         "requested": 5, "planned": 5, "targets": [], "matched": 1}
    reg, game, rcon = session(mod)
    await reg["distribute_items"](item="coal", entity_name="boiler", count=5, radius=10)
    assert "pending" not in rcon.params_of("plan_distribution")[0]
    assert rcon.params_of("enqueue")[0]["pending"]["tool"] == "distribute_items"


async def test_cancel_all_of_a_replace_without_work_is_reported():
    """distribute_items replace=true with nothing to do cancels the queue; a
    lost reply to that still says what it cancelled."""
    mod = FakeMod()
    mod.m_plan_distribution = lambda p: {"item": "coal", "label": "boiler", "count": 5, "held": 0,
                                         "requested": 5, "planned": 0, "targets": [], "matched": 1}
    mod.jobs[1] = {"status": "running", "type": "walk_to", "detail": ""}
    mod.next_job = 2
    reg, game, rcon = session(mod)
    rcon.gates["cancel"] = asyncio.Event()
    t = asyncio.create_task(reg["distribute_items"](item="coal", entity_name="boiler", count=5, radius=10,
                                                     replace=True))
    await cancel_when(t, rcon.seen("cancel"))
    del rcon.gates["cancel"]
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "distribute_items(" in head and "cancelled 1 of your running/queued job(s)" in head


# --------------------------------------------------------------- older mods

async def test_an_older_mod_sees_no_notes_reports_or_acks():
    mod = FakeMod(mod_version="0.3.8")
    reg, game, rcon = session(mod)
    await reg["walk_to"](x=1, y=2)
    await reg["say"](text="hi")
    assert not {"take_pending", "ack_pending"} & set(rcon.methods())
    assert all("pending" not in p for _, p in rcon.calls)


def test_minimum_mod_is_040():
    assert P.MIN_MOD == (0, 4, 0)


# ------------------------------------------------------------ args summary

def test_args_summary_is_short_and_skips_defaults():
    def f(x: float, y: float, arrive_within: float = 1.0, wait_s: float | None = None, replace: bool = False):
        pass
    assert P.args_summary(f, {"x": 10, "y": 20.5, "arrive_within": 1.0, "wait_s": None, "replace": False}) == \
        "x=10, y=20.5"
    assert P.args_summary(f, {"x": 1, "y": 2, "replace": True, "wait_s": 5}) == "x=1, y=2, wait_s=5, replace=True"


def test_args_summary_is_cut_by_bytes_like_the_mod():
    def f(text: str = ""):
        pass
    s = P.args_summary(f, {"text": "ä" * 500})
    assert len(s.encode()) <= P.ARGS_MAX == 200
    s.encode().decode()  # whole characters only
    lua = (MOD / "scripts" / "pending.lua").read_text()
    assert re.search(r"M\.ARGS_MAX = 200\b", lua)


def test_limits_match_the_mod():
    from factorio_mcp import format as F
    lua = (MOD / "scripts" / "pending.lua").read_text()
    assert F.PENDING_MAX_NOTES == int(re.search(r"M\.MAX_NOTES = (\d+)", lua).group(1)) == 20
    assert F.PENDING_JOBS_SHOWN == int(re.search(r"M\.REPORT_JOBS = (\d+)", lua).group(1)) == 10
    assert P.ARGS_MAX == int(re.search(r"M\.ARGS_MAX = (\d+)", lua).group(1))


def test_report_lists_the_jobs_beyond_the_shown_ones_by_number():
    from factorio_mcp import format as F
    jobs = [{"id": i, "status": "queued", "type": "walk_to"} for i in range(1, 11)]
    text = F.pending_report({"notes": [{"id": "a", "tool": "run_plan", "args": "steps=[25 items]", "age_s": 5,
                                        "jobs": jobs, "more_ids": list(range(11, 26)), "jobs_total": 60}],
                             "dropped": 0})
    assert "job #10 (walk_to): queued" in text
    assert "15 more job(s) without state here: #11, #12" in text and "#25" in text
    assert "35 more job(s) not recorded" in text


# ------------------------------------------------------------ review fixes

def add_note(mod, nid, who="coal", **kw):
    mod.handle("say", {"companion": who, "pending": {"id": nid, "tool": "say", "args": kw.get("args", "")}})


async def test_parallel_calls_never_show_the_same_note():
    """The second call starts while the first still waits for take_pending,
    and reads while the first is still showing the note (explicit events)."""
    mod = FakeMod()
    mod.jobs[9] = {"status": "running", "type": "walk_to", "detail": ""}
    reg, game, rcon = session(mod)
    await game.bridge()
    add_note(mod, "lost")
    hold_read, hold_work = asyncio.Event(), asyncio.Event()
    rcon.hold_once["take_pending"] = hold_read
    rcon.hold_once["get_task"] = hold_work
    first = asyncio.create_task(reg["job_status"](job_id=9))
    await asyncio.wait_for(rcon.seen("take_pending").wait(), 5)
    second = asyncio.create_task(reg["check_inventory"]())
    hold_read.set()
    await asyncio.wait_for(rcon.seen("get_task").wait(), 5)  # first has read and is showing the note
    out2 = await asyncio.wait_for(second, 5)
    hold_work.set()
    out1 = await asyncio.wait_for(first, 5)
    assert "Interrupted" in out1 and "Interrupted" not in out2, (out1, out2)
    assert mod.notes["coal"] == []


async def test_only_one_parallel_call_owns_the_dropped_count():
    """Deterministic order (explicit events, no sleeps): the second call
    reads while the first still owns the dropped count, a drop happens in
    between. Each drop is shown exactly once: the first shows the 2 it
    read, the second none, and the later drop waits for the next call."""
    mod = FakeMod()
    mod.jobs[9] = {"status": "running", "type": "walk_to", "detail": ""}
    reg, game, rcon = session(mod)
    await game.bridge()
    for i in range(22):
        add_note(mod, f"n{i}")
    assert mod.dropped["coal"] == 2
    hold_read, hold_work = asyncio.Event(), asyncio.Event()
    rcon.hold_once["take_pending"] = hold_read
    rcon.hold_once["get_task"] = hold_work  # the first call, after its read, still running
    first = asyncio.create_task(reg["job_status"](job_id=9))
    await asyncio.wait_for(rcon.seen("take_pending").wait(), 5)
    second = asyncio.create_task(reg["check_inventory"]())
    add_note(mod, "n22")  # one more drop while the first report is on its way
    hold_read.set()
    await asyncio.wait_for(rcon.seen("get_task").wait(), 5)  # first has read and owns the count
    out2 = await asyncio.wait_for(second, 5)  # reads while the first owns the count
    hold_work.set()
    out1 = await asyncio.wait_for(first, 5)
    out3 = await reg["check_inventory"]()

    def dropped(o):
        return [int(m) for m in re.findall(r"(\d+) older interrupted call\(s\) were dropped", o)]

    assert dropped(out1) == [2] and dropped(out2) == [] and dropped(out3) == [1], (out1, out2, out3)
    assert mod.dropped["coal"] == 0


async def test_a_later_call_shows_only_the_drops_since_the_last_report():
    """The other order: the first call has acked before the next one reads."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await game.bridge()
    for i in range(22):
        add_note(mod, f"n{i}")
    out1 = await reg["check_inventory"]()
    for i in range(22, 43):
        add_note(mod, f"n{i}")  # 21 new notes: one more drop
    out2 = await reg["check_inventory"]()
    assert "2 older interrupted call(s) were dropped" in out1
    assert "1 older interrupted call(s) were dropped" in out2 and mod.dropped["coal"] == 0


async def test_a_note_of_a_call_still_in_flight_is_never_shown():
    """Even when the mod's answer contains it (an exclude list gone stale,
    e.g. a take_pending re-sent after a dropped connection)."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    slow = asyncio.create_task(reg["walk_to"](x=1, y=1, wait_s=30))
    await asyncio.wait_for(rcon.seen("get_task").wait(), 5)
    mod.ignore_exclude = True
    out = await reg["check_inventory"]()
    assert "walk_to" not in out
    mod.jobs[1]["status"] = "done"
    await slow
    assert mod.notes["coal"] == []


async def test_an_error_after_the_enqueue_keeps_the_note_so_the_job_is_reported():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    mod.fail["get_task"] = "lost the game"
    with pytest.raises(ToolError, match="lost the game"):
        await reg["walk_to"](x=3, y=4, wait_s=5)
    mod.fail.clear()
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "walk_to(x=3, y=4, wait_s=5)" in head and "job #1 (walk_to): running" in head


async def test_an_error_naming_the_job_acks_the_note():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    orig = mod.m_enqueue

    def failing(p):
        out = orig(p)
        mod.jobs[out["task_id"]].update(status="failed", detail="no path")
        return out

    mod.m_enqueue = failing
    with pytest.raises(ToolError, match="Job #1"):
        await reg["walk_to"](x=3, y=4, wait_s=5)
    assert "Interrupted" not in await reg["check_inventory"]()


async def test_an_unreadable_report_says_so_and_acks_nothing():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    add_note(mod, "x")
    mod.m_take_pending = lambda p: {"notes": [{"id": "x", "tool": "say", "age_s": "soon"}], "dropped": "two"}
    out = await reg["check_inventory"]()
    assert out.startswith("(couldn't read interrupted-call notes:")
    assert "ack_pending" not in rcon.methods()
    assert len(mod.notes["coal"]) == 1


async def test_a_hanging_ack_does_not_hold_the_reply():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    rcon.gates["ack_pending"] = asyncio.Event()  # never answers
    out = await asyncio.wait_for(reg["walk_to"](x=1, y=2), P.ACK_TIMEOUT_S + 2)
    assert out.startswith("Job #1 (walk_to) queued.")


async def test_an_ack_never_rebinds():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await reg["walk_to"](x=1, y=2)
    binds = mod.binds
    mod.refuse_once.add("ack_pending")
    await reg["walk_to"](x=1, y=3)
    assert mod.binds == binds


async def test_rollback_cleanup_never_lands_on_the_tools_note():
    """A rebind inside a tool call that finds a rollback cancels the stale
    lane: that cancel is cleanup, not the tool's action."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await game.bridge()
    game._write_queue_state({"chain": "old", "last_tick": 10 ** 9})
    mod.refuse_once.add("enqueue")
    await reg["walk_to"](x=1, y=2)
    cancels = rcon.params_of("cancel")
    assert cancels and all("pending" not in c for c in cancels)


def test_report_wording_for_errors_refusals_and_nothing_done():
    from factorio_mcp import format as F
    text = F.pending_report({"notes": [
        {"id": "a", "tool": "say", "args": "", "age_s": 1, "errors": [{"method": "say", "error": "chat is off"}]},
        {"id": "b", "tool": "build_blueprint", "args": "", "age_s": 1, "done": ["place_blueprint_ghosts"]},
        {"id": "c", "tool": "route_rail", "args": "", "age_s": 1, "refused": [{"method": "route_rail", "reason": "blocked"}]},
        {"id": "d", "tool": "deconstruct", "args": "", "age_s": 1, "nothing": ["order_deconstruction"]},
    ], "dropped": 0})
    assert "say raised an error (part of it may have happened): chat is off; check before repeating" in text
    assert "refused" not in text.split("\n")[1]
    assert "build_blueprint request carried out by the game (place_blueprint_ghosts)" in text
    assert "the game refused route_rail: blocked" in text
    assert "the game did nothing for order_deconstruction" in text


# ----------------------------------------------------- review round 1 (#70)

async def test_an_empty_reply_to_an_action_keeps_the_note():
    """The game ran the action but the reply was empty: that is no answer,
    so the error reply does not tell everything and the note stays."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await game.bridge()
    rcon.empty.add("say")
    with pytest.raises(ToolError, match="empty response"):
        await reg["say"](text="hi")
    rcon.empty.clear()
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "say(text='hi')" in head and "carried out by the game (say)" in head


async def test_a_decoded_error_reply_counts_as_answered():
    """The tally itself: an ok:false envelope is an answer (unanswered back
    to 0) but an action error; an empty reply stays unanswered."""
    mod = FakeMod()
    mod.fail["say"] = "chat is off"
    game = Game(Config(character="coal"))
    game._bridge.rcon = ModRcon(mod)
    b = await game.bridge()
    call = B.PendingCall("c1", "say", "")
    token = B.CURRENT_CALL.set(call)
    try:
        with pytest.raises(B.ModError):
            await b.call("say", {"text": "x"})
        assert call.unanswered == 0 and call.action_errors == 1
        mod.fail.clear()
        game._bridge.rcon.empty.add("say")
        with pytest.raises(B.ModError, match="empty response"):
            await b.call("say", {"text": "y"})
        assert call.unanswered == 1
    finally:
        B.CURRENT_CALL.reset(token)


async def test_an_error_from_an_action_keeps_the_note():
    """An action the game answered with an error may have done part of its
    work (the handler raised midway): the note stays for the next call."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    mod.fail["say"] = "chat is off"
    with pytest.raises(ToolError, match="chat is off"):
        await reg["say"](text="hi")
    mod.fail.clear()
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "say(text='hi')" in head and "say raised an error" in head


async def test_a_rebind_refusal_is_not_an_action_error():
    """'does not hold character' comes from the binding check before the
    handler: nothing ran, the call is repeated after the rebind."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await game.bridge()
    mod.refuse_once.add("say")
    await reg["say"](text="hi")
    assert mod.notes["coal"] == []


async def test_a_newer_mod_after_a_restart_gets_the_note():
    """Bound against 0.3.8; the server restarts with 0.4.0 while a call
    runs: the request re-sent after the rebind carries the note."""
    mod = FakeMod(mod_version="0.3.8")
    reg, game, rcon = session(mod)
    await reg["say"](text="before")
    assert all("pending" not in p for _, p in rcon.calls)
    mod.mod_version = "0.4.0"
    mod.refuse_once.add("enqueue")  # the restarted game no longer knows the session
    await reg["walk_to"](x=1, y=2)
    enq = rcon.params_of("enqueue")
    assert "pending" not in enq[0] and enq[1]["pending"]["tool"] == "walk_to"
    assert game.mod_version == (0, 4, 0)
    assert mod.notes["coal"] == []  # and acked


async def test_an_older_mod_after_a_restart_gets_no_note_and_no_ack():
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await game.bridge()
    mod.mod_version = "0.3.8"
    mod.refuse_once.add("enqueue")
    await reg["walk_to"](x=1, y=2)
    assert "pending" not in rcon.params_of("enqueue")[-1]
    assert "ack_pending" not in rcon.methods()


async def test_the_dropped_owner_is_taken_before_the_read():
    """The owner acks the dropped count and ends while another call's read is
    on its way (answered before that ack): the other call must not show the
    same drops again."""
    mod = FakeMod()
    mod.jobs[9] = {"status": "running", "type": "walk_to", "detail": ""}
    reg, game, rcon = session(mod)
    await game.bridge()
    for i in range(22):
        add_note(mod, f"n{i}")
    hold_work = asyncio.Event()
    rcon.hold_once["get_task"] = hold_work
    owner = asyncio.create_task(reg["job_status"](job_id=9))
    await asyncio.wait_for(rcon.seen("get_task").wait(), 5)  # owner has read the 2 drops
    hold_read = asyncio.Event()
    rcon.hold_once["take_pending"] = hold_read
    rcon.arrived.pop("take_pending")
    other = asyncio.create_task(reg["check_inventory"]())
    await asyncio.wait_for(rcon.seen("take_pending").wait(), 5)  # the mod answered: still 2 dropped
    hold_work.set()
    out1 = await asyncio.wait_for(owner, 5)  # acks the 2, ends
    hold_read.set()
    out2 = await asyncio.wait_for(other, 5)
    assert "2 older interrupted call(s) were dropped" in out1
    assert "dropped" not in out2, out2


async def test_the_dropped_count_is_acked_only_by_the_binding_that_read_it():
    mod = FakeMod()
    mod.jobs[9] = {"status": "running", "type": "walk_to", "detail": ""}
    reg, game, rcon = session(mod)
    await game.bridge()
    for i in range(22):
        add_note(mod, f"n{i}")
    mod.refuse_once.add("get_task")  # the binding is lost between the read and the ack
    out = await reg["job_status"](job_id=9)
    assert "2 older interrupted call(s) were dropped" in out
    assert rcon.params_of("ack_pending")[-1]["dropped"] == 0
    assert mod.dropped["coal"] == 2  # shown again by a later call: at least once


async def test_a_slow_ack_does_not_desync_the_connection(monkeypatch):
    """The ack's reply arrives in two parts, the second after the server
    stopped waiting: the exchange must still finish on the connection, or
    the next command reads the rest of the ack as its own reply."""
    monkeypatch.setattr(P, "ACK_TIMEOUT_S", 0.2)
    mod = FakeMod()

    fake = SplitReply(mod.handle, {"ack_pending"})
    port = await fake.start()
    game = Game(Config(port=port, password="pw", character="coal"))
    app = FakeApp()
    T.register(app, game)
    try:
        out = await asyncio.wait_for(app.registry["walk_to"](x=1, y=2), 2)
        assert out.startswith("Job #1 (walk_to) queued.")
        before = len(fake.commands)
        out2 = await asyncio.wait_for(app.registry["check_inventory"](), 5)
        assert "coal" in out2 and "Interrupted" not in out2
        after = [c.split('"rpc","', 1)[1].split('"', 1)[0] for c in fake.commands[before:]]
        assert after.count("take_pending") == 1, after  # no garbled reply, no re-send
        assert mod.notes["coal"] == []  # the slow ack still went through
    finally:
        await game.close()
        await fake.stop()


async def test_a_local_argument_error_comes_back_without_a_connection(monkeypatch):
    """The preflight bind fails (no game): the tool body still runs, so a
    local validation error is the reply, with the unread-notes hint."""
    monkeypatch.setattr(B, "RETRY_DELAYS_S", ())
    mod = FakeMod()
    reg, game, rcon = session(mod)
    rcon.broken.update({"ping", "bind"})
    with pytest.raises(ToolError) as ei:
        await reg["run_plan"](steps=[T.PlanStep(type="craft", item_count=3)])
    assert "couldn't read interrupted-call notes" in str(ei.value)
    assert "step 1: a craft step needs a recipe" in str(ei.value)


async def test_a_valid_call_while_unreachable_says_why(monkeypatch):
    monkeypatch.setattr(B, "RETRY_DELAYS_S", ())
    mod = FakeMod()
    reg, game, rcon = session(mod)
    rcon.broken.update({"ping", "bind"})
    with pytest.raises(ToolError, match="cannot use the game"):
        await reg["check_inventory"]()
    assert "ack_pending" not in rcon.methods()


def test_report_wording_for_partial_placements():
    from factorio_mcp import format as F
    text = F.pending_report({"notes": [
        {"id": "a", "tool": "build_blueprint", "args": "", "age_s": 1, "partial": [
            {"method": "place_blueprint_ghosts", "what": "placed", "count": 3, "trees": 2, "missed": 8,
             "examples": ["belt at (1, 0)", "belt at (2, 0)"]}]},
    ], "dropped": 0})
    assert ("build_blueprint request partially carried out by the game: place_blueprint_ghosts placed 3 "
            "(and marked 2 tree(s)), 8 left out (e.g. belt at (1, 0); belt at (2, 0)); check before repeating") in text


# ----------------------------------------------------- review round 2 (#70)

async def test_a_call_cancelled_before_its_ack_is_sent_keeps_its_note():
    """The client cancels while the ack still waits for the connection: the
    reply never goes out, so no ack may be sent; the note is reported next."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await game.bridge()
    rcon.queued["ack_pending"] = asyncio.Event()
    t = asyncio.create_task(reg["walk_to"](x=3, y=4))
    await cancel_when(t, rcon.seen("ack_pending:queued"))
    rcon.queued["ack_pending"].set()
    del rcon.queued["ack_pending"]
    await asyncio.sleep(0)
    assert "ack_pending" not in rcon.methods()
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "walk_to(x=3, y=4)" in head and "job #1 (walk_to)" in head


async def test_a_call_cancelled_during_its_ack_keeps_the_connection_in_step():
    """The ack is already on the wire when the client cancels: it finishes,
    and the next call reads its own replies."""
    mod = FakeMod()
    fake = SplitReply(mod.handle, {"ack_pending"})
    port = await fake.start()
    game = Game(Config(port=port, password="pw", character="coal"))
    app = FakeApp()
    T.register(app, game)
    try:
        t = asyncio.create_task(app.registry["walk_to"](x=1, y=2))
        await asyncio.wait_for(fake.header_sent["ack_pending"].wait(), 5)
        await asyncio.sleep(0.1)  # the client has read the length
        t.cancel()
        with pytest.raises(asyncio.CancelledError):
            await t
        n = len(fake.commands)
        out = await asyncio.wait_for(app.registry["check_inventory"](), 5)
        assert "coal x5" in out and "Interrupted" not in out
        assert fake.methods_since(n).count("take_pending") == 1  # no garbled reply, no re-send
        assert mod.notes["coal"] == []  # the ack that was on the wire went through
    finally:
        await game.close()
        await fake.stop()


async def test_a_call_cancelled_during_the_report_read_leaves_the_connection_usable():
    mod = FakeMod()
    fake = SplitReply(mod.handle, {"take_pending"})
    port = await fake.start()
    game = Game(Config(port=port, password="pw", character="coal"))
    app = FakeApp()
    T.register(app, game)
    try:
        t = asyncio.create_task(app.registry["check_inventory"]())
        await asyncio.wait_for(fake.header_sent["take_pending"].wait(), 5)
        await asyncio.sleep(0.1)  # the client has read the length
        t.cancel()
        with pytest.raises(asyncio.CancelledError):
            await t
        fake.split.clear()
        n = len(fake.commands)
        out = await asyncio.wait_for(app.registry["check_inventory"](), 5)
        assert "coal x5" in out
        assert fake.methods_since(n).count("take_pending") == 1, fake.methods_since(n)
    finally:
        await game.close()
        await fake.stop()


async def test_an_error_after_a_replace_keeps_the_note():
    """replace=true cancelled older jobs; the error reply does not say so,
    so the note (with the cancelled count) stays for the next call."""
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await reg["walk_to"](x=1, y=1)  # job #1 running
    orig = mod.m_enqueue

    def failing(p):
        out = orig(p)
        mod.jobs[out["task_id"]].update(status="failed", detail="no path")
        return out

    mod.m_enqueue = failing
    with pytest.raises(ToolError, match="Job #2"):
        await reg["walk_to"](x=3, y=4, wait_s=5, replace=True)
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "replace=True" in head and "cancelled 1 of your running/queued job(s)" in head


# ----------------------------------------------------- review round 3 (#70)

async def test_a_replayed_replace_still_keeps_the_note_on_error(monkeypatch):
    """The reply to an enqueue with replace=true is lost; the re-sent request
    is answered as duplicate. Its replaced count still reaches the bridge,
    so the error reply does not ack the note."""
    monkeypatch.setattr(B, "RETRY_DELAYS_S", (0,))
    mod = FakeMod()
    reg, game, rcon = session(mod)
    await reg["walk_to"](x=1, y=1)  # job #1 running
    orig = mod._enqueue

    def failing(p):
        out = orig(p)
        mod.jobs[out["task_id"]].update(status="failed", detail="no path")
        return out

    mod._enqueue = failing
    rcon.lose_once.add("enqueue")
    with pytest.raises(ToolError, match="Job #2"):
        await reg["walk_to"](x=3, y=4, wait_s=5, replace=True)
    assert rcon.methods().count("enqueue") == 3  # the first walk_to, the lost one, its replay
    head = (await reg["check_inventory"]()).split("\n\n")[0]
    assert "replace=True" in head and "cancelled 1 of your running/queued job(s)" in head


async def test_the_dropped_count_is_not_acked_over_another_connection():
    """take_pending and the ack must use the same RCON connection for the
    dropped part: after a reconnect in between (e.g. a restored save that
    still knows the session, so no rebind) the count may be another one."""
    mod = FakeMod()
    mod.jobs[9] = {"status": "running", "type": "walk_to", "detail": ""}
    fake = FakeFactorio(mod.handle, noise=False)
    port = await fake.start()
    game = Game(Config(port=port, password="pw", character="coal"))
    app = FakeApp()
    T.register(app, game)
    try:
        await game.bridge()
        for i in range(22):
            add_note(mod, f"n{i}")
        orig = mod.m_get_task

        def reconnecting(p):
            game._bridge.rcon.close()  # the connection drops between the read and the ack
            mod.m_get_task = orig
            return orig(p)

        mod.m_get_task = reconnecting
        out = await asyncio.wait_for(app.registry["job_status"](job_id=9), 10)
        assert "2 older interrupted call(s) were dropped" in out
        assert mod.dropped["coal"] == 2  # not subtracted: shown again later (at least once)
        out2 = await app.registry["check_inventory"]()
        assert "2 older interrupted call(s) were dropped" in out2 and mod.dropped["coal"] == 0
    finally:
        await game.close()
        await fake.stop()
