"""look_around's ground-fire line (#96): a character standing in spitter acid
gets a HAZARD line, nearby puddles a count with the nearest, and a scan that
couldn't be read says so instead of staying silent."""

from factorio_mcp.format import state


def base(**over):
    s = {"companion": {"name": "Tim", "position": {"x": 0.5, "y": 0.5}, "health": 120, "inventory": {},
                       "queue_length": 0},
         "enemies": {"spawners": 0}}
    s.update(over)
    return s


def test_standing_in_acid_is_a_hazard_line():
    text = state(base(hazards={
        "radius": 8, "count": 3, "nearest_distance": 0,
        "standing_in": {"name": "acid-splash-fire-spitter-small", "label": "spitter acid", "x": 0.5, "y": 0.5},
        "fires": [{"name": "acid-splash-fire-spitter-small", "label": "spitter acid", "x": 0.5, "y": 0.5, "distance": 0},
                  {"name": "acid-splash-fire-spitter-small", "label": "spitter acid", "x": 3, "y": 0.5, "distance": 2.5},
                  {"name": "acid-splash-fire-worm-small", "label": "worm acid", "x": 5, "y": 0.5, "distance": 4.5}]}))
    assert "HAZARD: standing in spitter acid at (0.5, 0.5); 3 acid puddles within 8 tiles." in text


def test_nearby_puddles_without_standing_in_them():
    text = state(base(hazards={
        "radius": 8, "count": 2, "nearest_distance": 2.5,
        "fires": [{"name": "acid-splash-fire-spitter-small", "label": "spitter acid", "x": 3, "y": 0.5, "distance": 2.5},
                  {"name": "acid-splash-fire-spitter-small", "label": "spitter acid", "x": 6, "y": 0.5, "distance": 5.5}]}))
    assert "Acid puddles within 8 tiles: 2 (nearest 2.5 tiles, spitter acid at (3, 0.5))." in text
    assert "HAZARD" not in text


def test_flames_are_ground_fire_not_acid():
    text = state(base(hazards={
        "radius": 8, "count": 2, "nearest_distance": 1.5,
        "fires": [{"name": "fire-flame", "label": "fire", "x": 2, "y": 0.5, "distance": 1.5},
                  {"name": "acid-splash-fire-spitter-small", "label": "spitter acid", "x": 6, "y": 0.5, "distance": 5.5}]}))
    assert "Ground fires within 8 tiles: 2 (nearest 1.5 tiles, fire at (2, 0.5))." in text


def test_one_puddle_is_singular():
    text = state(base(hazards={
        "radius": 8, "count": 1, "nearest_distance": 0,
        "standing_in": {"name": "acid-splash-fire-spitter-small", "label": "spitter acid", "x": 0.5, "y": 0.5},
        "fires": [{"name": "acid-splash-fire-spitter-small", "label": "spitter acid", "x": 0.5, "y": 0.5, "distance": 0}]}))
    assert "HAZARD: standing in spitter acid at (0.5, 0.5); 1 acid puddle within 8 tiles." in text


def test_unreadable_scan_is_reported():
    text = state(base(hazards={"radius": 8, "unreadable": "the ground couldn't be scanned for fire"}))
    assert "Ground fire within 8 tiles: unknown (the ground couldn't be scanned for fire)." in text


def test_no_hazards_no_line():
    text = state(base())
    assert "HAZARD" not in text and "puddle" not in text and "Ground fire" not in text


def test_felt_fire_without_a_puddle_centre_nearby():
    text = state(base(hazards={
        "radius": 8, "count": 0, "fires": [],
        "standing_in": {"name": "acid-splash-fire-spitter-small", "label": "spitter acid", "x": 0.5, "y": 0.5,
                        "felt": True}}))
    assert "HAZARD: taking spitter acid damage where you stand (0.5, 0.5)." in text
    assert "0 ground fires" not in text


def test_instructions_say_drivers_dont_step_out():
    from factorio_mcp.server import INSTRUCTIONS
    flat = " ".join(INSTRUCTIONS.split())
    assert "A character in a vehicle doesn't step out" in flat


def test_instructions_say_idle_characters_step_out_too():
    from factorio_mcp.server import INSTRUCTIONS
    flat = " ".join(INSTRUCTIONS.split())
    assert "A character without a job steps out the same way" in flat
    assert '"while idle"' in flat and "step_out_refused" in flat
    assert "never walks back by itself" in flat
    assert "with the reason once" in flat and "keeps trying every second" in flat


def test_standing_in_a_fire_whose_position_is_unknown():
    text = state(base(hazards={
        "radius": 8, "count": 1, "position_unknown": 1,
        "standing_in": {"name": "fire-flame", "label": "fire", "position_unknown": True},
        "fires": [{"name": "fire-flame", "label": "fire", "position_unknown": True}]}))
    assert "HAZARD: standing in fire (position unknown); 1 ground fire within 8 tiles." in text
    assert "None" not in text


def test_nearby_fire_with_unknown_position_never_claims_a_distance():
    text = state(base(hazards={
        "radius": 8, "count": 2, "position_unknown": 1, "nearest_distance": 3.5,
        "fires": [{"name": "fire-flame", "label": "fire", "x": 4, "y": 0.5, "distance": 3.5},
                  {"name": "fire-flame", "label": "fire", "position_unknown": True}]}))
    assert "Ground fires within 8 tiles: 2 (1 at an unknown position; nearest known 3.5 tiles, fire at (4, 0.5))." in text
    assert "None" not in text and "nearest 0" not in text


def test_only_unknown_positions():
    text = state(base(hazards={
        "radius": 8, "count": 1, "position_unknown": 1,
        "fires": [{"name": "fire-flame", "label": "fire", "position_unknown": True}]}))
    assert "Ground fire within 8 tiles: 1 (position unknown)." in text
    assert "None" not in text and "nearest" not in text


def test_instructions_say_a_low_health_fight_retreats_instead():
    from factorio_mcp import server

    flat = " ".join(server.INSTRUCTIONS.split())
    assert "nor does a fight at low health (it retreats)" in flat
