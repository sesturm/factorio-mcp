"""set_recipe takes an optional direction (#24): an assembling machine only
takes its direction once it has a fluid recipe, so the mod applies it after
setting the recipe. Older mods would silently ignore it, hence the gate."""

from __future__ import annotations

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from test_paket_w import queued, reg, task_of
from test_research_tools import FakeRcon
from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_paket_w import QueueGame
from test_research_tools import FakeApp


async def test_set_recipe_passes_direction():
    rcon = FakeRcon(queued())
    await reg(rcon)["set_recipe"](x=10.5, y=-3.5, recipe="rocket-fuel", direction=4)
    assert task_of(rcon) == {"type": "set_recipe", "target": {"x": 10.5, "y": -3.5}, "recipe": "rocket-fuel",
                             "direction": 4}


async def test_set_recipe_without_direction_sends_none():
    rcon = FakeRcon(queued())
    await reg(rcon)["set_recipe"](x=1, y=2, recipe="iron-gear-wheel")
    assert "direction" not in task_of(rcon)


async def test_set_recipe_direction_needs_mod_037():
    app = FakeApp()
    game = QueueGame(Bridge(FakeRcon(queued()), "agent"), inbox=False)
    game.mod_version = (0, 3, 6)
    T.register(app, game)
    with pytest.raises((ValueError, ToolError), match="0.3.7"):
        await app.registry["set_recipe"](x=1, y=2, recipe="rocket-fuel", direction=8)


class BindsOldMod(QueueGame):
    """The version is unknown until the bind, which finds a 0.3.6 mod."""
    mod_version = None

    async def bridge(self):
        self.mod_version = (0, 3, 6)
        return self._bridge


def reg_binds_old(rcon):
    app = FakeApp()
    T.register(app, BindsOldMod(Bridge(rcon, "agent"), inbox=False))
    return app.registry


async def test_set_recipe_direction_checks_the_version_learned_at_bind():
    rcon = FakeRcon(queued())
    with pytest.raises((ValueError, ToolError), match="0.3.7"):
        await reg_binds_old(rcon)["set_recipe"](x=1, y=2, recipe="rocket-fuel", direction=8)
    assert rcon.commands == []


async def test_set_recipe_without_direction_runs_on_old_mod():
    rcon = FakeRcon(queued())
    await reg_binds_old(rcon)["set_recipe"](x=1, y=2, recipe="iron-gear-wheel")
    assert task_of(rcon)["type"] == "set_recipe"


async def test_run_plan_refuses_set_recipe_direction_on_old_mod_before_queueing():
    rcon = FakeRcon(queued(), queued())
    steps = [T.PlanStep(type="walk_to", x=0, y=0),
             T.PlanStep(type="set_recipe", x=1, y=2, recipe="rocket-fuel", direction=8)]
    with pytest.raises((ValueError, ToolError), match="0.3.7"):
        await reg_binds_old(rcon)["run_plan"](steps=steps)
    assert rcon.commands == []


async def test_run_plan_set_recipe_direction_passes_on_unknown_version():
    rcon = FakeRcon(queued())
    await reg(rcon)["run_plan"](steps=[T.PlanStep(type="set_recipe", x=1, y=2, recipe="rocket-fuel", direction=8)],
                                wait_s=0)
    assert task_of(rcon)["direction"] == 8
