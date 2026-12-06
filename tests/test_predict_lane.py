"""Offline tests for predict_lane (mod 0.3.7): the tool sends the position and
planned steps (inserter directions resolved from drop_to), renders the mod's
answer, and build_plan's dry run lists the lanes."""

from __future__ import annotations

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.tools import BuildStep, Point
from test_query_tools import reg, sent
from test_research_tools import FakeRcon, env

ANSWER = {
    "position": {"x": 100.5, "y": 100.5},
    "results": [
        {"kind": "transport-belt", "how": "straight", "feeds_here": False,
         "text": "the transport-belt at (100.5, 100.5) moving east runs straight into ..."},
        {"kind": "inserter", "lane": "right", "feeds_here": True,
         "text": "burner-inserter at (100.5, 99.5) drops onto the transport-belt at (100.5, 100.5) moving east: "
                 "right lane (south side) — the far lane"},
    ],
    "notes": [],
}


def test_predict_lane_is_gated_to_mod_037():
    assert T.TOOL_MIN_MOD["predict_lane"] == (0, 3, 7)
    assert T.gated_tools(["predict_lane"], (0, 3, 6)) == ["predict_lane"]
    assert T.gated_tools(["predict_lane"], (0, 3, 7)) == []


async def test_predict_lane_at_a_belt_lists_hand_over_and_feeders():
    rcon = FakeRcon(env(data=ANSWER))
    out = await reg(rcon)["predict_lane"](100.5, 100.5)
    assert sent(rcon) == ("predict_lane", {"position": {"x": 100.5, "y": 100.5}})
    assert out.startswith("Lanes at (100.5, 100.5):")
    head, fed = out.split("What fills this belt tile:")
    assert "runs straight into" in head
    assert "right lane (south side) — the far lane" in fed


async def test_predict_lane_sends_planned_steps_with_resolved_directions():
    rcon = FakeRcon(env(data={"results": [], "notes": [], "planned": 2}))
    steps = [BuildStep(item="transport-belt", x=0.5, y=0.5, direction=4),
             BuildStep(item="burner-inserter", x=0.5, y=-0.5, drop_to=Point(x=0.5, y=0.5))]
    out = await reg(rcon)["predict_lane"](planned=steps)
    method, p = sent(rcon)
    assert method == "predict_lane" and "position" not in p
    assert p["planned"][0] == {"item": "transport-belt", "position": {"x": 0.5, "y": 0.5}, "direction": 4,
                               "underground_type": None}
    assert p["planned"][1]["direction"] == 0  # drops south -> picks up from the north
    assert "Lanes for 2 planned step(s)" in out and "nothing planned drops onto" in out


async def test_predict_lane_needs_a_position_or_a_plan():
    with pytest.raises(ToolError, match="give x and y"):
        await reg(FakeRcon())["predict_lane"]()


PROTOS = {"transport-belt": {"entity": {"type": "transport-belt", "tile_width": 1, "tile_height": 1}},
          "burner-inserter": {"entity": {"type": "inserter", "tile_width": 1, "tile_height": 1,
                                         "inserter_pickup_offset": {"x": 0, "y": -1},
                                         "inserter_drop_offset": {"x": 0, "y": 1.2}}}}
LANE_TEXT = ("planned burner-inserter at (0.5, -0.5) drops onto the planned transport-belt at (0.5, 0.5) moving "
             "east: right lane (south side) — the far lane")


def dry_run_replies(lanes_reply: str) -> list[str]:
    return [env(data={"inventory": {"transport-belt": 5, "burner-inserter": 1}}),
            env(data=PROTOS),
            env(data={"results": [{"can_place": True}, {"can_place": True}]}),
            env(data={"belts": [], "drills": [], "at": ["nothing", "nothing"]}),
            lanes_reply]


async def test_build_plan_dry_run_lists_the_lanes():
    rcon = FakeRcon(*dry_run_replies(env(data={"results": [{"kind": "inserter", "text": LANE_TEXT}], "notes": []})))
    steps = [BuildStep(item="transport-belt", x=0.5, y=0.5, direction=4),
             BuildStep(item="burner-inserter", x=0.5, y=-0.5, drop_to=Point(x=0.5, y=0.5))]
    out = await reg(rcon)["build_plan"](steps, dry_run=True)
    assert sent(rcon)[0] == "predict_lane"
    assert "Lanes (which belt lane each inserter, drill and side-load fills):\n  " + LANE_TEXT in out


async def test_build_plan_dry_run_without_lane_support_still_answers():
    rcon = FakeRcon(*dry_run_replies(env(error="unknown method predict_lane")))
    steps = [BuildStep(item="transport-belt", x=0.5, y=0.5, direction=4),
             BuildStep(item="burner-inserter", x=0.5, y=-0.5, drop_to=Point(x=0.5, y=0.5))]
    out = await reg(rcon)["build_plan"](steps, dry_run=True)
    assert "Dry run of 2 step(s)" in out and "Lanes" not in out


async def test_predict_lane_says_how_many_answers_were_left_out():
    rcon = FakeRcon(env(data={"results": [{"kind": "inserter", "text": LANE_TEXT}], "notes": [], "planned": 70,
                              "omitted": 12}))
    out = await reg(rcon)["predict_lane"](planned=[BuildStep(item="transport-belt", x=0.5, y=0.5, direction=4)])
    assert LANE_TEXT in out and "12 more answer(s) left out" in out


async def test_build_plan_dry_run_says_how_many_lanes_were_left_out():
    rcon = FakeRcon(*dry_run_replies(env(data={"results": [{"kind": "inserter", "text": LANE_TEXT}], "notes": [],
                                               "omitted": 3})))
    steps = [BuildStep(item="transport-belt", x=0.5, y=0.5, direction=4),
             BuildStep(item="burner-inserter", x=0.5, y=-0.5, drop_to=Point(x=0.5, y=0.5))]
    out = await reg(rcon)["build_plan"](steps, dry_run=True)
    assert LANE_TEXT + "\n  3 more answer(s) left out" in out
