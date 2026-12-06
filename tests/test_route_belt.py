"""Offline tests for route_belt (#16): warnings from the mod are shown in the
dry run, a route that would build over a belt is never built, and replace=true
tells the mod that this character's queued belts are about to be cancelled."""

from __future__ import annotations

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from test_query_tools import reg, sent
from test_research_tools import FakeRcon, env

ROUTE = {
    "kind": "belt", "from": "tile", "to": "tile", "length": 2, "turns": 0, "underground_pairs": 0, "expansions": 2,
    "underground_used": True, "bill": {"transport-belt": 2}, "missing": {}, "unavailable": [], "mine_first": [],
    "effects": ["passes under 1 belt tile(s) of other lines with undergrounds"],
    "warnings": [], "overbuild": [],
    "steps": [{"item": "transport-belt", "x": 0.5, "y": 0.5, "direction": 4},
              {"item": "transport-belt", "x": 1.5, "y": 0.5, "direction": 4}],
}
OVER = {**ROUTE, "warnings": ["the route places transport-belt on (1.5, 0.5) where transport-belt at (1.5, 0.5) "
                              "already is — building it would fail or replace that belt"],
        "overbuild": ["transport-belt at (1.5, 0.5)"]}


async def test_dry_run_prints_warnings():
    rcon = FakeRcon(env(data=OVER))
    out = await reg(rcon)["route_belt"](start=T.Endpoint(x=0, y=0), end=T.Endpoint(x=1, y=0))
    assert "Warning: the route places transport-belt on (1.5, 0.5)" in out
    assert "Effect: passes under 1 belt tile(s)" in out
    assert "Nothing was built." in out


async def test_build_refused_when_it_would_build_over_a_belt():
    rcon = FakeRcon(env(data=OVER))
    with pytest.raises(ToolError, match="build over a belt"):
        await reg(rcon)["route_belt"](start=T.Endpoint(x=0, y=0), end=T.Endpoint(x=1, y=0), build=True)
    method, _ = sent(rcon)
    assert method == "route_belt"  # nothing was enqueued after the route


async def test_replace_tells_the_mod_to_ignore_own_queue():
    rcon = FakeRcon(env(data=OVER))
    with pytest.raises(ToolError):
        await reg(rcon)["route_belt"](start=T.Endpoint(x=0, y=0), end=T.Endpoint(x=1, y=0), build=True, replace=True)
    _, p = sent(rcon)
    assert p["replace_queue"] is True


async def test_plain_plan_does_not_send_replace_queue():
    rcon = FakeRcon(env(data=ROUTE))
    await reg(rcon)["route_belt"](start=T.Endpoint(x=0, y=0), end=T.Endpoint(x=1, y=0), replace=True)
    _, p = sent(rcon)
    assert "replace_queue" not in p


async def test_older_mod_without_overbuild_check_is_flagged():
    # a mod before 0.3.8 returns no `overbuild`: it checked neither ghosts nor queued belts
    old = {k: v for k, v in ROUTE.items() if k not in ("warnings", "overbuild")}
    rcon = FakeRcon(env(data=old))
    out = await reg(rcon)["route_belt"](start=T.Endpoint(x=0, y=0), end=T.Endpoint(x=1, y=0))
    assert "Warning: the game server's factorio-mcp mod is older than 0.3.8" in out
    rcon2 = FakeRcon(env(data=ROUTE))
    out2 = await reg(rcon2)["route_belt"](start=T.Endpoint(x=0, y=0), end=T.Endpoint(x=1, y=0))
    assert "older than" not in out2


def test_description_names_the_mod_version():
    from test_query_tools import Bridge, FakeApp, FakeGame

    class DescApp(FakeApp):
        def __init__(self):
            super().__init__()
            self.desc = {}

        def tool(self, name=None, description=None):
            self.desc[name] = description
            return super().tool(name, description)

    app = DescApp()
    T.register(app, FakeGame(Bridge(FakeRcon(env(data=ROUTE)), "agent"), inbox=False))
    desc = app.desc["route_belt"]
    assert "0.3.8" in desc and "planning time" in desc
