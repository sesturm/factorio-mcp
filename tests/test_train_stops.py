"""Offline tests for train stops, schedules and signals (#9, mod 0.3.7):
set_train_stop (name, train limit, priority), set_train_schedule wait
conditions (full/empty, time, inactivity, counts, AND/OR) and
place_rail_signal (plan, then a build_plan job)."""

from __future__ import annotations

import json

import pytest
from mcp.server.mcpserver.exceptions import ToolError
from pydantic import ValidationError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_query_tools import sent
from test_research_tools import FakeApp, FakeGame, FakeRcon, env


class QueueGame(FakeGame):
    queue = None
    mod_version = None


def reg(rcon, mod_version=None):
    app = FakeApp()
    g = QueueGame(Bridge(rcon, "agent"), inbox=False)
    g.mod_version = mod_version
    T.register(app, g)
    return app.registry


def task_of(rcon) -> dict:
    method, p = sent(rcon)
    assert method == "enqueue"
    return p["task"]


def test_new_tools_are_gated_to_mod_037():
    assert T.TOOL_MIN_MOD["set_train_stop"] == (0, 3, 7)
    assert T.TOOL_MIN_MOD["place_rail_signal"] == (0, 3, 7)
    assert "set_train_schedule" not in T.TOOL_MIN_MOD  # the wait shorthand works on older mods


# ------------------------------------------------------------ set_train_stop

async def test_set_train_stop_by_position():
    rcon = FakeRcon(env(data={"task_id": 4}))
    out = await reg(rcon)["set_train_stop"](x=-37, y=-159, name="Stein West", trains_limit=1)
    assert task_of(rcon) == {"type": "set_train_stop", "target": {"x": -37, "y": -159}, "name": "Stein West",
                             "trains_limit": 1}
    assert "queued" in out


async def test_set_train_stop_by_current_name_limit_off_and_priority():
    rcon = FakeRcon(env(data={"task_id": 4}))
    await reg(rcon)["set_train_stop"](stop="Brentwood", name="Stein Ost", trains_limit="off", priority=80,
                                      update_schedules=True)
    assert task_of(rcon) == {"type": "set_train_stop", "stop": "Brentwood", "name": "Stein Ost",
                             "trains_limit": "off", "priority": 80, "update_schedules": True}


async def test_set_train_stop_needs_something_to_set_and_a_stop():
    with pytest.raises(ToolError, match="name, trains_limit and/or priority"):
        await reg(FakeRcon())["set_train_stop"](x=1, y=1)
    with pytest.raises(ToolError, match="x, y or stop"):
        await reg(FakeRcon())["set_train_stop"](name="A")
    with pytest.raises(ToolError, match="not both"):
        await reg(FakeRcon())["set_train_stop"](x=1, y=1, stop="A", name="B")


# -------------------------------------------------------- set_train_schedule

def test_wait_condition_model_validates():
    T.WaitCondition(type="inactivity", seconds=10)
    T.WaitCondition(type="item_count", item="stone", compare=">=", count=4000, join="and")
    with pytest.raises(ValidationError):
        T.WaitCondition(type="bogus")
    with pytest.raises(ValidationError, match="seconds"):
        T.WaitCondition(type="inactivity")
    with pytest.raises(ValidationError, match="item"):
        T.WaitCondition(type="item_count", count=5)
    with pytest.raises(ValidationError, match="count"):
        T.WaitCondition(type="fluid_count", item="water")
    with pytest.raises(ValidationError, match="either wait or conditions"):
        T.TrainStop(station="A", wait="full", conditions=[T.WaitCondition(type="empty")])


async def test_schedule_with_combined_conditions_reports_each_stop():
    rcon = FakeRcon(env(data={"train_id": 15, "stops": 2, "running": True, "fueled": True,
                              "schedule": ["Stein Ost: cargo full", "Stein West: cargo empty OR 10 s inactivity"]}))
    stops = [T.TrainStop(station="Stein Ost", conditions=[T.WaitCondition(type="full")]),
             T.TrainStop(station="Stein West", conditions=[T.WaitCondition(type="empty"),
                                                           T.WaitCondition(type="inactivity", seconds=10, join="or")])]
    out = await reg(rcon, (0, 3, 7))["set_train_schedule"](train_id=15, stops=stops)
    method, p = sent(rcon)
    assert method == "set_train_schedule"
    assert p["stops"] == [{"station": "Stein Ost", "conditions": [{"type": "full"}]},
                          {"station": "Stein West", "conditions": [{"type": "empty"},
                                                                   {"type": "inactivity", "seconds": 10, "join": "or"}]}]
    assert "Train #15 set to automatic with 2 stop(s)" in out
    assert "  1. Stein Ost: cargo full" in out and "  2. Stein West: cargo empty OR 10 s inactivity" in out


