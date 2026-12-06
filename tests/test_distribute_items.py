"""Offline tests for distribute_items (#58): parameter validation (exactly one
mode, building filter required, one area), the version gate on the direct
call and through run_plan, the plan reply and the terminal report."""

from __future__ import annotations

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_alerts import FakeVersionGame
from test_query_tools import sent
from test_research_tools import FakeApp, FakeRcon, env
from test_set_recipe import BindingGame, QueueGame, queued


def reg(rcon, mod_version=(0, 4, 0)):
    app = FakeApp()
    game = QueueGame(Bridge(rcon, "agent"), inbox=False)
    game.mod_version = mod_version
    T.register(app, game)
    return app.registry


def reg_binding(rcon, bound_version):
    app = FakeApp()
    game = BindingGame(Bridge(rcon, "agent"), bound_version)
    T.register(app, game)
    return app.registry, game


def methods(rcon) -> list[str]:
    return [c.split('"rpc","', 1)[1].split('"', 1)[0] for c in rcon.commands]


def task_of(rcon) -> dict:
    method, p = sent(rcon)
    assert method == "enqueue"
    return p["task"]


PLAN = {
    "item": "coal", "label": "boiler", "count": 50, "held": 40, "requested": 50, "planned": 40, "shortfall": 10,
    "matched": 3,
    "targets": [
        {"name": "boiler", "x": 10.5, "y": 2.0, "holds": 0, "want": 25, "share": 20},
        {"name": "boiler", "x": 20.5, "y": 2.0, "holds": 3, "want": 25, "share": 20},
    ],
    "skipped": [{"reason": "wrong fuel category", "name": "boiler", "x": 30.5, "y": 2.0}],
}


def plan_reply(**over):
    p = dict(PLAN)
    p.update(over)
    return env(data=p)


BASE = {"item": "coal", "entity_name": "boiler", "radius": 20}


# ----------------------------------------------------------------- validation

@pytest.mark.parametrize("kw, msg", [
    ({}, "exactly one of count or fill_to"),
    ({"count": 5, "fill_to": 5}, "exactly one of count or fill_to"),
])
async def test_exactly_one_mode(kw, msg):
    rcon = FakeRcon()
    with pytest.raises(ToolError, match=msg):
        await reg(rcon)["distribute_items"](**BASE, **kw)
    assert rcon.commands == []


@pytest.mark.parametrize("filt", [{}, {"entity_name": "boiler", "entity_type": "boiler"}])
async def test_building_filter_is_required_and_single(filt):
    rcon = FakeRcon()
    kw = {"item": "coal", "radius": 20, "count": 5, **filt}
    with pytest.raises(ToolError, match="entity_name or entity_type"):
        await reg(rcon)["distribute_items"](**kw)
    assert rcon.commands == []


@pytest.mark.parametrize("area, msg", [
    ({}, "radius"),
    ({"radius": 10, "x1": 0, "y1": 0, "x2": 5, "y2": 5}, "not both"),
    ({"x1": 0, "y1": 0, "x2": 5}, "all four"),
    ({"x": 3, "radius": 10}, "both x and y"),
    ({"x1": 0, "y1": 0, "x2": T.DISTRIBUTE_MAX_SIDE + 1, "y2": 5}, "at most 200"),
])
async def test_area_is_one_circle_or_one_rectangle(area, msg):
    rcon = FakeRcon()
    with pytest.raises(ToolError, match=msg):
        await reg(rcon)["distribute_items"](item="coal", entity_name="boiler", count=5, **area)
    assert rcon.commands == []


def test_limits_match_the_mod():
    # the mod refuses above the same limits (tests/mod/distribute_test.lua)
    assert T.DISTRIBUTE_MAX_RADIUS == 100 and T.DISTRIBUTE_MAX_SIDE == 200 and T.DISTRIBUTE_MAX_TARGETS == 100


# ---------------------------------------------------------------- version gate

