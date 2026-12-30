"""Offline tests for the read-only query tools (mod 0.3.5): resource_report,
enemy_overview, logistic_network, find_items, trace_rail, reorder_research,
and battle_report naming every enemy strongest-first (WERKZEUG-TODO 29)."""

from __future__ import annotations

import json

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import SCAN_METHODS, Bridge
from test_research_tools import FakeApp, FakeGame, FakeRcon, env


def reg(rcon):
    app = FakeApp()
    bridge = Bridge(rcon, "agent")
    bridge.notes_supported = True  # a 0.4.0 game: action requests carry the call's note (#62)
    game = FakeGame(bridge, inbox=False)
    game.mod_version = (0, 4, 0)
    T.register(app, game)
    return app.registry


def sent(rcon) -> tuple[str, dict]:
    cmd = rcon.commands[-1]
    method = cmd.split('"rpc","', 1)[1].split('"', 1)[0]
    start = cmd.index("{\\\"")
    raw = cmd[start:cmd.rindex("}") + 1]
    p = json.loads(raw.replace('\\"', '"'))
    p.pop("companion", None)
    p.pop("session", None)
    assert p.pop("async", False) == (method in SCAN_METHODS)  # long queries may be answered over several ticks
    return method, p  # with "pending" when the request carried a note (#62): reads never do


QUERY_TOOLS = ["resource_report", "enemy_overview", "logistic_network", "find_items", "trace_rail", "reorder_research"]


def test_query_tools_are_gated_to_mod_035():
    for name in QUERY_TOOLS:
        assert T.TOOL_MIN_MOD[name] == (0, 3, 5), name
    assert set(QUERY_TOOLS) <= set(T.gated_tools(QUERY_TOOLS, (0, 3, 4)))
    assert T.gated_tools(QUERY_TOOLS, (0, 3, 5)) == []


# ----------------------------------------------------------- resource_report

RES = {
    "area": {"x1": 552, "y1": -310, "x2": 632, "y2": -230, "shape": "circle", "center": {"x": 592, "y": -270}, "radius": 40},
    "known_chunks": 9, "unknown_chunks": 0, "more": 0,
    "you": {"x": 0, "y": 0},
    "fields": [
        {"name": "stone", "kind": "solid", "tiles": 288, "amount": 985123, "center": {"x": 592.4, "y": -270.1},
         "bbox": {"x1": 583, "y1": -280, "x2": 602, "y2": -261}, "distance": 653, "drills": 0, "cut": False},
        {"name": "crude-oil", "kind": "fluid", "tiles": 3, "wells": 3, "amount": 900000, "yield_pct": 300, "per_s": 30,
         "center": {"x": 610, "y": -240}, "bbox": {"x1": 600, "y1": -250, "x2": 620, "y2": -230}, "distance": 660,
         "drills": 2, "cut": True},
    ],
    "totals": {"stone": {"amount": 985123, "tiles": 288, "fields": 1, "kind": "solid"},
               "crude-oil": {"amount": 900000, "tiles": 3, "fields": 1, "kind": "fluid", "yield_pct": 300, "per_s": 30}},
}


async def test_resource_report_renders_fields_and_sends_the_area():
    rcon = FakeRcon(env(data=RES))
    out = await reg(rcon)["resource_report"](x=592, y=-270, radius=40, name="stone")
    method, p = sent(rcon)
    assert method == "resource_report" and p == {"x": 592, "y": -270, "radius": 40, "name": "stone"}
    assert "stone: 985,123 on 288 tiles in 1 field(s)" in out
    assert "985,123 stone on 288 tiles, centre (592.4, -270.1), x 583…602, y -280…-261, 653 tiles from you, no drills of ours" in out
    assert "3 well(s), yield 300% (≈30/s at mining speed 1)" in out and "2 drill(s) of ours" in out
    assert "continues past the area edge" in out