async def test_schedule_shorthand_still_sends_wait():
    rcon = FakeRcon(env(data={"train_id": 3, "stops": 1, "running": True, "fueled": False}))
    out = await reg(rcon, (0, 3, 5))["set_train_schedule"](train_id=3, stops=[T.TrainStop(station="A", wait="full")])
    assert sent(rcon)[1]["stops"] == [{"station": "A", "wait": "full"}]
    assert "no fuel" in out


async def test_schedule_mentions_kept_interrupts():
    rcon = FakeRcon(env(data={"train_id": 16, "stops": 1, "running": True, "fueled": True, "interrupts": 2,
                              "schedule": ["A: cargo full"]}))
    out = await reg(rcon, (0, 3, 8))["set_train_schedule"](train_id=16, stops=[T.TrainStop(station="A", wait="full")])
    assert "Kept its 2 interrupt(s)." in out
    assert "lost" not in out
    assert "older" not in out


async def test_schedule_warns_about_lost_interrupts():
    rcon = FakeRcon(env(data={"train_id": 17, "stops": 1, "running": True, "fueled": True, "interrupts_lost": 1,
                              "schedule": ["A: cargo full"]}))
    out = await reg(rcon, (0, 3, 8))["set_train_schedule"](train_id=17, stops=[T.TrainStop(station="A", wait="full")])
    assert "lost its 1 interrupt(s)" in out


async def test_schedule_warns_when_interrupts_were_unreadable():
    rcon = FakeRcon(env(data={"train_id": 19, "stops": 1, "running": True, "fueled": True, "interrupts_unknown": True,
                              "schedule": ["A: cargo full"]}))
    out = await reg(rcon, (0, 3, 8))["set_train_schedule"](train_id=19, stops=[T.TrainStop(station="A", wait="full")])
    assert "could not read the train's interrupts" in out.lower()


def test_schedule_description_names_the_interrupt_mod():
    assert "0.3.8" in T.fmt_version(T.SCHEDULE_INTERRUPTS_MIN_MOD)
    descriptions = {}

    class DescApp(FakeApp):
        def tool(self, name=None, description=None):
            descriptions[name] = description
            return super().tool(name, description)

    T.register(DescApp(), QueueGame(Bridge(FakeRcon(env(data={})), "agent"), inbox=False))
    assert "interrupts are kept on mod 0.3.8+" in descriptions["set_train_schedule"]


@pytest.mark.parametrize("version", [(0, 3, 7), None])
async def test_schedule_warns_that_an_older_mod_may_drop_interrupts(version):
    rcon = FakeRcon(env(data={"train_id": 15, "stops": 1, "running": True, "fueled": True,
                              "schedule": ["A: cargo full"]}))
    out = await reg(rcon, version)["set_train_schedule"](train_id=15, stops=[T.TrainStop(station="A", wait="full")])
    assert "interrupts" in out and "0.3.8" in out


async def test_schedule_on_a_current_mod_without_interrupts_says_nothing_about_them():
    rcon = FakeRcon(env(data={"train_id": 15, "stops": 1, "running": True, "fueled": True,
                              "schedule": ["A: cargo full"]}))
    out = await reg(rcon, (0, 3, 8))["set_train_schedule"](train_id=15, stops=[T.TrainStop(station="A", wait="full")])
    assert "interrupt" not in out


async def test_conditions_refused_on_an_older_mod():
    stops = [T.TrainStop(station="A", conditions=[T.WaitCondition(type="inactivity", seconds=5)])]
    with pytest.raises(ToolError, match="0.3.7"):
        await reg(FakeRcon(), (0, 3, 6))["set_train_schedule"](train_id=3, stops=stops)


class BindingGame(QueueGame):
    """mod_version stays unknown until the first bind, which reports `learns`."""
    learns = None

    async def bridge(self):
        self.mod_version = self.learns
        return self._bridge


def reg_binding(rcon, learns):
    app = FakeApp()
    g = BindingGame(Bridge(rcon, "agent"), inbox=False)
    g.mod_version, g.learns = None, learns
    T.register(app, g)
    return app.registry


