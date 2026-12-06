"""Offline tests for the 0.2.19 plumbing: ambient ALERTS lines (mod 0.2.19+
attaches them to scoped responses; the bridge collects, the tool wrappers
render) and the client-side mod-version gating (the pick_up skew class)."""

from __future__ import annotations

import json

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge, ModError
from factorio_mcp.game import Config, parse_version

LINE = "ALERTS: no-power 3 (+3 since your last call)"


class FakeRcon:
    def __init__(self, *replies):
        self.replies = list(replies)
        self.commands = []

    async def exec(self, cmd):
        self.commands.append(cmd)
        if not self.replies:
            raise AssertionError("unexpected RCON command: " + cmd)
        return self.replies.pop(0)

    def close(self):
        pass


def env(data=None, error=None, alerts=None):
    e = {"ok": error is None}
    if error is not None:
        e["error"] = error
    else:
        e["data"] = data if data is not None else {}
    if alerts:
        e["alerts"] = alerts
    return json.dumps(e)


# ------------------------------------------------------------------- bridge

async def test_alert_line_collected_and_drained():
    b = Bridge(FakeRcon(env(data={"a": 1}, alerts=LINE)), "agent")
    assert await b.call("get_state", {}) == {"a": 1}
    assert b.drain_alerts() == [LINE]
    assert b.drain_alerts() == []


async def test_no_alerts_no_noise():
    b = Bridge(FakeRcon(env(data={})), "agent")
    await b.call("get_state", {})
    assert b.drain_alerts() == []


async def test_alert_line_collected_on_error_envelopes():
    line = "ALERTS: no-fuel 2 (+2 since your last call)"
    b = Bridge(FakeRcon(env(error="boom", alerts=line)), "agent")
    with pytest.raises(ModError, match="boom"):
        await b.call("mine", {})
    assert b.drain_alerts() == [line]


async def test_alert_line_survives_chunking():
    line = "ALERTS: no-power 9 (+9 since your last call)"
    full = env(data={"big": "x" * 4000}, alerts=line)
    first = json.dumps({"ok": True, "chunked": True, "id": 7, "parts": 2, "data": full[:3400]})
    second = json.dumps({"ok": True, "data": {"data": full[3400:]}})  # get_chunk returns {data: part}
    b = Bridge(FakeRcon(first, second), "agent")
    r = await b.call("scan_area", {})
    assert r["big"] == "x" * 4000
    assert b.drain_alerts() == [line]


async def test_unscoped_methods_collect_nothing():
    b = Bridge(FakeRcon(env(alerts=LINE)), "agent")
    await b.call("ping")
    assert b.drain_alerts() == []


# ------------------------------------------------------------- tool wrappers

class FakeApp:
    def __init__(self):
        self.registry = {}

    def tool(self, name=None, description=None):
        def deco(fn):
            self.registry[name] = fn
            return fn

        return deco


class FakeGame:
    def __init__(self, bridge, inbox=True):
        self.cfg = Config(inbox=inbox)
        self._bridge = bridge

    def take_notice(self):
        return ""

    async def bridge(self):
        return self._bridge

    async def call(self, method, params=None):
        return await self._bridge.call(method, params)

    def drain_alerts(self):
        return self._bridge.drain_alerts()

    def new_queue(self):
        pass


def registered(bridge, inbox=True):
    app, game = FakeApp(), FakeGame(bridge, inbox=inbox)
    T.register(app, game)
    return app


async def test_inbox_tool_gets_alerts_line():
    rcon = FakeRcon(
        env(data={"status": "building"}, alerts=LINE),   # set_status
        env(data={"messages": [], "last_id": 4}),        # inbox: read_chat
        env(data={"events": []}),                        # inbox: read_events
    )
    out = await registered(Bridge(rcon, "agent")).registry["set_status"]("building")
    assert out.startswith("Status: building")
    assert out.endswith("\n\n" + LINE)


async def test_no_inbox_tool_still_gets_alerts():
    rcon = FakeRcon(env(data={"messages": [], "last_id": 9}, alerts=LINE))
    out = await registered(Bridge(rcon, "agent")).registry["read_chat"]()
    assert out.startswith("No new chat")
    assert out.endswith("\n\n" + LINE)


async def test_alerts_independent_of_the_inbox_flag():
    rcon = FakeRcon(env(data={"cleared": True}, alerts=LINE))
    out = await registered(Bridge(rcon, "agent"), inbox=False).registry["set_status"]("")
    assert out == "Status cleared.\n\n" + LINE


