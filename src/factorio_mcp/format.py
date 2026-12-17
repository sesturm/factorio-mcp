"""Plain-text formatting of game data for the model (ported from Agentic-Factorio's
TypeScript formatters). Compact, token-friendly, no advice."""

from __future__ import annotations

import re
from typing import Any

from .bridge import as_list

DIR_NAMES = {0: "north", 1: "north-northeast", 2: "northeast", 3: "east-northeast", 4: "east", 5: "east-southeast",
             6: "southeast", 7: "south-southeast", 8: "south", 9: "south-southwest", 10: "southwest",
             11: "west-southwest", 12: "west", 13: "west-northwest", 14: "northwest", 15: "north-northwest"}


def num(n: float | int) -> str:
    if isinstance(n, float) and not n.is_integer():
        return f"{n:,.2f}"
    return f"{int(n):,}"


def items_text(d: dict[str, Any] | None) -> str:
    entries = list((d or {}).items())
    return ", ".join(f"{n} x{q}" for n, q in entries)


def dir_name(d: int) -> str:
    return DIR_NAMES.get(d, f"direction {d}")


def hazard_line(hz: dict[str, Any]) -> str:
    """Damaging ground fire around the character (get_state "hazards", mod 0.5.0+)."""
    radius = hz.get("radius", 8)
    if hz.get("unreadable"):
        return f"Ground fire within {radius} tiles: unknown ({hz['unreadable']})."
    fires = as_list(hz.get("fires"))
    n = int(hz.get("count", len(fires)) or 0)
    # "acid" only when every fire is listed and is acid (the list is capped)
    acid = bool(fires) and n == len(fires) and all("acid" in str(f.get("label", "")) for f in fires)
    noun = ("acid puddle" if acid else "ground fire") + ("" if n == 1 else "s")
    st = hz.get("standing_in")

    def at(f: dict[str, Any]) -> str:
        # a fire whose position couldn't be read gets no made-up coordinates
        return "(position unknown)" if f.get("x") is None else f"at ({f.get('x')}, {f.get('y')})"

    if st and st.get("felt"):
        # hurt by a fire right here, no puddle centre close by (a fed puddle burns wide)
        around = f"; {n} {noun} within {radius} tiles" if n else ""
        return f"HAZARD: taking {st.get('label')} damage where you stand ({st.get('x')}, {st.get('y')}){around}."
    if st:
        return f"HAZARD: standing in {st.get('label')} {at(st)}; {n} {noun} within {radius} tiles."
    unknown = int(hz.get("position_unknown") or 0)
    near = next((f for f in fires if f.get("x") is not None), None)
    head = f"{noun[0].upper()}{noun[1:]} within {radius} tiles: {n}"
    if near is None:
        return f"{head} (position unknown)."
    where = f"{near.get('label')} {at(near)}"
    if unknown:
        return f"{head} ({unknown} at an unknown position; nearest known {hz.get('nearest_distance')} tiles, {where})."
    return f"{head} (nearest {hz.get('nearest_distance')} tiles, {where})."


