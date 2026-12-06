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


HDR = "ALERTS ({n} reports during this call; last reported count and net change over the reported window): "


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
    assert line.startswith(HDR.format(n=4))
    assert "no-power" not in line and "no-fuel" not in line  # net 0
    assert "full-output 7 (+7)" in line
    assert "since your last call" not in line  # the window is the reported one, not the call
    assert line.endswith("waiting-for-space-in-destination 415")


def test_summary_orders_by_size_and_caps_items():
    lines = [f"ALERTS: c{i}-x {i} (+{i} since your last call)" for i in range(1, 9)]
    lines.append("ALERTS: c1-x 3 (+2 since your last call)")
    line = summarize_alerts(lines)[0]
    assert line.startswith(HDR.format(n=9) + "c8-x 8 (+8), c7-x 7 (+7), ")
    assert line.count("(+") == 5 and line.endswith("+3 more")
    assert "c1-x" not in line


def test_summary_all_back_to_start():
    lines = ["ALERTS: no-power 4 (+4 since your last call)", "ALERTS: no-power 0 (-4 since your last call)"]
    line = summarize_alerts(lines)[0]
    assert "last count matches its count before its first report" in line
    assert "below the report threshold are not shown" in line
    assert "back where" not in line and "net to zero" not in line


def test_summary_notes_cut_digests():
    lines = ["ALERTS: a-b 1 (+1 since your last call), +2 more", "ALERTS: a-b 2 (+1 since your last call)"]
    line = summarize_alerts(lines)[0]
    assert "a-b 2 (+2)" in line and "were cut ('+N more')" in line


def test_summary_hidden_middle_change_keeps_true_net():
    # no-power 0 -> 1 -> 2 -> 1, the middle step hidden by '+N more'
    lines = [
        "ALERTS: no-power 1 (+1 since your last call)",
        "ALERTS: a-b 50 (+50 since your last call), +1 more",
        "ALERTS: no-power 1 (-1 since your last call)",
    ]
    line = summarize_alerts(lines)[0]
    assert "no-power 1 (≈+1)" in line
    assert "back where" not in line


def test_summary_threshold_hidden_step_marked():
    # threshold 5: 0 -> 5 -> 8 (hidden) -> 3
    lines = ["ALERTS: no-power 5 (+5 since your last call)", "ALERTS: no-power 3 (-5 since your last call)"]
    line = summarize_alerts(lines)[0]
    assert "no-power 3 (≈+3)" in line and "not itemized" in line


def test_summary_cut_notice_survives_zero_net():
    # visible changes cancel while a capped warning may persist
    lines = ["ALERTS: a-b 4 (+4 since your last call), +3 more", "ALERTS: a-b 0 (-4 since your last call)"]
    line = summarize_alerts(lines)[0]
    assert "last count matches" in line
    assert "were cut ('+N more'); other warnings may have changed" in line


def test_summary_boundary_change_never_claimed_as_return():
    # threshold 5: 0 -> 5 -> 0 -> 3; the last +3 produces no digest
    lines = ["ALERTS: no-power 5 (+5 since your last call)", "ALERTS: no-power 0 (-5 since your last call)"]
    line = summarize_alerts(lines)[0]
    assert "back where" not in line and "below the report threshold are not shown" in line


def test_summary_no_whole_call_window_claim():
    # threshold 3: 10, 12, 15, 18, 20 -> only +3 (at 15) and +3 (at 18) are reported
    lines = ["ALERTS: no-power 15 (+3 since your last call)", "ALERTS: no-power 18 (+3 since your last call)"]
    line = summarize_alerts(lines)[0]
    assert "no-power 18 (+6)" in line and "since your last call" not in line
    assert "over the reported window" in line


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
    assert HDR.format(n=polls) + f"full-output {polls} (+{polls})" in out
    assert "no-power" not in out  # flapped +1/-1 and ended where it started


# ------------------------------------------------------- power early warning (#13)
# The mod puts "POWER <signal>: <detail>" / "POWER <signal> cleared" parts in
# front of the counts when a power warning is raised or cleared. Folding keeps
# each signal's latest state, in front.

def test_summary_keeps_power_parts_first_latest_state():
    lines = [
        "ALERTS: POWER fuel-low: 4 of 9 boilers down to their last fuel item, no-power 3 (+3 since your last call)",
        "ALERTS: POWER near-capacity: steam-engine deliver 8.4 MW of 9.0 MW (93%) over the last minute",
        "ALERTS: POWER near-capacity cleared, no-power 5 (+2 since your last call)",
    ]
    line = summarize_alerts(lines)[0]
    assert line.startswith(HDR.format(n=3) + "POWER fuel-low: 4 of 9 boilers down to their last fuel item, "
                           "POWER near-capacity cleared, no-power 5 (+5)")


def test_summary_power_only_lines_fold():
    lines = ["ALERTS: POWER fuel-balance: coal 100 mined vs 200 used in 10 min (-10/min)",
             "ALERTS: POWER fuel-balance cleared"]
    line = summarize_alerts(lines)[0]
    assert line == HDR.format(n=2) + "POWER fuel-balance cleared"


def test_state_shows_active_power_warnings():
    from factorio_mcp.format import state
    text = state({"power_warnings": [
        {"signal": "death-spiral", "detail": "2 electric drills of 14 on coal short of power"},
        {"signal": "fuel-low", "detail": "4 of 9 boilers down to their last fuel item"},
    ]})
    assert ("Power warnings: death-spiral (2 electric drills of 14 on coal short of power); "
            "fuel-low (4 of 9 boilers down to their last fuel item).") in text
