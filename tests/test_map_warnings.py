"""Offline tests for map_warnings' detail modes, group paging and area filter
(mod 0.3.7 parameters; the default output stays the old list while short)."""

from __future__ import annotations

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from test_query_tools import reg, sent
from test_research_tools import FakeRcon, env


def ents(name: str, n: int, x0: float = 0) -> list[dict]:
    return [{"name": name, "x": x0 + i, "y": 0} for i in range(n)]


def grp(problem: str, n: int, name: str, cap: int = 60, idle: bool = False, **extra) -> dict:
    g = {"problem": problem, "count": n, "by_name": {name: n}, "entities": ents(name, min(n, cap))}
    if n > cap:
        g["more"] = n - cap
    if idle:
        g["idle"] = True
    g.update(extra)
    return g


SMALL = {"surface": "nauvis", "entities_checked": 50, "with_problems": 3, "groups": [
    grp("no_power", 2, "assembling-machine-1"),
    grp("no_fuel", 1, "burner-mining-drill"),
    grp("waiting_for_source_items", 1, "inserter", cap=20, idle=True),
]}

BIG = {"surface": "nauvis", "entities_checked": 900, "with_problems": 403, "groups": [
    grp("no_power", 400, "assembling-machine-2"),
    grp("no_fuel", 3, "boiler"),
    grp("waiting_for_source_items", 30, "inserter", cap=20, idle=True),
]}


def old_render(r: dict) -> str:
    """The pre-0.3.7 output, verbatim — detail="full" must still produce it."""
    groups = r["groups"]
    problems = [g for g in groups if not g.get("idle")]
    lines = [f"Checked {r['entities_checked']} of your force's entities on charted ground of '{r['surface']}': "
             f"{r.get('with_problems', 0)} with problems in {len(problems)} group(s)."]
    for g in problems:
        names = ", ".join(f"{n} x{cnt}" for n, cnt in sorted(g.get("by_name", {}).items(), key=lambda kv: -kv[1]))
        more = f" (+{g['more']} more)" if g.get("more") else ""
        lines.append(f"{g['problem'].replace('_', ' ')}: {g['count']} machine(s) [{names}]{more}")
        for ent in g.get("entities", []):
            lines.append(f"  {ent['name']} at ({ent['x']}, {ent['y']})")
    if not problems:
        lines.append("No machines with problems — nothing on the map is showing a warning.")
    for g in groups:
        if g.get("idle"):
            names = ", ".join(f"{n} x{cnt}" for n, cnt in sorted(g.get("by_name", {}).items(), key=lambda kv: -kv[1]))
            more = f" (+{g['more']} more)" if g.get("more") else ""
            lines.append(f"idle (no map warning, usually normal — the machine that should feed them is the real "
                         f"signal): {g['problem'].replace('_', ' ')}: {g['count']} machine(s) [{names}]{more}")
            for ent in g.get("entities", []):
                lines.append(f"  {ent['name']} at ({ent['x']}, {ent['y']})")
    return "\n".join(lines)


async def test_default_short_list_is_unchanged_and_sends_no_params():
    rcon = FakeRcon(env(data=SMALL))
    out = await reg(rcon)["map_warnings"]()
    assert sent(rcon) == ("map_warnings", {})
    assert out == old_render(SMALL)


async def test_full_is_the_old_output_even_when_long():
    rcon = FakeRcon(env(data=BIG))
    out = await reg(rcon)["map_warnings"](detail="full")
    assert sent(rcon) == ("map_warnings", {})
    assert out == old_render(BIG)


async def test_default_long_list_is_shortened_with_hints():
    rcon = FakeRcon(env(data=BIG))
    out = await reg(rcon)["map_warnings"]()
    lines = out.splitlines()
    assert "403 with problems in 2 group(s)" in lines[0]
    assert "shortened to the nearest 5 per group" in lines[1] and 'detail="full"' in lines[1]
    assert "no power: 400 machine(s) [assembling-machine-2 x400]" in out
    assert out.count("assembling-machine-2 at") == 5
    assert '(+395 more: map_warnings(group="no_power", offset=5))' in out
    assert out.count("boiler at") == 3 and 'group="no_fuel"' not in out  # all shown, no hint
    assert '(+25 more: map_warnings(group="waiting_for_source_items", offset=5))' in out
    assert len(lines) < 30


async def test_summary_has_counts_only():
    data = {**BIG, "limit": 0, "groups": [{**g, "entities": [], "more": g["count"]} for g in BIG["groups"]]}
    rcon = FakeRcon(env(data=data))
    out = await reg(rcon)["map_warnings"](detail="summary")
    assert sent(rcon) == ("map_warnings", {"limit": 0})
    assert " at (" not in out and "more" not in out
    assert "no power: 400 machine(s)" in out and "no fuel: 3 machine(s)" in out and "idle (" in out
    assert 'map_warnings(group="<problem>")' in out


async def test_summary_works_against_an_old_mod_that_ignores_limit():
    rcon = FakeRcon(env(data=BIG))
    out = await reg(rcon)["map_warnings"](detail="summary")
    assert " at (" not in out and "no power: 400 machine(s)" in out


async def test_group_pages_positions():
    g = grp("no_power", 400, "assembling-machine-2")
    g["entities"], g["offset"], g["more"] = ents("assembling-machine-2", 50, 100), 100, 250
    data = {"surface": "nauvis", "entities_checked": 900, "with_problems": 403, "group": "no_power",
            "limit": 50, "groups": [g], "others": {"no_fuel": 3, "waiting_for_source_items": 30}}
    rcon = FakeRcon(env(data=data))
    out = await reg(rcon)["map_warnings"](group="No Power", offset=100, limit=50)
    assert sent(rcon) == ("map_warnings", {"group": "no_power", "offset": 100, "limit": 50})
    assert "no power: 400 machine(s) [assembling-machine-2 x400]; positions 101–150, nearest first:" in out
    assert out.count(" at (") == 50
    assert '(+250 more: map_warnings(group="no_power", offset=150))' in out
    assert "Other groups: waiting for source items 30, no fuel 3" in out


