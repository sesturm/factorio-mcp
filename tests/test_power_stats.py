"""Offline tests for production_stats kind="electric" (#14): electricity per
entity over a window and a timeline that shows when an outage started; older
mods get an honest version error instead of an empty answer."""

from __future__ import annotations

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_paket_w import QueueGame
from test_query_tools import sent
from test_research_tools import FakeApp, FakeRcon, env


def reg(rcon, mod_version=None):
    app = FakeApp()
    game = QueueGame(Bridge(rcon, "agent"), inbox=False)
    game.mod_version = mod_version
    T.register(app, game)
    return app.registry


ELECTRIC = {
    "window": "10h", "surface": "nauvis", "kind": "electric", "networks": 2, "total_rows": 3,
    "rows": [
        {"name": "steam-turbine", "kind": "electric", "produced_kw": 14724, "consumed_kw": 0},
        {"name": "steam-engine", "kind": "electric", "produced_kw": 5123, "consumed_kw": 0},
        {"name": "electric-furnace", "kind": "electric", "produced_kw": 0, "consumed_kw": 950},
    ],
    "totals": {"produced_kw": 19847, "consumed_kw": 19500},
    "timeline": [
        {"from_min": 600, "to_min": 300, "produced_kw": 20100, "consumed_kw": 19900},
        {"from_min": 300, "to_min": 0, "produced_kw": 0, "consumed_kw": 0},
    ],
}


async def test_electric_stats_rendered_with_timeline():
    rcon = FakeRcon(env(ELECTRIC))
    out = await reg(rcon, (0, 3, 8))["production_stats"](window="10h", kind="electric", buckets=2)
    method, params = sent(rcon)
    assert method == "production_stats"
    assert params["kind"] == "electric" and params["buckets"] == 2 and params["window"] == "10h"
    assert "Electricity on nauvis, window 10h (2 networks; average power): produced 19.8 MW, consumed 19.5 MW" in out
    assert "steam-turbine: produced 14.7 MW" in out
    assert "electric-furnace: consumed 950 kW" in out
    assert "Timeline (oldest first; produced / consumed):" in out
    assert "10h-5h ago 20.1 / 19.9 MW" in out
    assert "5h ago-now 0 / 0 kW" in out


async def test_electric_stats_need_mod_038():
    rcon = FakeRcon()
    with pytest.raises(ToolError, match="needs factorio-mcp mod 0.3.8"):
        await reg(rcon, (0, 3, 7))["production_stats"](kind="electric")
    assert rcon.commands == []


async def test_item_stats_unchanged_on_old_mod():
    rcon = FakeRcon(env({"window": "1m", "surface": "nauvis", "rows": [], "total_rows": 0}))
    out = await reg(rcon, (0, 3, 7))["production_stats"]()
    assert "No production or consumption" in out
    _, params = sent(rcon)
    assert "buckets" not in params
