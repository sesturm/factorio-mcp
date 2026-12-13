"""Offline tests for the repair tool (#81): the job it queues, its limits
(shared with the mod: scripts/actions/repair.lua) and the version gate."""

from __future__ import annotations

import re
from pathlib import Path

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_alerts import FakeVersionGame
from test_query_tools import sent
from test_research_tools import FakeApp, FakeRcon
from test_set_recipe import BindingGame, QueueGame, queued

MOD_ACTION = Path(__file__).resolve().parents[1] / "mod" / "factorio-mcp" / "scripts" / "actions" / "repair.lua"


def reg(rcon, mod_version=(0, 5, 0)):
    app = FakeApp()
    game = QueueGame(Bridge(rcon, "agent"), inbox=False)
    game.mod_version = mod_version
    T.register(app, game)
    return app.registry


def task_of(rcon) -> dict:
    method, p = sent(rcon)
    assert method == "enqueue"
    return p["task"]


async def test_repair_point_queues_a_repair_job():
    rcon = FakeRcon(queued())
    out = await reg(rcon)["repair"](x=12.5, y=-3.5)
    assert task_of(rcon) == {"type": "repair", "target": {"x": 12.5, "y": -3.5}, "radius": 0}
    assert "queued" in out


async def test_repair_radius_and_replace():
    rcon = FakeRcon(queued())
    await reg(rcon)["repair"](x=0, y=0, radius=20, replace=True)
    method, p = sent(rcon)
    assert method == "enqueue" and p["task"]["radius"] == 20 and p.get("replace") is True


def test_limits_match_the_mod():
    lua = MOD_ACTION.read_text(encoding="utf-8")
    assert int(re.search(r"M\.MAX_RADIUS = (\d+)", lua).group(1)) == T.REPAIR_MAX_RADIUS == 32
    assert int(re.search(r"M\.MAX_TARGETS = (\d+)", lua).group(1)) == T.REPAIR_MAX_TARGETS


def test_gated_to_mod_050():
    assert T.TOOL_MIN_MOD["repair"] == (0, 5, 0)


async def test_call_tool_gate_blocks_older_mod():
    from factorio_mcp.server import StrictMCPServer

    app = StrictMCPServer(name="t", version="0", game=FakeVersionGame((0, 4, 1)))
    with pytest.raises(ToolError, match=r"repair needs mod 0\.5\.0\+"):
        await app.call_tool("repair", {"x": 0, "y": 0})


async def test_tool_checks_the_version_after_bind():
    app = FakeApp()
    rcon = FakeRcon()
    T.register(app, BindingGame(Bridge(rcon, "agent"), (0, 4, 1)))
    with pytest.raises(ToolError, match=r"repair needs factorio-mcp mod 0\.5\.0"):
        await app.registry["repair"](x=0, y=0)
    assert rcon.commands == []


def test_registered_and_described():
    from factorio_mcp.game import Config
    from factorio_mcp.server import build_app

    app = build_app(Config(eager_bind=False))
    tool = app._tool_manager.get_tool("repair")
    assert tool is not None
    d = tool.description
    assert "600 HP per pack" in d and "120 HP/s" in d and "mod 0.5.0" in d
    props = tool.parameters["properties"]
    assert props["radius"]["maximum"] == 32 and props["radius"]["minimum"] == 0
