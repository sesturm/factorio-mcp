"""Offline tests for craft_items / run_plan craft steps (#17): count stays
recipe runs (backward compatible), item_count asks for pieces and is rounded
up to whole crafts, and the queued reply always states crafts, expected items
and the ingredient bill."""

from __future__ import annotations

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_query_tools import sent
from test_research_tools import FakeApp, FakeGame, FakeRcon, env


class QueueGame(FakeGame):
    queue = None


def reg(rcon):
    app = FakeApp()
    T.register(app, QueueGame(Bridge(rcon, "agent"), inbox=False))
    return app.registry


BELT = {"transport-belt": {"recipe": {"name": "transport-belt", "enabled": True,
                                      "ingredients": {"iron-plate": 1, "iron-gear-wheel": 1},
                                      "products": {"transport-belt": 2}}}}
WALL = {"stone-wall": {"recipe": {"name": "stone-wall", "enabled": True,
                                  "ingredients": {"stone-brick": 5}, "products": {"stone-wall": 1}}}}
TWO = {"two-things": {"recipe": {"name": "two-things", "enabled": True,
                                 "ingredients": {}, "products": {"a": 1, "b": 1}}}}


def queued(job_id=5):
    return env(data={"task_id": job_id})


async def call(registry, name, **kw):
    try:
        return await registry[name](**kw)
    except (ToolError, ValueError) as e:
        return "ERROR: " + str(e)


async def test_count_stays_recipe_runs_and_reply_states_items():
    rcon = FakeRcon(env(data=BELT), queued())
    out = await reg(rcon)["craft_items"](recipe="transport-belt", count=200)
    method, p = sent(rcon)
    assert method == "enqueue"
    assert p["task"] == {"type": "craft", "recipe": "transport-belt", "count": 200}
    assert "Job #5 (craft) queued" in out
    assert "200 crafts of transport-belt -> 400 transport-belt (2 per craft)" in out
    assert "200 iron-plate" in out and "200 iron-gear-wheel" in out
    assert "count = recipe runs" in out  # the multi-output hint


async def test_item_count_rounds_up_to_whole_crafts():
    rcon = FakeRcon(env(data=BELT), queued())
    out = await reg(rcon)["craft_items"](recipe="transport-belt", item_count=199)
    _, p = sent(rcon)
    # count goes along so a 0.3.6 mod (which ignores item_count) crafts the same
    assert p["task"] == {"type": "craft", "recipe": "transport-belt", "count": 100, "item_count": 199}
    assert "100 crafts of transport-belt -> 200 transport-belt (2 per craft; 199 requested, 1 extra" in out
    assert "100 iron-plate" in out


async def test_item_count_exact_on_single_output():
    rcon = FakeRcon(env(data=WALL), queued())
    out = await reg(rcon)["craft_items"](recipe="stone-wall", item_count=20)
    _, p = sent(rcon)
    assert p["task"]["count"] == 20 and p["task"]["item_count"] == 20
    assert "20 crafts of stone-wall -> 20 stone-wall" in out and "extra" not in out
    assert "100 stone-brick" in out
    assert "count = recipe runs" not in out  # no multi-output hint needed


async def test_default_is_one_craft():
    rcon = FakeRcon(env(data=WALL), queued())
    out = await reg(rcon)["craft_items"](recipe="stone-wall")
    _, p = sent(rcon)
    assert p["task"]["count"] == 1 and "item_count" not in p["task"]
    assert "1 craft of stone-wall -> 1 stone-wall" in out


async def test_count_and_item_count_together_are_refused():
    rcon = FakeRcon()
    out = await call(reg(rcon), "craft_items", recipe="transport-belt", count=2, item_count=4)
    assert out.startswith("ERROR") and "either count" in out
    assert rcon.commands == []


async def test_item_count_over_the_job_cap_is_refused():
    rcon = FakeRcon(env(data=WALL))
    out = await call(reg(rcon), "craft_items", recipe="stone-wall", item_count=1500)
    assert out.startswith("ERROR") and "1000 crafts" in out
    assert len(rcon.commands) == 1  # only the recipe lookup, nothing queued


async def test_item_count_needs_a_main_product():
    rcon = FakeRcon(env(data=TWO))
    out = await call(reg(rcon), "craft_items", recipe="two-things", item_count=3)
    assert out.startswith("ERROR") and "use count" in out


async def test_unknown_recipe_is_refused_before_queueing():
    rcon = FakeRcon(env(data={"nope": {"unknown": True}}))
    out = await call(reg(rcon), "craft_items", recipe="nope", count=3)
    assert out.startswith("ERROR") and "no recipe called 'nope'" in out
    assert len(rcon.commands) == 1


async def test_run_plan_craft_step_with_item_count():
    rcon = FakeRcon(env(data=BELT), queued(7))
    out = await reg(rcon)["run_plan"](steps=[T.PlanStep(type="craft", recipe="transport-belt", item_count=50)])
    method, p = sent(rcon)
    assert method == "enqueue"
    assert p["task"]["type"] == "craft" and p["task"]["count"] == 25 and p["task"]["item_count"] == 50
    assert "#7 craft" in out


async def test_run_plan_craft_step_with_count_needs_no_lookup():
    rcon = FakeRcon(queued(8))
    await reg(rcon)["run_plan"](steps=[T.PlanStep(type="craft", recipe="transport-belt", count=3)])
    _, p = sent(rcon)
    assert p["task"]["count"] == 3 and "item_count" not in p["task"]
    assert len(rcon.commands) == 1


async def test_reply_puts_the_plan_first_and_keeps_it_on_failure():
    rcon = FakeRcon(env(data=BELT), queued())
    out = await reg(rcon)["craft_items"](recipe="transport-belt", item_count=4)
    assert out.startswith("Plan: 2 crafts of transport-belt -> 4 transport-belt")
    rcon = FakeRcon(env(data=BELT), env(error="the queue is busy"))
    out = await call(reg(rcon), "craft_items", recipe="transport-belt", item_count=4)
    assert out.startswith("ERROR") and "Plan was: 2 crafts of transport-belt" in out


def test_plan_step_rejects_both():
    with pytest.raises(ValueError):
        T.PlanStep(type="craft", recipe="transport-belt", count=2, item_count=4)


async def test_run_plan_reply_keeps_the_craft_plan():
    rcon = FakeRcon(env(data=BELT), queued(7))
    out = await reg(rcon)["run_plan"](steps=[T.PlanStep(type="craft", recipe="transport-belt", item_count=5)], wait_s=0)
    assert out.startswith("Step 1 plan: 3 crafts of transport-belt -> 6 transport-belt")
    assert "1 extra" in out and "3 iron-plate" in out
    assert "Plan queued: #7 craft" in out


async def test_run_plan_keeps_the_craft_plan_on_enqueue_failure():
    rcon = FakeRcon(env(data=BELT), env(error="the queue is busy"))
    out = await call(reg(rcon), "run_plan", steps=[T.PlanStep(type="craft", recipe="transport-belt", item_count=5)])
    assert out.startswith("ERROR") and "Step 1 plan was: 3 crafts of transport-belt" in out