def state(s: dict[str, Any]) -> str:
    lines: list[str] = []
    c = s.get("companion")
    if c:
        pos = c["position"]
        veh = f", driving a {c['vehicle']}" if c.get("vehicle") else ""
        lines.append(f"You are {c.get('name')} at ({pos['x']}, {pos['y']}), health {c.get('health')}{veh}.")
        inv = c.get("inventory") or {}
        lines.append(f"Inventory: {items_text(inv)}." if inv else "Inventory: empty.")
        eq = c.get("equipment")
        if eq:
            ammo = items_text(eq.get("ammo")) or "none"
            lines.append(f"Equipment: gun {eq.get('gun') or 'none'}; ammo {ammo}; armor {eq.get('armor') or 'none'}.")
        at = c.get("active_task")
        ql = c.get("queue_length") or 0
        if at:
            lines.append(f"Running job #{at['id']} ({at['type']}){f', {ql} queued' if ql else ''}.")
        elif ql:
            lines.append(f"{ql} job(s) queued.")
        else:
            lines.append("No jobs running.")
    others = as_list(s.get("other_characters"))
    if others:
        lines.append("Other agent characters: " + "; ".join(
            f"{o['name']} at ({o['position']['x']}, {o['position']['y']}), {o['distance']} tiles away" for o in others) + ".")
    players = as_list(s.get("players"))
    if players:
        lines.append("Players: " + "; ".join(
            f"{p['name']} at ({p['position']['x']}, {p['position']['y']}), {p['distance']} tiles away" for p in players) + ".")
    patches = as_list(s.get("resource_patches"))
    lines.append(
        "Resource patches (explored ground): " + "; ".join(
            f"{p['name']} {num(p['total_amount'])} in {p['entity_count']} tiles, center ({p['center']['x']}, {p['center']['y']}), "
            f"{round(p['distance'])} tiles away" for p in patches) + "."
        if patches else "No resource patches on explored ground in range.")
    lines.append(f"Trees in range: {s.get('trees_nearby', 0)}.")
    structures = as_list(s.get("structures"))
    if structures:
        parts = []
        for g in structures:
            st = g.get("status")
            status = (" — " + ", ".join(f"{n} {k.replace('_', ' ')}" for k, n in st.items())) if st else ""
            parts.append(f"{g['name']} x{g['count']} (nearest ({g['nearest']['x']}, {g['nearest']['y']}){status})")
        lines.append("Your force's buildings: " + "; ".join(parts) + ".")
    e = s.get("enemies")
    if e:
        if e.get("nearest_distance") is None and not e.get("spawners"):
            lines.append("No enemies in view.")
        else:
            bits = []
            if e.get("nearest_distance") is not None:
                bits.append(f"nearest {round(e['nearest_distance'])} tiles away")
            bits.append(f"{e.get('spawners', 0)} spawner(s) in view")
            lines.append("Enemies: " + ", ".join(bits) + ".")
    hz = s.get("hazards")
    if hz:
        lines.append(hazard_line(hz))
    r = s.get("research")
    if r:
        lines.append(f"Researching {r['current']} ({round(r['progress'] * 100)}%).")
    p = s.get("power")
    if p:
        bits = []
        if p.get("production_kw") is not None:
            bits.append(f"producing {num(p['production_kw'])} kW, using {num(p.get('consumption_kw', 0))} kW")
        if p.get("capacity_kw"):
            cap = p["capacity_kw"]
            used = round(100 * (p.get("production_kw") or 0) / cap) if cap else 0
            bits.append(f"capacity {num(cap)} kW from {p.get('generators')} generator(s) — {used}% in use "
                        f"(production follows demand; headroom is capacity minus production)")
        top = p.get("top_consumers_kw") or {}
        if top:
            bits.append("top consumers: " + ", ".join(f"{n} {num(kw)} kW" for n, kw in top.items()))
        if p.get("starving_machines"):
            bits.append(f"{p['starving_machines']} machine(s) short of power")
        lines.append(f"Power ({p['networks']} network(s)): " + ("; ".join(bits) or "no flow data") + ".")
    pw = s.get("power_warnings") or []
    if pw:
        lines.append("Power warnings: " + "; ".join(
            f"{w.get('signal')} ({w['detail']})" if w.get("detail") else str(w.get("signal")) for w in pw) + ".")
    prod = s.get("production_top") or {}
    if prod:
        lines.append("Top production (last minute): " + "; ".join(
            f"{n} {num(v['produced_per_min'])}/min made, {num(v['consumed_per_min'])}/min used" for n, v in prod.items()) + ".")
    if s.get("explored_chunks") is not None:
        lines.append(f"Explored chunks: {s['explored_chunks']}.")
    return "\n".join(lines)