async def test_conditions_check_the_version_learnt_by_binding_before_sending():
    # first call of the session: the version is unknown until the bind; an old
    # mod would apply 5 s waits, so nothing may be sent
    stops = [T.TrainStop(station="A", conditions=[T.WaitCondition(type="full")])]
    rcon = FakeRcon()
    with pytest.raises(ToolError, match="0.3.6"):
        await reg_binding(rcon, (0, 3, 6))["set_train_schedule"](train_id=3, stops=stops)
    assert rcon.commands == []
    rcon = FakeRcon(env(data={"train_id": 3, "stops": 1, "running": True, "fueled": True, "schedule": ["A: cargo full"]}))
    out = await reg_binding(rcon, (0, 3, 7))["set_train_schedule"](train_id=3, stops=stops)
    assert "1. A: cargo full" in out


async def test_conditions_refused_while_the_mod_version_stays_unknown():
    stops = [T.TrainStop(station="A", conditions=[T.WaitCondition(type="full")])]
    rcon = FakeRcon()
    with pytest.raises(ToolError, match="unknown"):
        await reg_binding(rcon, None)["set_train_schedule"](train_id=3, stops=stops)
    assert rcon.commands == []


async def test_conditions_ignored_by_the_server_are_an_error():
    # the reply has no schedule summary (e.g. an older mod after a rebind): it set 5 s waits
    rcon = FakeRcon(env(data={"train_id": 3, "stops": 1, "running": True, "fueled": True}))
    stops = [T.TrainStop(station="A", conditions=[T.WaitCondition(type="full")])]
    with pytest.raises(ToolError, match="ignored the conditions"):
        await reg(rcon, (0, 3, 7))["set_train_schedule"](train_id=3, stops=stops)


# --------------------------------------------------------- place_rail_signal

def signal_plan(**kw):
    r = {"entity": "rail-signal", "item": "rail-signal", "x": 3.5, "y": -158.5, "direction": 4, "side": "north",
         "travel": "west", "rail": {"x": 3, "y": -157, "direction": 4}, "have": 2, "craftable": True, "status": "free"}
    r.update(kw)
    return r


async def test_place_rail_signal_queues_a_build_plan_step():
    rcon = FakeRcon(env(data=signal_plan()), env(data={"task_id": 9}))
    out = await reg(rcon)["place_rail_signal"](x=3, y=-157, travel="west", wait_s=0)
    plan_cmd = rcon.commands[0]
    assert '"plan_rail_signal"' in plan_cmd and '\\"travel\\":12' in plan_cmd
    t = task_of(rcon)
    assert t["type"] == "build_plan" and t["auto_craft"] is True
    assert t["steps"] == [{"item": "rail-signal", "entity": "rail-signal", "position": {"x": 3.5, "y": -158.5},
                           "direction": 4}]
    assert "rail-signal at (3.5, -158.5) on the north side of the rail at (3, -157), facing east" in out
    assert "holds trains travelling west" in out
    assert "Job #9" in out


async def test_place_rail_signal_dry_run_builds_nothing():
    rcon = FakeRcon(env(data=signal_plan(entity="rail-chain-signal", item="rail-chain-signal", have=0,
                                         opposite={"entity": "rail-signal", "x": 3.5, "y": -155.5})))
    out = await reg(rcon)["place_rail_signal"](x=3, y=-157, travel="west", chain=True, dry_run=True)
    assert len(rcon.commands) == 1 and '\\"chain\\":true' in rcon.commands[0]
    assert "Dry run" in out and "not carried" in out
    assert "rail-signal at (3.5, -155.5) on the other side" in out


async def test_place_rail_signal_already_there_and_blocked():
    out = await reg(FakeRcon(env(data=signal_plan(status="built"))))["place_rail_signal"](x=3, y=-157, travel="west")
    assert "already there" in out
    with pytest.raises(ToolError, match="Not placing: a rail-chain-signal facing west is already there"):
        await reg(FakeRcon(env(data=signal_plan(status="blocked", reason="a rail-chain-signal facing west is already there"))))[
            "place_rail_signal"](x=3, y=-157, travel="west")
    with pytest.raises(ToolError, match="neither carry nor can craft"):
        await reg(FakeRcon(env(data=signal_plan(have=0, craftable=False))))["place_rail_signal"](x=3, y=-157, travel="west")
