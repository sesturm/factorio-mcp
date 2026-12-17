"""Hand-outs come from the main inventory only (#64), enforced from mod 0.5.0:
the tool descriptions qualify that promise for older mods, which may still
take from the ammo slots (no hard gate, the tools themselves are older)."""

from __future__ import annotations

import pytest

from test_drive import reg
from test_research_tools import FakeRcon


@pytest.mark.parametrize("tool", ["insert_items", "service_vehicle", "keep_fueled"])
def test_main_inventory_promise_names_mod_version(tool):
    desc = reg(FakeRcon()).descriptions[tool]
    assert "main inventory" in desc
    assert "mod 0.5.0+" in desc
    assert "older mods may also take from" in desc


def test_defend_area_turret_ammo_promise_is_under_its_mod_note():
    # older defend_area already counted the main inventory and removed from it
    # first, so only the 0.5.0 note applies
    desc = reg(FakeRcon()).descriptions["defend_area"]
    on_foot = desc.index("On foot, mod 0.5.0+:")
    assert desc.index("your gun's own ammo is never handed out") > on_foot
