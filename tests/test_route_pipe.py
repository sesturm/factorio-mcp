"""Offline tests for route_pipe (#15): the route's fluid is passed to the mod
and reported, old calls send what they always sent, and fluid= on an older
mod is refused instead of silently ignored."""

from __future__ import annotations

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_query_tools import reg, sent
from test_research_tools import FakeApp, FakeGame, FakeRcon, env

ROUTE = {
    "kind": "pipe", "fluid": "water", "from": "tile", "to": "pipe at (10.5, 2.5)", "length": 3, "turns": 0,
    "underground_pairs": 0, "expansions": 4, "underground_used": True, "bill": {"pipe": 3}, "missing": {},
    "unavailable": [], "mine_first": [], "effects": ["joins the existing water line at pipe (10.5, 2.5)"],
    "steps": [{"item": "pipe", "x": 7.5, "y": 2.5, "direction": 0}, {"item": "pipe", "x": 8.5, "y": 2.5, "direction": 0},
              {"item": "pipe", "x": 9.5, "y": 2.5, "direction": 0}],
}


async def test_route_pipe_sends_fluid_and_reports_it():
    rcon = FakeRcon(env(data=ROUTE))
    out = await reg(rcon)["route_pipe"](start=T.Endpoint(x=7, y=2), end=T.Endpoint(x=10, y=2), fluid="water",
                                        max_expansions=90000)
    method, p = sent(rcon)
    assert method == "route_pipe"
    assert p["fluid"] == "water" and p["max_expansions"] == 90000
    assert "Fluid: water." in out
    assert "joins the existing water line" in out


async def test_route_pipe_without_fluid_sends_no_fluid():
    rcon = FakeRcon(env(data={**ROUTE, "fluid": None}))
    out = await reg(rcon)["route_pipe"](start=T.Endpoint(x=7, y=2), end=T.Endpoint(x=10, y=2))
    _, p = sent(rcon)
    assert "fluid" not in p and "max_expansions" not in p
    assert "Fluid: unknown" in out


def reg_v(rcon, mod_version):
    app = FakeApp()
    game = FakeGame(Bridge(rcon, "agent"), inbox=False)
    game.mod_version = mod_version
    T.register(app, game)
    return app.registry


async def test_route_pipe_fluid_refused_on_old_mod():
    # an older mod would ignore fluid= and plan without it; say so instead
    rcon = FakeRcon(env(data=ROUTE))
    with pytest.raises(ToolError, match="0.3.7"):
        await reg_v(rcon, (0, 3, 6))["route_pipe"](start=T.Endpoint(x=7, y=2), end=T.Endpoint(x=10, y=2),
                                                   fluid="water")
    assert not any('"route_pipe"' in c for c in rcon.commands)


async def test_route_pipe_without_fluid_still_works_on_old_mod():
    rcon = FakeRcon(env(data={**ROUTE, "fluid": None}))
    await reg_v(rcon, (0, 3, 6))["route_pipe"](start=T.Endpoint(x=7, y=2), end=T.Endpoint(x=10, y=2))
    method, _ = sent(rcon)
    assert method == "route_pipe"


async def test_route_pipe_fluid_sent_on_new_mod():
    rcon = FakeRcon(env(data=ROUTE))
    await reg_v(rcon, (0, 3, 7))["route_pipe"](start=T.Endpoint(x=7, y=2), end=T.Endpoint(x=10, y=2), fluid="water")
    _, p = sent(rcon)
    assert p["fluid"] == "water"