async def test_tool_error_carries_alerts():
    rcon = FakeRcon(env(error="kaput", alerts=LINE))
    with pytest.raises(ToolError) as ei:
        await registered(Bridge(rcon, "agent")).registry["set_status"]("x")
    assert LINE in str(ei.value)


# ------------------------------------------------------------------- gating

def test_parse_version():
    assert parse_version("0.2.19") == (0, 2, 19)
    assert parse_version("1.2.3-dev") == (1, 2, 3)
    assert parse_version("nope") is None
    assert parse_version("2.0") is None
    assert parse_version(None) is None
    assert parse_version(7) is None


def test_gated_tools():
    names = ["pick_up", "walk_to", "scan_area"]
    assert T.gated_tools(names, (0, 2, 17)) == ["pick_up"]
    assert T.gated_tools(names, (0, 2, 18)) == []
    assert T.gated_tools(names, (0, 2, 19)) == []
    assert T.gated_tools(names, None) == []
    assert T.gated_tools(["anything"], None) == []


class FakeVersionGame:
    def __init__(self, v):
        self.mod_version = v

    async def probe_mod_version(self):
        return self.mod_version


async def test_call_tool_gate_blocks_too_new_tool():
    from factorio_mcp.server import StrictMCPServer

    app = StrictMCPServer(name="t", version="0", game=FakeVersionGame((0, 2, 17)))
    with pytest.raises(ToolError, match=r"pick_up needs mod 0\.2\.18\+.*runs factorio-mcp 0\.2\.17"):
        await app.call_tool("pick_up", {})


async def test_call_tool_gate_passes_when_mod_is_new_enough():
    from factorio_mcp.server import StrictMCPServer

    app = StrictMCPServer(name="t", version="0", game=FakeVersionGame((0, 2, 18)))
    with pytest.raises(Exception) as ei:  # not registered on this bare server
        await app.call_tool("pick_up", {})
    assert "needs mod" not in str(ei.value)


async def test_list_tools_filters_gated():
    from factorio_mcp.server import StrictMCPServer

    app = StrictMCPServer(name="t", version="0", game=FakeVersionGame((0, 2, 17)))

    @app.tool(name="pick_up", description="d")
    async def pick_up(): ...

    @app.tool(name="walk_to", description="d")
    async def walk_to(): ...

    names = [t.name for t in await app.list_tools()]
    assert "pick_up" not in names
    assert "walk_to" in names


async def test_list_tools_advertises_all_when_version_unknown():
    from factorio_mcp.server import StrictMCPServer

    app = StrictMCPServer(name="t", version="0", game=FakeVersionGame(None))

    @app.tool(name="pick_up", description="d")
    async def pick_up(): ...

    names = [t.name for t in await app.list_tools()]
    assert "pick_up" in names  # no information -> no gating (status quo)


# ------------------------------------------------------- one line per reply (#7)
# A long wait polls the game every half second; each poll could bring its own
# ALERTS digest, and the reply outgrew the client's token limit. The digests
# of one tool call are folded into one line: final counts, net change.

from factorio_mcp.format import summarize_alerts  # noqa: E402


def test_summary_single_line_passes_through():
    assert summarize_alerts([LINE]) == [LINE]
    assert summarize_alerts([]) == []


def test_summary_folds_final_counts_and_net_change():
    lines = [
        "ALERTS: no-power 38 (+38 since your last call), no-fuel 3 (+1), waiting-for-space-in-destination 400",
        "ALERTS: no-fuel 1 (-2 since your last call), full-output 5 (+5), waiting-for-space-in-destination 410",
        "ALERTS: no-power 0 (-38 since your last call)",
        "ALERTS: full-output 7 (+2 since your last call), no-fuel 2 (+1), waiting-for-space-in-destination 415",
    ]
    out = summarize_alerts(lines)
    assert len(out) == 1
    line = out[0]
    assert line.startswith("ALERTS (4 reports during this call, net of what was reported; last reported counts): ")
    # no-power came and went (net 0): left out; largest mover first
    assert "no-power" not in line
    assert "full-output 7 (+7 since your last call)" in line
    assert "no-fuel" not in line  # 2 - 1 ... net +1 -2 +1 = 0
    assert line.endswith("waiting-for-space-in-destination 415")