def test_gated_to_mod_040():
    assert T.TOOL_MIN_MOD["distribute_items"] == (0, 4, 0)


async def test_call_tool_gate_blocks_older_mod():
    from factorio_mcp.server import StrictMCPServer

    app = StrictMCPServer(name="t", version="0", game=FakeVersionGame((0, 3, 8)))
    with pytest.raises(ToolError, match=r"distribute_items needs mod 0\.4\.0\+"):
        await app.call_tool("distribute_items", {})


async def test_tool_checks_the_version_after_bind():
    rcon = FakeRcon(plan_reply(), queued())
    registry, _ = reg_binding(rcon, (0, 3, 8))
    with pytest.raises(ToolError, match=r"needs factorio-mcp mod 0\.4\.0"):
        await registry["distribute_items"](**BASE, count=5)
    assert rcon.commands == []


async def test_run_plan_step_is_gated_before_anything_is_queued():
    rcon = FakeRcon(queued(), queued())
    registry, game = reg_binding(rcon, (0, 3, 8))
    steps = [T.PlanStep(type="craft", recipe="wood", count=1),
             T.PlanStep(type="distribute", item="coal", entity_name="boiler", radius=20, count=5)]
    with pytest.raises(ToolError, match=r"needs factorio-mcp mod 0\.4\.0"):
        await registry["run_plan"](steps=steps, wait_s=0, replace=True)
    assert rcon.commands == [] and game.new_queues == 0


async def test_description_names_the_minimum_mod():
    app = FakeApp()
    descs = {}

    def tool(name=None, description=None):
        def deco(fn):
            descs[name] = description
            return fn
        return deco

    app.tool = tool
    T.register(app, QueueGame(Bridge(FakeRcon(), "agent"), inbox=False))
    assert "0.4.0" in descs["distribute_items"]


# ------------------------------------------------------------ plan and queue

async def test_plan_first_then_the_job():
    rcon = FakeRcon(plan_reply(), queued(7))
    out = await reg(rcon)["distribute_items"](**BASE, count=50, optional=True)
    assert methods(rcon) == ["plan_distribution", "enqueue"]
    t = task_of(rcon)
    assert t == {"type": "distribute", "item": "coal", "entity_name": "boiler", "count": 50,
                 "area": {"radius": 20}}
    _, p = sent(rcon)
    assert p.get("optional") is True
    assert out.startswith("Plan: coal over 2 boiler target(s)")
    assert "you hold 40, requested 50, planned 40 — 10 short" in out
    assert "boiler (10.5, 2.0) 20" in out and "boiler (20.5, 2.0) 20 (holds 3)" in out
    assert "wrong fuel category (1): boiler (30.5, 2.0)" in out
    assert "Job #7 (distribute) queued" in out


async def test_rectangle_and_center_are_sent():
    rcon = FakeRcon(plan_reply(), queued())
    await reg(rcon)["distribute_items"](item="coal", entity_type="furnace", fill_to=10,
                                        x1=5, y1=-3, x2=-5, y2=3)
    t = task_of(rcon)
    assert t["area"] == {"x1": 5, "y1": -3, "x2": -5, "y2": 3} and t["entity_type"] == "furnace"
    assert t["fill_to"] == 10 and "count" not in t
    rcon = FakeRcon(plan_reply(), queued())
    await reg(rcon)["distribute_items"](item="coal", entity_name="boiler", count=3, x=1, y=2, radius=8)
    assert task_of(rcon)["area"] == {"center": {"x": 1, "y": 2}, "radius": 8}


async def test_dry_run_only_plans():
    rcon = FakeRcon(plan_reply())
    out = await reg(rcon)["distribute_items"](**BASE, count=50, dry_run=True)
    assert methods(rcon) == ["plan_distribution"]
    assert "Dry run: nothing queued" in out and "10 short" in out


async def test_refusal_queues_nothing():
    rcon = FakeRcon(env(error="you hold no coal"))
    with pytest.raises(ToolError, match="you hold no coal"):
        await reg(rcon)["distribute_items"](**BASE, count=5)
    assert methods(rcon) == ["plan_distribution"]


