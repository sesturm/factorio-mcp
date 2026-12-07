"""drive_to never rams own buildings (#5): the tool says so, and the task
it queues is unchanged (the route and the guard live in the mod)."""

from __future__ import annotations

import re
from pathlib import Path

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_paket_w import QueueGame, queued, task_of
from test_research_tools import FakeApp, FakeRcon


class DescApp(FakeApp):
    def __init__(self):
        super().__init__()
        self.descriptions = {}

    def tool(self, name=None, description=None):
        self.descriptions[name] = description
        return super().tool(name=name, description=description)


def reg(rcon):
    app = DescApp()
    T.register(app, QueueGame(Bridge(rcon, "agent"), inbox=False))
    return app


async def test_drive_to_task():
    rcon = FakeRcon(queued())
    await reg(rcon).registry["drive_to"](x=10, y=-20, arrive_within=4)
    assert task_of(rcon) == {"type": "drive_to", "target": {"x": 10, "y": -20}, "arrive_within": 4}


def test_drive_to_description_promises_no_ramming():
    app = reg(FakeRcon())
    desc = app.descriptions["drive_to"]
    assert "keeps clear of your buildings" in desc and "Never rams your own buildings" in desc


def test_drive_to_description_qualifies_mod_version_and_short_hops():
    desc = reg(FakeRcon()).descriptions["drive_to"]
    assert "mod 0.3.7" in desc  # older mods steer straight without the guard
    assert "within 12 tiles" in desc  # no route: a short hop is still driven directly


def test_drive_to_description_explains_the_way_out_of_a_base():
    desc = reg(FakeRcon()).descriptions["drive_to"]
    assert "short guarded leg out" in desc  # #47: out of a built-up area first
    assert "backing up if the way lies behind" in desc
    assert "nearest open spot" in desc  # a built-over goal
    assert "mod 0.3.8" in desc


def _lua_constant(name: str) -> int:
    src = (Path(__file__).resolve().parents[1] / "mod" / "factorio-mcp" / "scripts" / "actions" / "drive.lua").read_text()
    m = re.search(rf"^local {name} = (\d+)", src, re.M)
    assert m, f"{name} not found in drive.lua"
    return int(m.group(1))


def test_drive_to_description_explains_shunting():
    """#59: corners tighter than the turning circle are taken by shunting,
    with limits the agent can plan around, from mod 0.4.0 on."""
    desc = reg(FakeRcon()).descriptions["drive_to"]
    assert "shunting" in desc
    assert f"at most {T.SHUNT_MAX_PER_CORNER} moves per corner" in desc
    assert f"{T.SHUNT_MAX_PER_DRIVE} per drive" in desc
    assert "Shunting needs mod 0.4.0" in desc
    assert T.DRIVE_SHUNT_MIN_MOD == (0, 4, 0)


def test_shunting_limits_agree_with_the_mod():
    assert T.SHUNT_MAX_PER_CORNER == _lua_constant("SHUNT_MAX_PER_CORNER") == 5
    assert T.SHUNT_MAX_PER_DRIVE == _lua_constant("SHUNT_MAX_PER_DRIVE") == 30
