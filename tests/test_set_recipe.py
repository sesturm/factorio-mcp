"""Offline tests for set_recipe clear (#6): a recipe can be removed with
clear=true or by giving no recipe; old mods get an honest version error."""

from __future__ import annotations

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_paket_w import QueueGame, queued, task_of
from test_research_tools import FakeApp, FakeRcon


def reg(rcon, mod_version=None):
    app = FakeApp()
    game = QueueGame(Bridge(rcon, "agent"), inbox=False)
    game.mod_version = mod_version
    T.register(app, game)
    return app.registry


async def test_set_recipe_sends_recipe():
    rcon = FakeRcon(queued())
    await reg(rcon)["set_recipe"](x=3.5, y=4.5, recipe="iron-gear-wheel")
    assert task_of(rcon) == {"type": "set_recipe", "target": {"x": 3.5, "y": 4.5}, "recipe": "iron-gear-wheel"}


@pytest.mark.parametrize("kwargs", [{"clear": True}, {}, {"recipe": None}, {"recipe": ""}])
async def test_set_recipe_clear_variants(kwargs):
    rcon = FakeRcon(queued())
    await reg(rcon, (0, 3, 7))["set_recipe"](x=3.5, y=4.5, **kwargs)
    assert task_of(rcon) == {"type": "set_recipe", "target": {"x": 3.5, "y": 4.5}, "clear": True}


async def test_set_recipe_recipe_and_clear_conflict():
    rcon = FakeRcon(queued())
    with pytest.raises(ToolError, match="not both"):
        await reg(rcon)["set_recipe"](x=0, y=0, recipe="iron-gear-wheel", clear=True)
    assert rcon.commands == []


async def test_set_recipe_clear_needs_mod_037():
    rcon = FakeRcon(queued())
    with pytest.raises(ToolError, match="needs factorio-mcp mod 0.3.7"):
        await reg(rcon, (0, 3, 6))["set_recipe"](x=0, y=0, clear=True)
    assert rcon.commands == []


async def test_set_recipe_on_old_mod_still_sets_recipes():
    rcon = FakeRcon(queued())
    await reg(rcon, (0, 3, 6))["set_recipe"](x=0, y=0, recipe="iron-gear-wheel")
    assert task_of(rcon)["recipe"] == "iron-gear-wheel"


async def test_run_plan_step_can_clear():
    rcon = FakeRcon(queued())
    await reg(rcon)["run_plan"](steps=[T.PlanStep(type="set_recipe", x=1, y=2, clear=True)], wait_s=0)
    t = task_of(rcon)
    assert t["type"] == "set_recipe" and t["clear"] is True and "recipe" not in t