async def test_nothing_to_do_queues_nothing():
    rcon = FakeRcon(plan_reply(count=None, fill_to=5, requested=0, planned=0, shortfall=0, targets=[],
                               skipped=[{"reason": "already at fill_to", "name": "boiler", "x": 1, "y": 1}]))
    out = await reg(rcon)["distribute_items"](**BASE, fill_to=5)
    assert methods(rcon) == ["plan_distribution"]
    assert out.startswith("Nothing to do") and "already at fill_to (1)" in out


# ------------------------------------------------------------ terminal report

async def test_terminal_report_is_passed_on_as_partial():
    detail = ("PARTIAL: inserted 40 of 50 coal requested into 2 of 3 boiler target(s); you held 40 at the start. "
              "Inserted: boiler (10.5, 2.0) 20; boiler (20.5, 2.0) 20. Short by 10: boiler (10.5, 2.0) got 20 of 25")
    rcon = FakeRcon(plan_reply(), queued(9), env(data={"status": "done", "type": "distribute", "detail": detail}))
    out = await reg(rcon)["distribute_items"](**BASE, count=50, wait_s=5)
    assert f"Job #9 (distribute) done: {detail}" in out


async def test_terminal_failure_is_an_error_with_the_reasons():
    detail = "inserted 0 of 5 coal requested into 0 of 1 boiler target(s); you held 5 at the start. " \
             "Skipped: unreachable (1): boiler (10.5, 2.0)"
    rcon = FakeRcon(plan_reply(), queued(9), env(data={"status": "failed", "type": "distribute", "detail": detail}))
    with pytest.raises(ToolError, match=r"unreachable \(1\): boiler \(10\.5, 2\.0\)"):
        await reg(rcon)["distribute_items"](**BASE, count=5, wait_s=5)


# ------------------------------------------------------------------ run_plan

async def test_run_plan_distribute_step():
    rcon = FakeRcon(queued(4))
    await reg(rcon)["run_plan"](steps=[T.PlanStep(type="distribute", item="coal", entity_type="boiler", x=1, y=2,
                                                  radius=30, fill_to=5, optional=True)], wait_s=0)
    _, p = sent(rcon)
    assert p["task"] == {"type": "distribute", "item": "coal", "entity_type": "boiler", "fill_to": 5,
                         "area": {"center": {"x": 1, "y": 2}, "radius": 30}}
    assert p.get("optional") is True


@pytest.mark.parametrize("kw, msg", [
    ({"item": "coal", "radius": 10, "count": 1}, "entity_name or entity_type"),
    ({"item": "coal", "entity_name": "boiler", "radius": 10}, "exactly one of count or fill_to"),
    ({"item": "coal", "entity_name": "boiler", "count": 1}, "radius"),
])
async def test_run_plan_distribute_step_is_validated(kw, msg):
    rcon = FakeRcon(queued())
    with pytest.raises((ToolError, ValueError), match=msg):
        await reg(rcon)["run_plan"](steps=[T.PlanStep(type="distribute", **kw)], wait_s=0)
    assert rcon.commands == []


def test_pick_up_step_keeps_its_radius_limit():
    with pytest.raises(ValueError, match="25"):
        T.PlanStep(type="pick_up", radius=30)


async def test_fill_to_plan_names_the_missing_amount():
    rcon = FakeRcon(plan_reply(count=None, fill_to=20, requested=30, planned=30, shortfall=0))
    out = await reg(rcon)["distribute_items"](**BASE, fill_to=20, dry_run=True)
    assert "fill_to 20" in out and "missing up to fill_to 30, planned 30." in out and "short" not in out


# ----------------------------------------------------------- review round

