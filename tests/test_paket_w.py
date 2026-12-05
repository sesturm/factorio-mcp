"""Offline tests for Paket W (mod 0.3.5): vehicle combat parameters on fight
and defend_area, armor-grid equipment in equip, service_vehicle,
set_chest_limit, set_logistic_request and set_inserter_filter."""

from __future__ import annotations

import json

import pytest
from mcp.server.mcpserver.exceptions import ToolError

from factorio_mcp import tools as T
from factorio_mcp.bridge import Bridge
from test_query_tools import sent
from test_research_tools import FakeApp, FakeGame, FakeRcon, env


class QueueGame(FakeGame):
    queue = None


def reg(rcon):
    app = FakeApp()
    T.register(app, QueueGame(Bridge(rcon, "agent"), inbox=False))
    return app.registry


def queued(job_id=5):
    return env(data={"task_id": job_id})


def task_of(rcon) -> dict:
    method, p = sent(rcon)
    assert method == "enqueue"
    return p["task"]


NEW_JOBS = ["service_vehicle", "set_chest_limit", "set_logistic_request", "set_inserter_filter"]


def test_new_jobs_are_gated_to_mod_035():
    for name in NEW_JOBS:
        assert T.TOOL_MIN_MOD[name] == (0, 3, 5), name


async def test_fight_passes_vehicle_weapon_and_wider_radius():
    rcon = FakeRcon(queued())
    out = await reg(rcon)["fight"](x=560, y=-200, radius=50, vehicle_weapon="cannon", flee_below=0.4)
    t = task_of(rcon)
    assert t["type"] == "fight" and t["radius"] == 50 and t["vehicle_weapon"] == "cannon" and t["flee_below"] == 0.4
    assert "queued" in out


async def test_defend_area_passes_vehicle_weapon():
    rcon = FakeRcon(queued())
    await reg(rcon)["defend_area"](radius=20, vehicle_weapon="machine-gun")
    assert task_of(rcon)["vehicle_weapon"] == "machine-gun"


async def test_equip_armor_equipment_reports_grid():
    rcon = FakeRcon(env(data={"armor": "modular-armor", "ammo": {}, "gun": None,
                              "placed_equipment": {"energy-shield-equipment": 2, "solar-panel-equipment": 1},
                              "equipment_notes": ["solar-panel-equipment: no free room in the grid after 1"],
                              "grid": {"width": 5, "height": 5, "equipment": {"energy-shield-equipment": 2,
                                                                              "solar-panel-equipment": 1},
                                       "shield": 0, "max_shield": 100, "battery_mj": 0, "battery_capacity_mj": 0,
                                       "solar_kw": 30}}))
    out = await reg(rcon)["equip"](armor_equipment={"energy-shield-equipment": 2, "solar-panel-equipment": 4})
    method, p = sent(rcon)
    assert method == "equip" and p["armor_equipment"] == {"energy-shield-equipment": 2, "solar-panel-equipment": 4}
    assert "Placed in the armor grid: energy-shield-equipment x2, solar-panel-equipment x1" in out
    assert "no free room" in out
    assert "Grid 5x5: energy-shield-equipment x2, solar-panel-equipment x1; shield 0/100" in out


async def test_service_vehicle_task():
    rcon = FakeRcon(queued())
    await reg(rcon)["service_vehicle"](fuel={"coal": 50}, ammo={"cannon-shell": 30})
    t = task_of(rcon)
    assert t == {"type": "service_vehicle", "fuel": {"coal": 50}, "ammo": {"cannon-shell": 30}, "repair": True}
    rcon = FakeRcon(queued())
    await reg(rcon)["service_vehicle"](x=585, y=-262, repair=True)
    assert task_of(rcon)["target"] == {"x": 585, "y": -262}


async def test_service_vehicle_needs_something_to_do():
    with pytest.raises(ToolError, match="fuel, ammo and/or repair"):
        await reg(FakeRcon())["service_vehicle"](repair=False)


async def test_set_chest_limit_task():
    rcon = FakeRcon(queued())
    await reg(rcon)["set_chest_limit"](7.5, 2.5, slots=10)
    assert task_of(rcon) == {"type": "set_chest_limit", "target": {"x": 7.5, "y": 2.5}, "slots": 10}
    rcon = FakeRcon(queued())
    await reg(rcon)["set_chest_limit"](7.5, 2.5)
    assert "slots" not in task_of(rcon)


async def test_set_logistic_request_task():
    rcon = FakeRcon(queued())
    await reg(rcon)["set_logistic_request"](
        requests=[T.LogisticRequest(item="iron-plate", min=200), T.LogisticRequest(item="coal", min=50, max=100)],
        x=0.5, y=6.5, request_from_buffers=True)
    t = task_of(rcon)
    assert t["type"] == "set_logistic_request" and t["target"] == {"x": 0.5, "y": 6.5}
    assert t["requests"] == [{"item": "iron-plate", "min": 200}, {"item": "coal", "min": 50, "max": 100}]
    assert t["request_from_buffers"] is True and "clear" not in t
    rcon = FakeRcon(queued())
    await reg(rcon)["set_logistic_request"](clear=True)
    t = task_of(rcon)
    assert t["clear"] is True and "target" not in t and t["requests"] == []


async def test_set_logistic_request_needs_requests_or_clear():
    with pytest.raises(ToolError, match="requests"):
        await reg(FakeRcon())["set_logistic_request"]()


async def test_set_inserter_filter_task():
    rcon = FakeRcon(queued())
    await reg(rcon)["set_inserter_filter"](3.5, 3.5, items=["coal"], mode="blacklist")
    assert task_of(rcon) == {"type": "set_inserter_filter", "target": {"x": 3.5, "y": 3.5}, "items": ["coal"],
                             "mode": "blacklist"}