async def test_group_idle_alias_and_default_page():
    data = {"surface": "nauvis", "entities_checked": 9, "with_problems": 0, "group": "waiting_for_source_items",
            "limit": 60, "groups": [grp("waiting_for_source_items", 2, "inserter", idle=True)], "others": []}
    rcon = FakeRcon(env(data=data))
    out = await reg(rcon)["map_warnings"](group="idle")
    assert sent(rcon) == ("map_warnings", {"group": "waiting_for_source_items", "limit": 60})
    assert "positions 1–2" in out and "Other groups" not in out


async def test_group_unknown_says_so():
    data = {"surface": "nauvis", "entities_checked": 9, "with_problems": 3, "group": "no_fluid",
            "limit": 60, "groups": [], "others": {"no_power": 3}}
    out = await reg(FakeRcon(env(data=data)))["map_warnings"](group="no_fluid")
    assert "No machines in group 'no_fluid'." in out and "Other groups: no power 3" in out


async def test_group_against_an_old_mod_pages_the_capped_list():
    rcon = FakeRcon(env(data=BIG), env(data=BIG))
    out = await reg(rcon)["map_warnings"](group="no_power", offset=10, limit=20)
    assert "positions 11–30" in out and out.count(" at (") == 20
    assert '(+370 more: map_warnings(group="no_power", offset=30))' in out
    assert "Other groups: waiting for source items 30, no fuel 3" in out
    out = await reg(rcon)["map_warnings"](group="no_power", offset=40, limit=60)
    assert "positions 41–60" in out and "older than 0.3.7" in out


async def test_area_and_by_area():
    g = grp("no_power", 3, "lab", cells=[{"x1": 0, "y1": -64, "x2": 64, "y2": 0, "count": 3}])
    data = {"surface": "nauvis", "entities_checked": 10, "with_problems": 3, "cell": 64,
            "area": {"x1": -50, "y1": -50, "x2": 50, "y2": 50, "shape": "circle", "center": {"x": 0, "y": 0}, "radius": 50},
            "groups": [g]}
    rcon = FakeRcon(env(data=data))
    out = await reg(rcon)["map_warnings"](x=0, y=0, radius=50, by_area=64)
    assert sent(rcon) == ("map_warnings", {"x": 0, "y": 0, "radius": 50, "cell": 64})
    assert "ground of 'nauvis' in 50 tiles around (0, 0): 3 with problems" in out
    assert "    x 0…64, y -64…0: 3" in out


async def test_paging_hints_keep_the_area_filter():
    area = {"x1": 0, "y1": -60, "x2": 400, "y2": 60, "shape": "rect"}
    rcon = FakeRcon(env(data={**BIG, "area": area}))
    out = await reg(rcon)["map_warnings"](x1=0, y1=-60, x2=400, y2=60)
    assert '(+395 more: map_warnings(group="no_power", offset=5, x1=0, y1=-60, x2=400, y2=60))' in out
    g = grp("no_power", 400, "assembling-machine-2")
    g["entities"], g["more"] = ents("assembling-machine-2", 60), 340
    circle = {"x1": -50.5, "y1": -50, "x2": 49.5, "y2": 50, "shape": "circle",
              "center": {"x": -0.5, "y": 0}, "radius": 50}
    data = {"surface": "nauvis", "entities_checked": 900, "with_problems": 400, "group": "no_power",
            "limit": 60, "groups": [g], "others": {}, "area": circle}
    out = await reg(FakeRcon(env(data=data)))["map_warnings"](group="no_power", x=-0.5, y=0, radius=50)
    assert '(+340 more: map_warnings(group="no_power", offset=60, x=-0.5, y=0, radius=50))' in out
    summary = {**BIG, "limit": 0, "area": circle,
               "groups": [{**gg, "entities": [], "more": gg["count"]} for gg in BIG["groups"]]}
    out = await reg(FakeRcon(env(data=summary)))["map_warnings"](detail="summary", x=-0.5, y=0, radius=50)
    assert 'map_warnings(group="<problem>", x=-0.5, y=0, radius=50)' in out


async def test_group_wins_over_summary_and_returns_positions():
    g = grp("no_fuel", 3, "boiler")
    data = {"surface": "nauvis", "entities_checked": 9, "with_problems": 3, "group": "no_fuel",
            "limit": 60, "groups": [g], "others": {}}
    rcon = FakeRcon(env(data=data))
    out = await reg(rcon)["map_warnings"](detail="summary", group="no_fuel")
    assert sent(rcon) == ("map_warnings", {"group": "no_fuel", "limit": 60})
    assert out.count("boiler at") == 3
    assert "detail is ignored with group" in T.MAP_WARNINGS_DETAIL_HELP


async def test_area_and_by_area_need_mod_037():
    with pytest.raises(ToolError, match="0.3.7"):
        await reg(FakeRcon(env(data=SMALL)))["map_warnings"](x=0, y=0, radius=50)
    with pytest.raises(ToolError, match="0.3.7"):
        await reg(FakeRcon(env(data=SMALL)))["map_warnings"](by_area=64)


def test_group_names_normalise():
    assert T.warn_group_name("No-Power") == "no_power"
    assert T.warn_group_name(" idle ") == "waiting_for_source_items"


def test_map_warnings_stays_ungated():
    # The old mod still answers the default and summary modes; only the new
    # parameters need 0.3.7 and say so themselves.
    assert "map_warnings" not in T.TOOL_MIN_MOD
