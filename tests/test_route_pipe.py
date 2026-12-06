"""Offline tests for route_pipe (#15): the route's fluid is passed to the mod
and reported, and old calls send what they always sent."""

from __future__ import annotations

from factorio_mcp import tools as T
from test_query_tools import reg, sent
from test_research_tools import FakeRcon, env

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
