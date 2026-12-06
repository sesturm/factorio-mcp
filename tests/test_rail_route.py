"""Offline tests for route_rail (mod 0.3.4): rail lines with 90° curves along
waypoints — dry run report, hand build as build_plan jobs, ghost mode."""

from __future__ import annotations

import json

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_research_tools import FakeApp, FakeGame, FakeRcon, env


class QueueGame(FakeGame):
    queue = None


def reg(rcon):
    app = FakeApp()
    T.register(app, QueueGame(Bridge(rcon, "agent"), inbox=False))
    return app.registry


def params_of(cmd: str) -> dict:
    start = cmd.index("{\\\"") if "{\\\"" in cmd else cmd.index("{")
    raw = cmd[start:cmd.rindex("}") + 1]
    return json.loads(raw.replace('\\"', '"'))


def piece(entity, x, y, d, status="free", kind="straight", **kw):
    item = "train-stop" if entity == "train-stop" else "rail"
    count = 3 if entity.startswith("curved") else 1
    return dict(entity=entity, item=item, count=count, x=x, y=y, direction=d, kind=kind, status=status, **kw)


def plan(placements, **kw):
    counts: dict[str, int] = {}
    for p in placements:
        counts[p["entity"]] = counts.get(p["entity"], 0) + 1
    r = {
        "mode": "plan", "placements": placements, "counts": counts, "bill": {"rail": 50}, "missing": {"rail": 40},
        "unavailable": [], "trees": [{"name": "tree-01", "x": 30.3, "y": 1.2}], "blocked": [],
        "already_built": 0, "already_ghosts": 0, "to_fell_pieces": 1,
        "corners": [{"x": 61, "y": 1, "from": "east", "to": "south", "turn": "right"}],
        "legs": [{"from": {"x": 1, "y": 1}, "to": {"x": 61, "y": 1}, "heading": "east"},
                 {"from": {"x": 61, "y": 1}, "to": {"x": 61, "y": 41}, "heading": "south"}],
        "start_heading": "east", "end_heading": "south",
    }
    r.update(kw)
    return r


PIECES = (
    [piece("straight-rail", 1 + 2 * i, 1, 4, status="fell" if i == 14 else "free", leg=1) for i in range(24)]
    + [piece("curved-rail-a", 50, 1, 4, kind="curve", corner=1), piece("curved-rail-b", 55, 3, 4, kind="curve", corner=1),
       piece("curved-rail-b", 59, 7, 14, kind="curve", corner=1), piece("curved-rail-a", 61, 12, 14, kind="curve", corner=1)]
    + [piece("straight-rail", 61, 15 + 2 * i, 0) for i in range(14)]
)
WP = [T.Point(x=1, y=1), T.Point(x=61, y=1), T.Point(x=61, y=41)]


async def test_dry_run_lists_counts_by_type_obstacles_and_builds_nothing():
    rcon = FakeRcon(env(data=plan(PIECES)))
    out = await reg(rcon)["route_rail"](WP, dry_run=True)
    assert len(rcon.commands) == 1
    p = params_of(rcon.commands[0])
    assert "route_rail" in rcon.commands[0] and p["mode"] == "plan"
    assert p["waypoints"] == [{"x": 1, "y": 1}, {"x": 61, "y": 1}, {"x": 61, "y": 41}]
    assert "42 pieces: 38 x straight-rail, 2 x curved-rail-a, 2 x curved-rail-b" in out
    assert "24 x straight-rail east (1, 1)–(47, 1)" in out
    assert "corner (61, 1): right turn east -> south" in out
    assert "curved-rail-a (50, 1) dir 4" in out
    assert "Bill: rail x50" in out and "Missing from your inventory: rail x40" in out
    assert "1 tree(s)/rock(s) to fell" in out and "tree-01 (30.3, 1.2)" in out
    assert "Dry run: nothing was built" in out


async def test_blocked_line_is_reported_and_not_built():
    data = plan(PIECES, blocked=["straight-rail at (49, 1): blocked by stone-furnace at (50.0, 1.0)"])
    rcon = FakeRcon(env(data=data))
    out = await reg(rcon)["route_rail"](WP, dry_run=True)
    assert "Blocked (1):" in out and "stone-furnace" in out
    rcon = FakeRcon(env(data=data))
    with pytest.raises(ToolError, match="Not building"):
        await reg(rcon)["route_rail"](WP)
    assert len(rcon.commands) == 1  # only the plan, nothing queued


async def test_hand_build_queues_build_plan_jobs_with_entities():
    pieces = PIECES + [piece("straight-rail", 61, 43, 0, status="built")] \
        + [piece("straight-rail", 61, 45 + 2 * i, 0) for i in range(80)]
    rcon = FakeRcon(env(data=plan(pieces)), env(data={"task_id": 7}), env(data={"task_id": 8}))
    out = await reg(rcon)["route_rail"](WP, wait_s=0)
    assert len(rcon.commands) == 3
    t1 = params_of(rcon.commands[1])["task"]
    t2 = params_of(rcon.commands[2])["task"]
    assert t1["type"] == "build_plan" and t1["stop_on_error"] is True and t1["auto_craft"] is True
    steps = t1["steps"] + t2["steps"]
    assert len(t1["steps"]) == 100 and len(steps) == 42 + 80  # the built piece is skipped
    curve = next(s for s in steps if s["entity"] == "curved-rail-b")
    assert curve == {"item": "rail", "entity": "curved-rail-b", "position": {"x": 55, "y": 3}, "direction": 4}
    assert "Building as jobs #7–#8 (2 job(s))" in out


async def test_ghost_mode_reports_robot_coverage():
    data = plan(PIECES, mode="ghosts", placed=42, failed=[], trees_marked=1, covered=40, uncovered=2,
                construction_robots=12, available_robots=9)
    rcon = FakeRcon(env(data=data))
    out = await reg(rcon)["route_rail"](WP, mode="ghosts", train_stop="end")
    p = params_of(rcon.commands[0])
    assert p["mode"] == "ghosts" and p["train_stop"] == "end"
    assert "Placed 42 ghost(s)" in out and "1 tree(s)/rock(s) marked for removal" in out
    assert "40 inside a logistic network, 2 outside" in out


async def test_ghost_mode_refusal_is_an_error():
    data = plan(PIECES, mode="ghosts", placed=0, refused="the line is blocked; nothing was placed",
                blocked=["curved-rail-a at (50, 1): unexplored ground"])
    with pytest.raises(ToolError, match="nothing was placed"):
        await reg(FakeRcon(env(data=data)))["route_rail"](WP, mode="ghosts")


async def test_unavailable_items_refuse_the_hand_build():
    data = plan(PIECES, unavailable=["rail"])
    with pytest.raises(ToolError, match="neither carry nor can craft"):
        await reg(FakeRcon(env(data=data)))["route_rail"](WP)


def test_route_rail_is_gated_to_0_3_4():
    assert T.gated_tools(["route_rail"], (0, 3, 3)) == ["route_rail"]
    assert T.gated_tools(["route_rail"], (0, 3, 4)) == []