def test_summary_orders_by_size_and_caps_items():
    lines = [f"ALERTS: c{i}-x {i} (+{i} since your last call)" for i in range(1, 9)]
    lines.append("ALERTS: c1-x 3 (+2 since your last call)")
    line = summarize_alerts(lines)[0]
    assert line.startswith("ALERTS (9 reports during this call, net of what was reported; last reported counts): c8-x 8 (+8 since your last call), c7-x 7 (+7), ")
    assert line.count("(+") == 5 and line.endswith("+3 more")
    assert "c1-x" not in line  # net +3 is below the five largest movers


def test_summary_all_back_to_start():
    lines = ["ALERTS: no-power 4 (+4 since your last call)", "ALERTS: no-power 0 (-4 since your last call)"]
    assert summarize_alerts(lines) == ["ALERTS (2 reports during this call, net of what was reported; last reported counts): the reported changes net to zero (changes below the report threshold are not shown)"]


def test_summary_notes_cut_digests():
    lines = ["ALERTS: a-b 1 (+1 since your last call), +2 more", "ALERTS: a-b 2 (+1 since your last call)"]
    assert summarize_alerts(lines) == [
        "ALERTS (2 reports during this call, net of what was reported; last reported counts): a-b 2 (+2 since your last call), smaller changes not itemized"]


def test_summary_hidden_middle_change_keeps_true_net():
    # no-power 0 -> 1 -> 2 -> 1, the middle step hidden by '+N more':
    # summing the shown deltas would give 0; the boundary counts give +1.
    lines = [
        "ALERTS: no-power 1 (+1 since your last call)",
        "ALERTS: a-b 50 (+50 since your last call), +1 more",
        "ALERTS: no-power 1 (-1 since your last call)",
    ]
    line = summarize_alerts(lines)[0]
    assert "no-power 1 (≈+1)" in line
    assert "back where they were" not in line


def test_summary_threshold_hidden_step_not_called_a_return():
    # threshold 5: 0 -> 5 -> 8 (hidden, +3) -> 3; shown deltas +5 and -5
    lines = ["ALERTS: no-power 5 (+5 since your last call)", "ALERTS: no-power 3 (-5 since your last call)"]
    line = summarize_alerts(lines)[0]
    assert "no-power 3 (≈+3 since your last call)" in line
    assert "back where they were" not in line
    assert "report threshold" in line


def test_summary_cancelled_but_cut_is_not_claimed_exact():
    lines = ["ALERTS: a-b 4 (+4 since your last call), +3 more", "ALERTS: a-b 0 (-4 since your last call)"]
    line = summarize_alerts(lines)[0]
    assert "net to zero" in line and "back where" not in line


def test_summary_boundary_change_never_claimed_as_return():
    # threshold 5: 0 -> 5 -> 0 -> 3; the last +3 produces no digest
    lines = ["ALERTS: no-power 5 (+5 since your last call)", "ALERTS: no-power 0 (-5 since your last call)"]
    line = summarize_alerts(lines)[0]
    assert "back where" not in line
    assert "below the report threshold are not shown" in line
    assert "last reported counts" in line


def test_summary_unknown_format_falls_back_to_last_line():
    lines = [LINE, "ALERTS: something new and strange"]
    assert summarize_alerts(lines) == ["ALERTS: something new and strange"]


async def test_long_job_wait_gets_one_alerts_line():
    polls = 40
    replies = []
    for i in range(polls):
        st = "done" if i == polls - 1 else "running"
        d = 1 if i % 2 == 0 else -1
        n = 10 + (1 if i % 2 == 0 else 0)
        replies.append(env(data={"type": "walk_to", "status": st, "detail": "arrived"},
                           alerts=f"ALERTS: no-power {n} ({d:+d} since your last call), full-output {i + 1} (+1)"))
    replies += [env(data={"messages": [], "last_id": 1}), env(data={"events": []})]
    rcon = FakeRcon(*replies)

    bridge = Bridge(rcon, "agent")
    real_job = bridge.job

    async def no_sleep_wait(job_id, timeout_s, poll_s=0.5):
        res = await real_job(job_id)
        while not res.finished:
            res = await real_job(job_id)
        return res

    bridge.wait_job = no_sleep_wait
    out = await registered(bridge).registry["job_wait"](job_id=7, timeout_s=600)
    assert out.count("ALERTS") == 1, out
    assert f"ALERTS ({polls} reports during this call, net of what was reported; last reported counts): full-output {polls} (+{polls} since your last call)" in out
    assert "no-power" not in out  # flapped +1/-1 and ended where it started