async def test_resource_report_needs_a_whole_rectangle():
    with pytest.raises(ToolError, match="x1, y1, x2, y2"):
        await reg(FakeRcon())["resource_report"](x1=1, y1=2)


async def test_resource_report_empty_says_so_with_fog():
    rcon = FakeRcon(env(data={**RES, "fields": [], "totals": {}, "unknown_chunks": 4}))
    out = await reg(rcon)["resource_report"]()
    assert "No resources" in out and "4 chunk(s) of the area are unexplored" in out


# ------------------------------------------------------------ enemy_overview

ENEMY = {
    "area": {"x1": 0, "y1": 0, "x2": 1, "y2": 1, "shape": "circle", "radius": 100, "center": {"x": 560, "y": -202}},
    "you": {"x": 500, "y": -200}, "evolution": 0.74, "peaceful": True, "expansion": True,
    "nests": [{
        "center": {"x": 559.5, "y": -197.5}, "bbox": {"x1": 549, "y1": -205, "x2": 575, "y2": -192},
        "spawners": [{"name": "biter-spawner", "count": 6, "type": "unit-spawner", "max_health": 350}],
        "worms": [{"name": "big-worm-turret", "count": 1, "range": 38, "max_health": 1500},
                  {"name": "small-worm-turret", "count": 4, "range": 25, "max_health": 200}],
        "units": [{"name": "big-biter", "count": 16, "max_health": 375}, {"name": "medium-biter", "count": 6, "max_health": 75}],
        "unit_count": 22, "units_visible": True, "worm_range_max": 38,
        "distance_character": 60, "distance_spawn": 594,
        "nearest_own": {"name": "gun-turret", "x": 558, "y": -215, "distance": 17},
    }, {
        "center": {"x": 700, "y": -200}, "bbox": {"x1": 700, "y1": -200, "x2": 700, "y2": -200},
        "spawners": [{"name": "biter-spawner", "count": 1}], "worms": [], "units": [], "unit_count": 0,
        "units_visible": False, "distance_character": 200, "distance_spawn": 728,
    }],
    "more_nests": 0, "roaming": [{"center": {"x": 520, "y": -100}, "count": 5, "distance_character": 102,
                                  "units": [{"name": "big-biter", "count": 5}]}],
    "worm_ranges": {"big-worm-turret": 38, "small-worm-turret": 25},
    "weapons": [{"name": "gun-turret", "range": 18}, {"name": "laser-turret", "range": 24}, {"name": "tank-cannon", "range": 30}],
}


async def test_enemy_overview_renders_nests_sizes_and_ranges():
    rcon = FakeRcon(env(data=ENEMY))
    out = await reg(rcon)["enemy_overview"](x=560, y=-202, radius=100)
    method, p = sent(rcon)
    assert method == "enemy_overview" and p == {"x": 560, "y": -202, "radius": 100}
    assert "Evolution 0.74, peaceful mode ON, expansion on." in out
    assert "nest at (559.5, -197.5)" in out and "60 tiles from you, 594 from spawn" in out
    assert "spawners: 6x biter-spawner" in out
    assert "worms: 1x big-worm-turret (range 38), 4x small-worm-turret (range 25)" in out
    assert "units: 16x big-biter, 6x medium-biter" in out
    assert "nearest of ours: gun-turret at (558, -215), 17 tiles" in out
    assert "units: not in view" in out
    assert "roaming: 5 unit(s) at (520, -100), 102 tiles from you: 5x big-biter" in out
    assert "big-worm-turret 38 — outranges gun-turret (18), laser-turret (24), tank-cannon (30)" in out
    assert "small-worm-turret 25 — outranges gun-turret (18); laser-turret (24) is 1 short" not in out
    assert "small-worm-turret 25 — outranges gun-turret (18), laser-turret (24)" in out