async def test_pending_jobs_turn_inventory_refusals_into_a_preview():
    rcon = FakeRcon(plan_reply(preview=True, held=0, planned=0, issues=["you hold no coal (main inventory)"]),
                    queued(11))
    out = await reg(rcon)["distribute_items"](**BASE, count=50)
    assert methods(rcon) == ["plan_distribution", "enqueue"]
    assert out.startswith("Plan preview (earlier jobs pending; the job re-plans at start): coal over 2 boiler")
    assert "Now: you hold no coal (main inventory)" in out and "Job #11 (distribute) queued" in out


async def test_replace_tells_the_plan_that_nothing_stays_pending():
    rcon = FakeRcon(plan_reply(), queued())
    await reg(rcon)["distribute_items"](**BASE, count=50, replace=True)
    plan_cmd = rcon.commands[0]
    assert '\\"replace\\":true' in plan_cmd
    rcon = FakeRcon(plan_reply(), queued())
    await reg(rcon)["distribute_items"](**BASE, count=50)
    assert "replace" not in rcon.commands[0]


@pytest.mark.parametrize("kw, msg", [
    ({"radius": T.DISTRIBUTE_MAX_RADIUS + 1}, "at most 100"),
    ({"radius": 0}, "above 0"),
    ({"radius": 5, "count": T.DISTRIBUTE_MAX_AMOUNT + 1}, "10000"),
    ({"radius": 5, "fill_to": T.DISTRIBUTE_MAX_AMOUNT + 1}, "10000"),
])
async def test_limits_on_the_direct_call(kw, msg):
    kw = {"count": 5, **kw} if "fill_to" not in kw else kw
    rcon = FakeRcon()
    with pytest.raises(ToolError, match=msg):
        await reg(rcon)["distribute_items"](item="coal", entity_name="boiler", **kw)
    assert rcon.commands == []


def test_plan_step_limits_match_the_tool():
    T.PlanStep(type="distribute", item="coal", entity_name="boiler", radius=0.3, count=T.DISTRIBUTE_MAX_AMOUNT)
    with pytest.raises(ValueError):
        T.PlanStep(type="distribute", item="coal", entity_name="boiler", radius=101, count=1)
    with pytest.raises(ValueError):
        T.PlanStep(type="distribute", item="coal", entity_name="boiler", radius=0, count=1)
    with pytest.raises(ValueError):
        T.PlanStep(type="distribute", item="coal", entity_name="boiler", radius=5, fill_to=T.DISTRIBUTE_MAX_AMOUNT + 1)
    with pytest.raises(ValueError, match="pick_up"):
        T.PlanStep(type="pick_up", radius=0.3)  # pick_up keeps 0.5..25
    assert "distribute" in T.PlanStep.model_fields["count"].description
    assert "distribute" in T.PlanStep.model_fields["x2"].description


def test_plan_text_takes_a_prefix():
    import json
    plan = json.loads(plan_reply())["data"]
    assert T.distribute_plan_text(plan, "Nothing to do: ").startswith("Nothing to do: coal over 2 boiler")


# ------------------------------------------------------- CodeRabbit round 1

NO_WORK = dict(count=None, fill_to=5, requested=0, planned=0, shortfall=0, targets=[],
               skipped=[{"reason": "already at fill_to", "name": "boiler", "x": 1, "y": 1}])


async def test_replace_with_no_work_still_cancels_the_queue():
    rcon = FakeRcon(plan_reply(**NO_WORK), env(data={"cancelled": 2}))
    out = await reg(rcon)["distribute_items"](**BASE, fill_to=5, replace=True)
    assert methods(rcon) == ["plan_distribution", "cancel"]
    _, p = sent(rcon)
    assert p == {"all": True}
    assert out.startswith("Nothing to do") and "replace=true cancelled your 2 running/queued job(s)" in out


