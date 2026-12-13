"""#45: the fight/defend_area descriptions tie the friendly-fire guard to the mod version that has it."""

from __future__ import annotations

from test_drive import reg
from test_research_tools import FakeRcon


def test_fight_description_qualifies_friendly_fire_guard_by_mod_version():
    desc = reg(FakeRcon()).descriptions["fight"]
    guard = desc.index("never fires where a shot would hit our own entities")
    assert "Mod 0.3.8+" in desc[:guard] and "older mods fire on range alone" in desc[:guard]


def test_defend_area_description_says_it_holds_fire():
    desc = reg(FakeRcon()).descriptions["defend_area"]
    assert "mod 0.3.8+" in desc and "holds fire and says so once" in desc


def test_defend_area_description_says_unsuppliable_service_is_passed_over():
    """#84: a turret without fitting ammo (or a target out of reach) no longer blocks the repairs."""
    desc = reg(FakeRcon()).descriptions["defend_area"]
    assert "mod 0.5.0+" in desc and "ammo it takes" in desc and "passed over" in desc