async def test_battle_report_lists_every_name_strongest_first():
    data = {"surface": "nauvis", "tick": 5, "enemy_clusters": [{
        "count": 22, "center": {"x": 558, "y": -198}, "types": {"unit": 16, "unit-spawner": 6},
        "top_names": ["6x biter-spawner", "16x big-biter", "2x small-biter"],
        "names": [{"name": "biter-spawner", "count": 6, "type": "unit-spawner"},
                  {"name": "big-biter", "count": 16, "type": "unit"}, {"name": "small-biter", "count": 2, "type": "unit"}],
        "nearest": {"name": "gun-turret", "distance": 17}}], "more_clusters": 3}
    out = await reg(FakeRcon(env(data=data)))["battle_report"]()
    assert "(6x biter-spawner, 16x big-biter, 2x small-biter)" in out
    assert "+3 more cluster(s)" in out


# ---------------------------------------------------------- logistic_network

LOGI = {"surface": "nauvis", "more": 0, "networks": [{
    "id": 2, "cells": 11, "roboports": 10, "mobile_cells": 1, "area": {"x1": -10, "y1": -68, "x2": 271, "y2": -6},
    "construction": {"all": 263, "available": 250}, "logistic": {"all": 0, "available": 0},
    "storage": {"storage": {"chests": 8, "total": 350, "items": {"iron-plate": 300, "copper-cable": 50}},
                "requester": {"chests": 1, "total": 10, "items": {"iron-gear-wheel": 10}}},
    "requests": [{"item": "iron-gear-wheel", "requested": 100, "have": 10, "incoming": 30, "missing": 60, "requesters": 1,
                  "in_network": 0, "owners": [{"name": "requester-chest", "x": 8.5, "y": 4.5}]}],
    "requesters": 1, "more_requests": 0,
}]}


async def test_logistic_network_renders_robots_storage_requests():
    rcon = FakeRcon(env(data=LOGI))
    out = await reg(rcon)["logistic_network"]()
    method, p = sent(rcon)
    assert method == "logistic_network" and p == {}
    assert "Network #2: 10 roboport(s) (+1 personal), roboports x -10…271, y -68…-6" in out
    assert "construction robots 263 (250 idle), logistic robots 0 (0 idle)" in out
    assert "storage: 8 chest(s), 350 item(s): iron-plate 300, copper-cable 50" in out
    assert "iron-gear-wheel: 60 missing of 100 (have 10, 30 on the way; network stock 0) — requester-chest (8.5, 4.5)" in out


async def test_logistic_network_at_a_point():
    rcon = FakeRcon(env(data={**LOGI, "at": {"x": 3, "y": 4}}))
    await reg(rcon)["logistic_network"](x=3, y=4)
    assert sent(rcon)[1] == {"x": 3, "y": 4}


# ----------------------------------------------------------------- find_items

FIND = {"item": "uranium-238", "total": 1543, "searched": 900, "place_count": 6, "more": 0,
        "by_kind": {"wagon": 1000, "chest": 520, "belt": 12, "machine_output": 7, "ground": 1, "inserter": 1},
        "places": [
            {"kind": "wagon", "name": "cargo-wagon", "x": 300, "y": 5, "count": 1000},
            {"kind": "chest", "name": "steel-chest", "x": 92.5, "y": 18.5, "count": 500},
            {"kind": "belt", "name": "transport-belt", "x": 71.5, "y": 10.5, "count": 12, "tiles": 3,
             "bbox": {"x1": 70.5, "y1": 10.5, "x2": 72.5, "y2": 10.5}},
            {"kind": "machine_output", "name": "centrifuge", "x": 80.5, "y": 10.5, "count": 7},
            {"kind": "character", "name": "character", "x": 1, "y": 1, "count": 3, "owner": "Codex"},
        ]}