def inspect(e: dict[str, Any]) -> str:
    parts = []
    facing = f", facing {dir_name(e['direction'])}" if e.get("direction") is not None else ""
    parts.append(f"{e['name']} ({e.get('type')}) at ({e['position']['x']}, {e['position']['y']}){facing}.")
    if e.get("note"):
        parts.append(f"NOTE: {e['note']}.")
    tr = e.get("train")
    if isinstance(tr, dict):
        n = tr.get("carriages")
        where = f"car {tr['position']} of {n}" if tr.get("position") is not None else f"{n} car(s)"
        if n == 1:
            where += " (not coupled to anything)"
        bits = [where]
        if tr.get("state"):
            bits.append(f"state {str(tr['state']).replace('_', ' ')}")
        if tr.get("manual") is not None:
            bits.append("manual" if tr["manual"] else "automatic")
        parts.append(f"Train {tr.get('id')}: " + ", ".join(bits) + ".")
    if e.get("health") is not None:
        parts.append(f"Health {e['health']}.")
    if e.get("status"):
        parts.append(f"Status: {e['status'].replace('_', ' ')}.")
    if e.get("recipe"):
        prog = f" ({round(e['crafting_progress'] * 100)}% done)" if e.get("crafting_progress") is not None else ""
        parts.append(f"Recipe: {e['recipe']}{prog}.")
    if e.get("burning"):
        parts.append(f"Burning {e['burning']} ({num(e.get('remaining_burning_kj', 0))} kJ left in it).")
    if e.get("energy_kj"):
        parts.append(f"Energy buffer: {num(e['energy_kj'])} kJ.")
    if e.get("amount") is not None:
        parts.append(f"Resource amount left: {num(e['amount'])}.")
    if e.get("ore_remaining") is not None:
        target = f" (mining {e['mining_target']})" if e.get("mining_target") else ""
        parts.append(f"Ore left in its mining area: {num(e['ore_remaining'])} in {e.get('ore_tiles', 0)} tiles{target}.")
    if "belt_contents" in e or "belt_lanes" in e:
        bc = e.get("belt_contents") or {}
        lanes = e.get("belt_lanes")
        d = e.get("belt_direction")
        # left/right of the direction of travel, and which compass side that is
        sides = {0: ("west", "east"), 4: ("north", "south"), 8: ("east", "west"), 12: ("south", "north")}
        if "belt_feeds" in e or "belt_fed_by" in e:
            f = e.get("belt_feeds")
            ins = as_list(e.get("belt_fed_by"))
            parts.append(("Feeds " + (f"the belt at ({f['x']}, {f['y']})" if f else "nothing (a dead end: items stop here)"))
                         + "; fed by " + (", ".join(f"({i['x']}, {i['y']})" for i in ins) if ins else "no belt") + ".")
        if e.get("underground"):
            parts.append(f"Underground {e['underground']}.")
        sp = e.get("splitter")
        if isinstance(sp, dict):
            sp_sides = {0: ("west", "east"), 4: ("north", "south"), 8: ("east", "west"), 12: ("south", "north")}.get(sp.get("direction"))

            def prio(p):
                if not p or p == "none":
                    return "none"
                return f"{p} ({sp_sides[0] if p == 'left' else sp_sides[1]})" if sp_sides else p
            parts.append(f"Splitter: input priority {prio(sp.get('input_priority'))}, output priority "
                         f"{prio(sp.get('output_priority'))}, filter {sp.get('filter') or 'none'}.")
        if isinstance(lanes, dict):
            ls, rs = sides.get(d, ("", ""))
            moving = {0: "north", 4: "east", 8: "south", 12: "west"}.get(d)
            left = items_text(lanes.get("left") or {}) or "empty"
            right = items_text(lanes.get("right") or {}) or "empty"
            parts.append(f"On the belt{f' (moving {moving})' if moving else ''}: left lane"
                         f"{f' ({ls} side)' if ls else ''}: {left}; right lane{f' ({rs} side)' if rs else ''}: {right}.")
        else:
            parts.append(f"On the belt: {items_text(bc)}." if bc else "Nothing on the belt.")
        seg = e.get("belt_segment") or {}
        runs_note = (f"its whole transport line ({num(seg['tiles'])} tile(s))" if seg.get("tiles")
                     else "its whole transport line")
        parts.append(f"Belt reads are line-scoped, not tile-wide: the counts above are {runs_note}"
                     " — a 2.0 transport line can span multiple tiles, so items may sit anywhere along it.")
        pos = as_list(seg.get("positions"))
        if pos:
            bits = ", ".join(f"{num(p.get('count', 1))} {p['name']} ({p.get('lane')} lane) at "
                             f"({p['at']['x']}, {p['at']['y']}), {num(p.get('dist', 0))} tiles away"
                             for p in pos)
            parts.append(f"Items actually sit at: {bits}.")
    if e.get("fluid_connections"):
        fc = []
        for c in as_list(e["fluid_connections"]):
            where = f"({c['pipe_at']['x']}, {c['pipe_at']['y']})"
            state = f"connected to {c['connected_to']}" if c.get("connected_to") else "NOT connected"
            fc.append(f"box {c['fluidbox']} {c.get('flow')}{' underground' if c.get('type') == 'underground' else ''} "
                      f"at {where}: {state}")
        parts.append("Fluid connections: " + "; ".join(fc) + ".")
    if e.get("fluids"):
        parts.append("Fluids: " + ", ".join(f"{n} {num(q)}" for n, q in e["fluids"].items()) + ".")
    if e.get("no_fluids"):
        parts.append("Fluid system: empty.")
    if e.get("last_changed"):
        parts.append(f"Last changed: {e['last_changed']}.")
    for inv_name, contents in (e.get("inventories") or {}).items():
        parts.append(f"{inv_name} inventory: {items_text(contents) or 'empty'}.")
    return " ".join(parts)