async def test_no_work_without_replace_or_as_dry_run_leaves_the_queue():
    rcon = FakeRcon(plan_reply(**NO_WORK))
    await reg(rcon)["distribute_items"](**BASE, fill_to=5)
    assert methods(rcon) == ["plan_distribution"]
    rcon = FakeRcon(plan_reply(**NO_WORK))
    await reg(rcon)["distribute_items"](**BASE, fill_to=5, replace=True, dry_run=True)
    assert methods(rcon) == ["plan_distribution"]
    rcon = FakeRcon(env(error="you hold no coal"))
    with pytest.raises(ToolError):
        await reg(rcon)["distribute_items"](**BASE, count=5, replace=True)
    assert methods(rcon) == ["plan_distribution"]


async def test_run_plan_description_names_step_minimums():
    descs = {}
    app = FakeApp()

    def tool(name=None, description=None):
        def deco(fn):
            descs[name] = description
            return fn
        return deco

    app.tool = tool
    T.register(app, QueueGame(Bridge(FakeRcon(), "agent"), inbox=False))
    d = descs["run_plan"]
    assert "pick_up needs mod 0.2.18" in d and "distribute needs mod 0.4.0" in d
    assert "refuses the whole plan before anything is queued or replaced" in d


@pytest.mark.parametrize("kw, ok", [
    ({"radius": 100}, True), ({"radius": 100.5}, False),
    ({"x1": 0, "y1": 0, "x2": 200, "y2": 5}, True), ({"x1": 0, "y1": 0, "x2": 200.5, "y2": 5}, False),
    ({"radius": 5, "count": 10000}, True), ({"radius": 5, "count": 10001}, False),
])
def test_fixed_limits(kw, ok):
    args = dict(item="coal", entity_name="boiler", entity_type=None, count=kw.pop("count", 1), fill_to=None, x=None,
                y=None, radius=kw.pop("radius", None), x1=kw.get("x1"), y1=kw.get("y1"), x2=kw.get("x2"), y2=kw.get("y2"))
    if ok:
        T.distribute_task(**args)
    else:
        with pytest.raises(ValueError):
            T.distribute_task(**args)


# ------------------------------------------------------- CodeRabbit round 4

@pytest.mark.parametrize("step", [
    T.PlanStep(type="distribute", item="coal", entity_name="boiler", radius=20, count=5),
    T.PlanStep(type="pick_up", x=1, y=2),
])
async def test_run_plan_replace_with_unknown_version_refuses_gated_steps(step):
    rcon = FakeRcon(queued(), queued())
    registry, game = reg_binding(rcon, None)  # the bind learned no version
    steps = [T.PlanStep(type="craft", recipe="wood", count=1), step]
    with pytest.raises(ToolError, match=r"mod version unknown; can't confirm .* refusing to replace your queue"):
        await registry["run_plan"](steps=steps, wait_s=0, replace=True)
    assert rcon.commands == [] and game.new_queues == 0


async def test_run_plan_unknown_version_without_replace_still_queues():
    rcon = FakeRcon(queued(1), queued(2))
    registry, _ = reg_binding(rcon, None)
    steps = [T.PlanStep(type="craft", recipe="wood", count=1),
             T.PlanStep(type="distribute", item="coal", entity_name="boiler", radius=20, count=5)]
    await registry["run_plan"](steps=steps, wait_s=0)
    assert methods(rcon) == ["enqueue", "enqueue"]


async def test_run_plan_replace_with_unknown_version_and_only_old_steps_still_replaces():
    rcon = FakeRcon(queued())
    registry, game = reg_binding(rcon, None)
    await registry["run_plan"](steps=[T.PlanStep(type="craft", recipe="wood", count=1)], wait_s=0, replace=True)
    assert methods(rcon) == ["enqueue"] and game.new_queues == 1


async def test_direct_call_replace_with_unknown_version_on_old_mod_keeps_the_queue():
    # the plan query comes first: an old mod rejects it before any cancel or enqueue
    rcon = FakeRcon(env(error="unknown method: plan_distribution"))
    registry, game = reg_binding(rcon, None)
    with pytest.raises(ToolError, match="unknown method"):
        await registry["distribute_items"](**BASE, count=5, replace=True)
    assert methods(rcon) == ["plan_distribution"] and game.new_queues == 0
