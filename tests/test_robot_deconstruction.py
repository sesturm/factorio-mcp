"""Offline tests for robot demolition (mod 0.3.3, WERKZEUG-TODO #28):
deconstruct mode="robots" marks targets for construction robots instead of
queueing a hand job, and cancel_deconstruction takes the marks back."""

from __future__ import annotations

import json

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_research_tools import FakeApp, FakeGame, FakeRcon, env, registered


def params_of(cmd: str) -> dict:
    """The JSON params the bridge sent in one RCON command."""
    start = cmd.index("{\\\"") if "{\\\"" in cmd else cmd.index("{")
    raw = cmd[start:cmd.rindex("}") + 1]
    return json.loads(raw.replace('\\"', '"'))


ORDER = {
    "marked": 3, "already": 1, "by_name": {"small-electric-pole": 2, "assembling-machine-1": 1},
    "kept": ["small-electric-pole at (14.0, 0.0): 1 building(s) would lose power (e.g. assembling-machine-1 at (16.0, 3.0))"],
    "missed": [], "refused": [], "unexplored": 2, "truncated": 0,
    "outside_count": 2, "outside": ["small-electric-pole at (7.0, 0.0)", "assembling-machine-1 at (7.0, 2.0)"],
    "construction_robots": 10, "available_robots": 7,
}


async def test_robots_mode_marks_instead_of_queueing_a_job():
    rcon = FakeRcon(env(data=ORDER))
    out = await registered(Bridge(rcon, "agent"), inbox=False).registry["deconstruct"](7, 0, area_radius=8, mode="robots")
    cmd = rcon.commands[0]
    assert "order_deconstruction" in cmd and "enqueue" not in cmd
    p = params_of(cmd)
    assert p["area"] == {"center": {"x": 7, "y": 0}, "radius": 8}
    assert "allow_power_cut" not in p and "include_natural" not in p
    assert "Marked 3 for robot deconstruction (2 x small-electric-pole, 1 x assembling-machine-1); 1 already marked." in out
    assert "Kept 1 pole(s) that carry power" in out and "allow_power_cut=true" in out
    assert "Outside every construction robot area (2, robots won't come):" in out
    assert "small-electric-pole at (7.0, 0.0)" in out
    assert "10 construction robot(s) in the covering network(s), 7 idle" in out
    assert "2 skipped on unexplored ground" in out


async def test_robots_mode_single_point_and_extra_points_and_flags():
    rcon = FakeRcon(env(data=dict(ORDER, kept=[], outside_count=0, outside=[], unexplored=0, already=0)))
    out = await registered(Bridge(rcon, "agent"), inbox=False).registry["deconstruct"](
        1, 2, mode="robots", points=[T.Point(x=3, y=4)], allow_power_cut=True, include_natural=True)
    p = params_of(rcon.commands[0])
    assert p["targets"] == [{"x": 1, "y": 2}, {"x": 3, "y": 4}] and "area" not in p
    assert p["allow_power_cut"] is True and p["include_natural"] is True
    assert "Outside" not in out and "Kept" not in out


async def test_hand_mode_unchanged_and_limits():
    reg = registered(Bridge(FakeRcon(), "agent"), inbox=False).registry
    with pytest.raises(ToolError, match="mode=\"robots\""):
        await reg["deconstruct"](0, 0, area_radius=20)
    with pytest.raises(ToolError, match="mode=\"robots\""):
        await reg["deconstruct"](0, 0, points=[T.Point(x=1, y=1)])
    with pytest.raises(ToolError, match="mode=\"robots\""):
        await reg["deconstruct"](0, 0, include_natural=True)


async def test_robots_mode_against_an_old_mod_says_so():
    class OldGame(FakeGame):
        mod_version = (0, 3, 2)

    a, g = FakeApp(), OldGame(Bridge(FakeRcon(), "agent"), inbox=False)
    T.register(a, g)
    with pytest.raises(ToolError, match="0.3.3"):
        await a.registry["deconstruct"](0, 0, mode="robots")


async def test_cancel_deconstruction_renders():
    rcon = FakeRcon(env(data={"cancelled": 4, "by_name": {"transport-belt": 3, "tree-01": 1},
                              "missed": ["(9.0, 9.0): nothing of ours to unmark there"], "unexplored": 0, "truncated": 0}))
    out = await registered(Bridge(rcon, "agent"), inbox=False).registry["cancel_deconstruction"](
        5, 5, area_radius=6, include_natural=True)
    cmd = rcon.commands[0]
    assert "cancel_deconstruction" in cmd
    p = params_of(cmd)
    assert p["area"]["radius"] == 6 and p["include_natural"] is True
    assert out.startswith("Unmarked 4 (3 x transport-belt, 1 x tree-01).")
    assert "Not found: (9.0, 9.0): nothing of ours to unmark there" in out


def test_cancel_deconstruction_is_gated_to_0_3_3():
    assert T.gated_tools(["cancel_deconstruction", "deconstruct"], (0, 3, 2)) == ["cancel_deconstruction"]
    assert T.gated_tools(["cancel_deconstruction"], (0, 3, 3)) == []