def scan(r: dict[str, Any]) -> str:
    o = r["origin"]
    k = int(r.get("scale") or 1)
    rows = as_list(r.get("grid"))
    # Every row is labelled with its map y and a ruler marks x every 10 tiles:
    # repetitive layouts (mall rows, belt rows) are easy to misread by whole
    # rows in an unlabelled grid.
    ys = [o["y"] + i * k for i in range(len(rows))]
    width = max(len(str(y)) for y in ys) if ys else 1
    cols = len(rows[0]) if rows else 0
    xs = [o["x"] + c * k for c in range(cols)]
    def mark(x: int) -> int | None:  # the multiple of 10 inside this cell, if any
        m = -(-x // 10) * 10
        return m if m < x + k else None
    ticks = "".join("|" if mark(x) is not None else " " for x in xs)
    marked = [mark(x) for x in xs if mark(x) is not None]
    where = ("one character per tile" if k == 1 else
             f"each character covers {k}x{k} tiles (its top-left tile is the x/y shown) and shows the most important "
             f"thing in them")
    lines = [
        f"Scanned {r['width']}x{r['height']} tiles from map ({o['x']}, {o['y']}) (top-left), {where}. "
        f"Each row starts with its map y; columns run east from x = {o['x']}. "
        f"The ruler marks every 10th x" + (f" (first mark: x = {marked[0]})" if marked else "") + ". Rows run north to south.",
        "```",
        " " * (width + 1) + ticks,
        *[f"{str(y).rjust(width)} {row}" for y, row in zip(ys, rows)],
        "```",
        "Legend:",
        *legend_lines(r.get("legend") or {}),
    ]
    ins = as_list(r.get("inserters"))
    if ins:
        lines.append("Your inserters (their direction is the side they PICK UP FROM — facing north they pick from "
                     "the north tile and drop south):")
        for i in ins:
            pk, dp = i["pickup"], i["drop"]
            facing = f" facing {dir_name(i['direction'])}" if i.get("direction") is not None else ""
            lines.append(f"  {i['name']} at ({i['position']['x']:g}, {i['position']['y']:g}){facing}: picks from "
                         f"{i['pickup_from']} at ({pk['x']:.1f}, {pk['y']:.1f}) -> drops into {i['drop_into']} "
                         f"at ({dp['x']:.1f}, {dp['y']:.1f})")
    dr = as_list(r.get("drills"))
    if dr:
        lines.append("Your mining drills (each outputs onto ONE tile — the middle tile of its facing side; a belt "
                     "anywhere else collects nothing):")
        for d in dr:
            out = d["output"]
            into = d.get("output_into")
            if into == "nothing":
                dest = f"NOTHING at ({out['x']:g}, {out['y']:g}) — its ore has nowhere to go"
            else:
                dest = f"{into} at ({out['x']:g}, {out['y']:g})"
            facing = f" facing {dir_name(d['direction'])}" if d.get("direction") is not None else ""
            status = d.get("status") or ""
            if status == "no_minable_resources":
                state = " — DEAD (no minable resources: the ore under it is gone)"
            elif status and status not in ("working", "normal"):
                state = f" ({status.replace('_', ' ')})"
            else:
                state = ""
            lines.append(f"  {d['name']} at ({d['position']['x']:g}, {d['position']['y']:g}){facing}: outputs onto "
                         f"{dest}{state}")
    if r.get("note"):
        lines.append(r["note"])
    return "\n".join(lines)


def legend_lines(legend: dict[str, Any]) -> list[str]:
    """Legend entries as lines: symbols first in the mod's fixed order, then
    every letter alphabetically (uppercase resources, then lowercase
    buildings, then *) — a letter is findable at a glance even when the base
    fills all 26."""
    def letter_key(c: str) -> tuple[int, str]:
        return (2 if c == "*" else int(c.islower()), c)
    symbols = [c for c in legend if not (c.isalpha() or c == "*")]
    letters = sorted((c for c in legend if c.isalpha() or c == "*"), key=letter_key)
    return [f"{c} = {legend[c]}" for c in symbols + letters]


def _offset(o: dict[str, Any]) -> str:
    return f"({o['x']}, {o['y']})"


def _recipe_text(r: dict[str, Any]) -> str:
    def f(d: Any) -> str:
        return " + ".join(f"{q}x {n}" for n, q in (d or {}).items()) or "nothing"
    bits = [f"recipe {f(r.get('ingredients'))} -> {f(r.get('products'))}"]
    if isinstance(r.get("energy"), (int, float)):
        bits.append(f"{r['energy']}s craft time")
    if r.get("category"):
        bits.append(f"category {r['category']}")
    bits.append("unlocked" if r.get("enabled") else "not unlocked yet")
    return ", ".join(bits)


def _entity_text(name: str, p: dict[str, Any]) -> str:
    bits = [f"{p.get('type', 'entity')} {p.get('entity', name)} {p.get('tile_width', '?')}x{p.get('tile_height', '?')}"]
    if p.get("energy") == "burner":
        bits.append(f"burner ({'/'.join(as_list(p.get('fuel_categories'))) or 'chemical'} fuel)")
    elif p.get("energy") and p.get("energy") != "none":
        bits.append(f"{p['energy']} powered")
    if p.get("power_kw"):
        bits.append(f"uses {num(p['power_kw'])} kW")
    if p.get("power_output_kw"):
        bits.append(f"produces up to {num(p['power_output_kw'])} kW")
    if p.get("crafting_speed"):
        bits.append(f"crafting speed {num(p['crafting_speed'])}")
    crafts = as_list(p.get("crafting_categories"))
    if crafts:
        bits.append("crafts categories: " + ", ".join(crafts))
    if p.get("mining_speed") is not None:
        bits.append(f"mining speed {p['mining_speed']}")
    if p.get("mining_area"):
        bits.append(f"mining area {num(p['mining_area'])}x{num(p['mining_area'])} tiles")
    if p.get("resource_categories"):
        bits.append("mines: " + ", ".join(as_list(p["resource_categories"])))
    if p.get("drop_offset"):
        bits.append(f"drops output at offset {_offset(p['drop_offset'])} when facing north (rotates with direction)")
    fc = p.get("fluid_connections")
    if fc:
        parts_fc = []
        for c in as_list(fc):
            what = c.get("filter") or ("fluid" if c.get("role") in (None, "none") else c.get("role"))
            parts_fc.append(f"{c.get('side')} side pipe at {_offset(c['pipe_at'])} ({c.get('flow')}"
                            f"{', underground' if c.get('type') == 'underground' else ''}; box {c['fluidbox']} {what})")
        bits.append("fluid connections when facing north (rotate with direction): " + "; ".join(parts_fc))
    if p.get("inserter_pickup_offset") and p.get("inserter_drop_offset"):
        bits.append(f"picks up at {_offset(p['inserter_pickup_offset'])}, drops at {_offset(p['inserter_drop_offset'])} "
                    "when facing north (rotate with direction)")
    if p.get("inserter_rotation_speed"):
        bits.append(f"rotation speed {num(p['inserter_rotation_speed'])} turns/tick")
    if p.get("module_slots"):
        bits.append(f"{p['module_slots']} module slot(s)")
    if p.get("inventory_slots"):
        bits.append(f"{p['inventory_slots']} inventory slots")
    if p.get("belt_speed") is not None:
        bits.append(f"belt speed {p['belt_speed']} tiles/tick ({num(round(p['belt_speed'] * 480, 2))} items/s)")
    if p.get("range") is not None:
        bits.append(f"range {p['range']}")
    return ", ".join(bits)


def prototype(name: str, p: dict[str, Any]) -> str:
    """All views of a name: item, entity it places, recipe that makes it, fluid."""
    if p.get("unknown") or not p:
        return f"{name}: unknown — no item, entity, recipe or fluid by this name"
    parts = []
    it = p.get("item")
    if it:
        bits = [f"stack size {it.get('stack_size')}"]
        if it.get("fuel_value_mj"):
            bits.append(f"fuel value {num(it['fuel_value_mj'])} MJ ({it.get('fuel_category', 'chemical')})")
        parts.append("item: " + ", ".join(bits))
    if p.get("entity"):
        parts.append(_entity_text(name, p["entity"]))
    if p.get("recipe"):
        parts.append(_recipe_text(p["recipe"]))
    if p.get("fluid"):
        parts.append("fluid")
    return f"{name}: " + "; ".join(parts)


def blueprint(bp: dict[str, Any]) -> str:
    ents = as_list(bp.get("entities"))
    total = bp.get("total_entities", len(ents))
    offset = bp.get("offset", 0)
    window = f" Showing entities {offset + 1}–{offset + len(ents)} of {total}." if total > len(ents) else ""
    label = f' "{bp["label"]}"' if bp.get("label") else ""
    lines = [
        f"Blueprint{label}: {total} entities, {bp['size']['w']}x{bp['size']['h']} tiles. "
        f"Positions are relative to the top-left entity.{window}",
    ]
    for e in ents:
        extra = (f" dir {e['direction']}" if e.get("direction") else "") + (f" recipe {e['recipe']}" if e.get("recipe") else "")
        q = f"@{e['quality']}" if e.get("quality") and e.get("quality") != "normal" else ""
        lines.append(f"  {e['name']}{q} at +({e['position']['x']}, {e['position']['y']}){extra}")
    if bp.get("next_offset") is not None:
        lines.append(f"… more entities follow: read again with offset={bp['next_offset']}.")
    lines.append(f"Items needed (whole print): {items_text(bp.get('items_needed')) or 'none'}.")
    skipped = as_list(bp.get("skipped"))
    if skipped:
        lines.append("Skipped (unknown here): " + ", ".join(skipped) + ".")
    tiles = bp.get("tiles")
    if tiles:
        lines.append(f"Also {tiles['count']} floor tiles ({', '.join(as_list(tiles.get('kinds')))}); no tool places tiles.")
    return "\n".join(lines)


def overview(r: dict[str, Any]) -> str:
    groups = as_list(r.get("groups"))
    you = r.get("you") or {}
    lines = [f"Map overview within {r.get('radius')} tiles of ({r['center']['x']:.0f}, {r['center']['y']:.0f}): "
             f"{r.get('known_chunks')} of {r.get('total_chunks')} chunks known (32x32 tiles each; the rest is unexplored). "
             f"You are at ({you.get('x', 0):.0f}, {you.get('y', 0):.0f}). Nearest first:"]
    unit = {"rocks": "rocks", "trees": "trees", "water": "water tiles", "enemy base": "spawners/worms"}
    # rocks and trees come in many small groups: list the nearest few, sum the rest
    shown: dict[str, int] = {}
    skipped: dict[str, list[int]] = {}
    keep = []
    for g in groups:
        k = g["kind"]
        if k in ("rocks", "trees") and shown.get(k, 0) >= 4:
            skipped.setdefault(k, []).append(g["count"])
            continue
        shown[k] = shown.get(k, 0) + 1
        keep.append(g)
    groups_all, groups = groups, keep
    for g in groups:
        a, at = g["area"], g["at"]
        what = unit.get(g["kind"], "tiles")
        lines.append(f"  {g['kind']}: {g['count']} {what} over {g['chunks']} chunk(s), centre ({g['center']['x']}, "
                     f"{g['center']['y']}), area x {a['x1']}..{a['x2']}, y {a['y1']}..{a['y2']}, {g['distance']} tiles away"
                     + ("" if g["kind"] in unit else f"; a tile of it at ({at['x']}, {at['y']})"))
    for k, counts in skipped.items():
        lines.append(f"  (+{len(counts)} farther {k} groups, {sum(counts)} {k} in all)")
    if r.get("more"):
        lines.append(f"  … and {r['more']} more farther away (lower the radius or move the centre).")
    if not groups_all:
        lines.append("  nothing known here yet.")
    return "\n".join(lines)


def belt_trace(r: dict[str, Any]) -> str:
    def items(d: dict[str, Any]) -> str:
        return ", ".join(f"{n} x{k}" for n, k in sorted(d.items())) if d else "empty"
    lines = [f"Belt line through ({r['start']['x']}, {r['start']['y']}): {r['tiles']} tiles, in the direction items move.",
             f"Begins: {r['begins']}."]
    for leg in as_list(r.get("legs")):
        kind = f" [{leg['kind']}{': ' + leg['note'] if leg.get('note') else ''}]" if leg.get("kind") else ""
        span = (f"({leg['from']['x']}, {leg['from']['y']})" if leg["tiles"] == 1 else
                f"({leg['from']['x']}, {leg['from']['y']}) → ({leg['to']['x']}, {leg['to']['y']})")
        lines.append(f"  {span}{kind}: moving {leg['moving']}, {leg['tiles']} tile(s); "
                     f"left lane ({leg['left_side']} side) {items(leg.get('left') or {})} [{leg['fill_left']}% full], "
                     f"right lane ({leg['right_side']} side) {items(leg.get('right') or {})} [{leg['fill_right']}% full]")
    lines.append(f"Ends: {r['ends']}.")
    fed, taken = as_list(r.get("fed_by")), as_list(r.get("taken_by"))
    lines.append("Fed by: " + ("; ".join(fed) if fed else "nothing (no inserter, drill or side-load drops onto it)") + ".")
    lines.append("Taken by: " + ("; ".join(taken) if taken else "no inserter picks from it") + ".")
    lines.append(f"Capacity: {r.get('lane_capacity_per_min')}/min per lane. A full lane holds 4 items per tile; "
                 "a full but unmoving line is backed up (measure_belt tells flowing from stuck). Items and fill are "
                 "counted once per transport line (a 2.0 line can span multiple tiles — every tile of a line reports "
                 "the same items, and a line carries its count into each leg it touches; fill is measured against "
                 "the line's own length, not the segment of lines connected around it).")
    return "\n".join(lines)


def lane_prediction(r: dict[str, Any]) -> str:
    results = as_list(r.get("results"))
    notes = [str(n) for n in as_list(r.get("notes"))]
    p = r.get("position")
    head = (f"Lanes at ({p['x']}, {p['y']}):" if p else
            f"Lanes for {r.get('planned', 0)} planned step(s) (straight belt runs left out):")
    lines = [head]
    out = [x for x in results if not x.get("feeds_here")]
    fed = [x for x in results if x.get("feeds_here")]
    lines.extend(f"  {x.get('text')}" for x in out)
    if fed:
        lines.append("What fills this belt tile:")
        lines.extend(f"  {x.get('text')}" for x in fed)
    if r.get("omitted"):
        lines.append(f"  {r['omitted']} more answer(s) left out (reply limit); ask about fewer steps or one position.")
    if not results and not notes:
        lines.append("  nothing planned drops onto or side-loads a belt.")
    lines.extend(f"  Note: {n}." for n in notes)
    return "\n".join(lines)


def tech_tree(r: dict[str, Any]) -> str:
    cur = r.get("current")
    lines = [f"Research in progress: {cur} ({r.get('progress', 0)}% done)." if cur else "No research in progress."]
    queue = [str(x) for x in as_list(r.get("queue"))]
    if queue:
        lines.append("Queue: " + " -> ".join(queue) + ".")
    else:
        lines.append("Queue: empty.")
    counts = r.get("counts") or {}
    order = ["researched", "in-progress", "queued", "available", "trigger", "locked"]
    lines.append("Technologies: " + ", ".join(f"{k} {counts.get(k, 0)}" for k in order) + ".")
    techs = as_list(r.get("techs"))
    what = f"status {r.get('filter')}" + (f", search '{r.get('search')}'" if r.get("search") else "")
    lines.append(f"Showing {len(techs)} with {what}:")
    if not techs:
        lines.append("  (none)")
    for t in techs:
        tags = []
        level = t.get("level") or 1
        if level > 1 or t.get("infinite"):
            tags.append(f"level {level}" + (", infinite" if t.get("infinite") else ""))
        missing = as_list(t.get("missing"))
        if t.get("status") == "locked":
            tags.append("needs " + (", ".join(missing) if missing else "prerequisites not yet met"))
        elif missing:
            tags.append("missing " + ", ".join(missing))
        bill = t.get("bill") or {}
        if bill:
            tags.append("bill " + " + ".join(f"{num(v)} {k}" for k, v in sorted(bill.items())))
        if t.get("unit_time_s"):
            tags.append(f"{num(t['unit_time_s'])}s/unit at one lab (speed 1)")
        lines.append("  " + t["name"] + f" ({t.get('label')})" + (": " + "; ".join(tags) if tags else ""))
    return "\n".join(lines)


# ------------------------------------------------------------------ electricity

def power_text(kw: float) -> str:
    """950 kW, 19.8 MW, 1.2 GW."""
    if abs(kw) >= 1_000_000:
        return f"{kw / 1_000_000:.1f} GW"
    if abs(kw) >= 1000:
        return f"{kw / 1000:.1f} MW"
    return f"{round(kw)} kW"


def _power_pair(a: float, b: float) -> str:
    """'20.1 / 19.9 MW': one unit for both, picked by the larger."""
    unit = power_text(max(abs(a), abs(b))).split()[-1]
    div = {"GW": 1_000_000, "MW": 1000, "kW": 1}[unit]
    if div == 1:
        return f"{round(a)} / {round(b)} kW"
    return f"{a / div:.1f} / {b / div:.1f} {unit}"


def _ago(minutes: float) -> str:
    if minutes >= 60:
        h = minutes / 60
        return f"{h:g}h" if h == int(h) else f"{h:.1f}h"
    if minutes >= 1:
        return f"{round(minutes, 1):g}m"
    return f"{round(minutes * 60, 1):g}s"


def electric_stats(r: dict[str, Any]) -> str:
    """production_stats kind=electric: totals, per entity, timeline."""
    rows = r.get("rows") or []
    nets = r.get("networks", 0)
    if not nets:
        return f"No electric network on {r.get('surface')}."
    tot = r.get("totals") or {}
    lines = [f"Electricity on {r.get('surface')}, window {r.get('window')} ({nets} network{'s' if nets != 1 else ''}; "
             f"average power): produced {power_text(tot.get('produced_kw', 0))}, "
             f"consumed {power_text(tot.get('consumed_kw', 0))}"
             + (f" ({r.get('total_rows')} entries, showing {len(rows)})" if r.get("total_rows", 0) > len(rows) else "")
             + "."]
    for row in rows:
        bits = []
        if row.get("produced_kw"):
            bits.append(f"produced {power_text(row['produced_kw'])}")
        if row.get("consumed_kw"):
            bits.append(f"consumed {power_text(row['consumed_kw'])}")
        lines.append(f"{row['name']}: " + (", ".join(bits) or "no flow"))
    tl = r.get("timeline") or []
    if tl:
        steps = []
        for t in tl:
            frm, to = t.get("from_min", 0), t.get("to_min", 0)
            label = f"{_ago(frm)} ago-now" if not to else f"{_ago(frm)}-{_ago(to)} ago"
            steps.append(f"{label} {_power_pair(t.get('produced_kw', 0), t.get('consumed_kw', 0))}")
        lines.append("Timeline (oldest first; produced / consumed): " + "; ".join(steps) + ".")
    return "\n".join(lines)


# ------------------------------------------------------------------ alerts
# The mod attaches an ALERTS digest to every scoped response whose warning
# counts moved since the character's previous response. A long wait polls the
# game many times, so one tool call could collect dozens of digests — in a busy
# base the reply outgrew the client's token limit. summarize_alerts folds them
# into one line: the final counts and the net change since the call started.

_ALERT_ITEM = re.compile(r"^(?P<cat>[a-z][a-z0-9-]*) (?P<n>\d+) \((?P<d>[+-]\d+)(?: since your last call)?\)$")
_ALERT_MORE = re.compile(r"^\+(?P<k>\d+) more$")
_ALERT_TRAILER = re.compile(r"^(?P<cat>[a-z][a-z0-9-]*) (?P<n>\d+)$")
# Power early warnings (mod 0.3.8+): raised "POWER <signal>: <detail>" or
# "POWER <signal> cleared", in front of the counts.
_ALERT_POWER = re.compile(r"^POWER (?P<sig>[a-z][a-z0-9-]*)(?: cleared|: .+)$")
ALERT_MAX_ITEMS = 5


def summarize_alerts(lines: list[str]) -> list[str]:
    """One ALERTS line for the digests one tool call collected. A single
    digest passes through unchanged; several become 'final count (net change)'
    per category, largest movers first. A digest in an unknown format makes it
    fall back to the last line rather than guess.

    Digests are not a complete history: the mod advances every category's
    baseline on each response but only itemizes changes at or above a
    threshold, and cuts the list after a few items ('+N more'). So the net is
    taken from boundary counts — final count minus the count before the
    category's first reported change — not from summing the reported deltas.
    Where the reported deltas don't add up to that (a change was hidden), the
    net is marked '≈'. Counts are the last reported ones: a change below the
    threshold before the first or after the last digest leaves no trace, so a
    net of zero is never presented as an exact return to the start."""
    if len(lines) <= 1:
        return list(lines)
    start: dict[str, int] = {}
    deltas: dict[str, int] = {}
    final: dict[str, int] = {}
    order: list[str] = []
    trailer: str | None = None
    cut = False
    power: dict[str, str] = {}  # signal -> its latest part, in first-seen order
    for line in lines:
        if not line.startswith("ALERTS: "):
            return [lines[-1]]
        trailer_here = None
        for part in line[len("ALERTS: "):].split(", "):
            pm = _ALERT_POWER.match(part)
            if pm:
                power[pm["sig"]] = part
                continue
            m = _ALERT_ITEM.match(part)
            if m:
                cat, n, d = m["cat"], int(m["n"]), int(m["d"])
                if cat not in start:
                    order.append(cat)
                    start[cat] = n - d
                deltas[cat] = deltas.get(cat, 0) + d
                final[cat] = n
                continue
            if _ALERT_MORE.match(part):
                cut = True
                continue
            if _ALERT_TRAILER.match(part):
                trailer_here = part
                continue
            return [lines[-1]]
        trailer = trailer_here  # the back-pressure count as of the latest digest
    net = {c: final[c] - start[c] for c in order}
    approx = {c for c in order if deltas[c] != net[c]}
    moved = sorted((c for c in order if net[c] != 0), key=lambda c: (-abs(net[c]), c))
    parts = list(power.values())
    for i, cat in enumerate(moved):
        if i == ALERT_MAX_ITEMS:
            parts.append(f"+{len(moved) - ALERT_MAX_ITEMS} more")
            break
        mark = "≈" if cat in approx else ""
        parts.append(f"{cat} {final[cat]} ({mark}{net[cat]:+d})")
    if not moved and (order or not power):
        # Never claim an exact return: a change below the report threshold
        # before the first or after the last digest leaves no trace here, and
        # only the counts are compared, not the deltas.
        parts.append("each reported warning's last count matches its count before its first report"
                     + (" (some intermediate changes were not itemized)" if approx else "")
                     + "; changes below the report threshold are not shown")
    if cut:
        parts.append("some reports were cut ('+N more'); other warnings may have changed")
    if approx and moved:
        parts.append("≈ = some intermediate changes were not itemized")
    if trailer:
        parts.append(trailer)
    return [f"ALERTS ({len(lines)} reports during this call; last reported count and net change over the reported window): " + ", ".join(parts)]


PENDING_JOBS_SHOWN = 10  # jobs per interrupted call reported with their state (scripts/pending.lua REPORT_JOBS)
PENDING_MAX_NOTES = 20  # open notes kept per character (scripts/pending.lua MAX_NOTES)


def _pending_job(j: dict[str, Any]) -> str:
    st = str(j.get("status") or "unknown")
    kind = f" ({j['type']})" if j.get("type") else ""
    if st == "unknown":
        return f"job #{j.get('id')}{kind}: state unknown (finished jobs are forgotten after 5 minutes)"
    detail = str(j.get("detail") or "")
    return f"job #{j.get('id')}{kind}: {st}" + (f": {detail}" if detail else "")


def _ago_s(s: Any) -> str:
    n = int(s or 0)
    return f"{n}s ago" if n < 120 else f"{n // 60} min ago"


def pending_report(r: dict[str, Any]) -> str:
    """The take_pending answer (#62) as the first lines of a reply: each
    interrupted call with what the game knows of it. Empty when nothing is open."""
    notes = [n for n in as_list(r.get("notes")) if isinstance(n, dict)]
    dropped = int(r.get("dropped") or 0)
    if not notes and not dropped:
        return ""
    lines = ["Interrupted calls (their replies were not confirmed as delivered to you):"]
    for n in notes:
        parts: list[str] = []
        jobs = [j for j in as_list(n.get("jobs")) if isinstance(j, dict)][:PENDING_JOBS_SHOWN]
        parts += [_pending_job(j) for j in jobs]
        more = [str(i) for i in as_list(n.get("more_ids"))]
        if more:
            parts.append(f"{len(more)} more job(s) without state here: " + ", ".join("#" + i for i in more)
                         + " (job_status)")
        unrecorded = int(n.get("jobs_total") or 0) - len(jobs) - len(more)
        if unrecorded > 0:
            parts.append(f"{unrecorded} more job(s) not recorded")
        if any(j.get("status") in ("queued", "running") for j in jobs):
            parts.append("queued/running jobs keep going (job_wait, job_cancel)")
        cancelled = int(n.get("cancelled") or 0)
        if cancelled:
            parts.append(f"cancelled {cancelled} of your running/queued job(s)")
        done = [str(d) for d in as_list(n.get("done"))]
        if done:
            parts.append(f"{n.get('tool')} request carried out by the game ({', '.join(done)}); check the result "
                         "before repeating")
        for x in as_list(n.get("partial")):
            if isinstance(x, dict):
                trees = int(x.get("trees") or 0)
                ex = [str(e) for e in as_list(x.get("examples"))]
                parts.append(
                    f"{n.get('tool')} request partially carried out by the game: {x.get('method')} "
                    f"{x.get('what') or 'did'} {int(x.get('count') or 0)}"
                    + (f" (and marked {trees} tree(s))" if trees else "")
                    + f", {int(x.get('missed') or 0)} left out"
                    + (f" (e.g. {'; '.join(ex)})" if ex else "") + "; check before repeating")
        for x in as_list(n.get("refused")):
            if isinstance(x, dict):
                parts.append(f"the game refused {x.get('method')}: {x.get('reason')}")
        nothing = [str(d) for d in as_list(n.get("nothing"))]
        if nothing:
            parts.append(f"the game did nothing for {', '.join(nothing)} (0 placed or marked)")
        for e in as_list(n.get("errors")):
            if isinstance(e, dict):
                what = "queueing it" if e.get("method") == "enqueue" else str(e.get("method"))
                parts.append(f"{what} raised an error (part of it may have happened): {e.get('error')}; check before "
                             "repeating")
        if not parts:
            parts.append("may have been carried out; check before repeating")
        lines.append(f"- {n.get('tool')}({n.get('args') or ''}), {_ago_s(n.get('age_s'))}: " + "; ".join(parts) + ".")
    if dropped:
        lines.append(f"{dropped} older interrupted call(s) were dropped (at most {PENDING_MAX_NOTES} are kept per "
                     "character).")
    return "\n".join(lines)
