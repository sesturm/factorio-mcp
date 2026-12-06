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