async def test_find_items_lists_biggest_places_first():
    rcon = FakeRcon(env(data=FIND))
    out = await reg(rcon)["find_items"]("uranium-238")
    method, p = sent(rcon)
    assert method == "find_items" and p == {"name": "uranium-238"}
    assert out.startswith("uranium-238: 1,543 in 6 place(s)")
    assert "wagon 1,000, chest 520, belt 12, machine output 7" in out
    assert "1,000 in cargo-wagon at (300, 5)" in out
    assert "12 on belts, 3 tile(s) x 70.5…72.5, y 10.5…10.5 (transport-belt)" in out
    assert "7 in centrifuge output at (80.5, 10.5)" in out
    assert "3 in character Codex at (1, 1)" in out


async def test_find_items_none_found_and_area():
    rcon = FakeRcon(env(data={**FIND, "total": 0, "places": [], "by_kind": {}, "place_count": 0,
                              "area": {"x1": 0, "y1": 0, "x2": 10, "y2": 10, "shape": "rect"}}))
    out = await reg(rcon)["find_items"]("uranium-238", x1=0, y1=0, x2=10, y2=10)
    assert sent(rcon)[1] == {"name": "uranium-238", "x1": 0, "y1": 0, "x2": 10, "y2": 10}
    assert "No uranium-238 found" in out


# ----------------------------------------------------------------- trace_rail

TRACE = {"start": {"name": "straight-rail", "x": 5, "y": 1}, "pieces": 5, "counts": {"straight-rail": 5},
         "bbox": {"x1": 1, "y1": 1, "x2": 9, "y2": 1},
         "ends": [{"x": 0, "y": 1, "rail": "straight-rail", "rail_x": 1, "rail_y": 1},
                  {"x": 10, "y": 1, "rail": "straight-rail", "rail_x": 9, "rail_y": 1,
                   "gap": {"rail": "straight-rail", "x": 15, "y": 1, "distance": 5}}],
         "branches": [{"x": 5, "y": 1, "ways": 2}], "stops": [{"name": "Erz West", "x": 1, "y": 3}],
         "signals": 1, "chain_signals": 0,
         "trains": [{"id": 7, "state": "wait_station", "cars": 2, "x": 5, "y": 1, "station": "Erz West"}]}


async def test_trace_rail_renders_ends_gaps_stops_trains():
    rcon = FakeRcon(env(data=TRACE))
    out = await reg(rcon)["trace_rail"](5, 1)
    assert sent(rcon) == ("trace_rail", {"x": 5, "y": 1})
    assert "5 rail piece(s) (5 x straight-rail), x 1…9, y 1…1" in out
    assert "open end at (10, 1) (straight-rail at (9, 1)) — GAP: straight-rail at (15, 1), 5 tiles away" in out
    assert "branch at (5, 1): 2 ways" in out
    assert "train stops: Erz West (1, 3)" in out
    assert "signals: 1 rail signal(s), 0 chain signal(s)" in out
    assert "train #7 (2 car(s)) at (5, 1): wait station at Erz West" in out


# ----------------------------------------------------------- reorder_research

async def test_reorder_research_sends_queue_and_reports():
    rcon = FakeRcon(env(data={"queue": ["logistics-2", "steel-processing"], "current": "logistics-2",
                              "kept_current": "logistics-2", "removed": ["oil-processing"]}))
    out = await reg(rcon)["reorder_research"](["steel-processing"])
    method, p = sent(rcon)
    assert p.pop("pending")["tool"] == "reorder_research"  # an action: it carries the call's note (#62)
    assert (method, p) == ("reorder_research", {"queue": ["steel-processing"]})
    assert "Research queue now: logistics-2, steel-processing." in out
    assert "logistics-2 is in progress and stays first" in out
    assert "Removed from the queue: oil-processing." in out


async def test_reorder_research_refusal_is_a_tool_error():
    rcon = FakeRcon(env(error="reorder_research refused, nothing changed:\n  nope: unknown technology"))
    with pytest.raises(ToolError, match="nope: unknown technology"):
        await reg(rcon)["reorder_research"](["nope"])
