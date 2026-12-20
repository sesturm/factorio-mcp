"""The inbox footer keeps events by priority: job results and own events always,
then ground attacks, other events, attacker attacks (newest first within each)."""

from factorio_mcp.tools import footer_events


def ev(i, kind="attacked", **extra):
    return {"id": i, "kind": kind, "text": f"t{i}", **extra}


def test_short_list_is_untouched():
    evs = [ev(1), ev(2, "job_done")]
    shown, left_out = footer_events(evs)
    assert shown == evs and not any(left_out.values())


def test_job_lines_survive_many_attacks():
    evs = [ev(1, "job_failed")] + [ev(i) for i in range(2, 40)] + [ev(40, "job_done")]
    shown, left_out = footer_events(evs)
    assert len(shown) == 20
    assert shown[0]["id"] == 1 and shown[-1]["id"] == 40  # order kept, both job lines there
    assert [e["id"] for e in shown if e["kind"] == "attacked"] == list(range(22, 40))  # the newest
    assert left_out["attacked"] == 20


def test_more_than_twenty_job_lines_all_shown():
    evs = [ev(i, "job_done") for i in range(1, 26)] + [ev(26), ev(27), ev(28, "died", companion="Tim")]
    shown, left_out = footer_events(evs)
    assert [e["id"] for e in shown] == list(range(1, 26)) + [28]
    assert left_out["attacked"] == 2


def test_ground_acid_beats_sixty_destroyed():
    evs = [ev(i, "destroyed") for i in range(1, 61)] + [ev(61, ground=True)]
    shown, left_out = footer_events(evs)
    assert 61 in [e["id"] for e in shown]
    assert len(shown) == 20 and left_out["other"] == 41


def test_old_ground_line_survives_newer_attacks():
    evs = [ev(1, ground=True)] + [ev(i) for i in range(2, 26)]
    shown, left_out = footer_events(evs)
    assert shown[0]["id"] == 1 and len(shown) == 20
    assert left_out["attacked"] == 5 and left_out["ground"] == 0


def test_own_events_are_class_one():
    evs = [ev(i, "supply_warning", companion="Tim") for i in range(1, 23)] + [ev(23, "destroyed")]
    shown, left_out = footer_events(evs)
    assert [e["id"] for e in shown] == list(range(1, 23))
    assert left_out["other"] == 1


def test_header_names_each_class():
    from factorio_mcp.tools import footer_left_out_text

    assert footer_left_out_text({"ground": 0, "other": 0, "attacked": 0}) == ""
    assert footer_left_out_text({"ground": 1, "other": 41, "attacked": 2}) == (
        " (left out: 1 ground attack line, 41 other event lines, 2 attack lines)")


def test_idle_step_outs_never_push_out_force_alerts_or_job_lines():
    idle = [ev(i, "stepped_out", companion="Tim") for i in range(1, 41)]
    refused = [ev(41, "stepped_out", companion="Tim")]
    alerts = [ev(42, "under_attack"), ev(43, "destroyed")]
    jobs = [ev(44, "job_done", companion="Tim", job_id=7), ev(45, "stepped_out", companion="Tim", job_id=8)]
    shown, left_out = footer_events(idle + refused + alerts + jobs)
    ids = [e["id"] for e in shown]
    assert 42 in ids and 43 in ids  # force-wide alerts kept
    assert 44 in ids and 45 in ids  # job results and a job's step-out stay class one
    assert len(shown) == 20 and ids[-4:] == [42, 43, 44, 45]
    assert [i for i in ids if i <= 41] == list(range(26, 42))  # the newest idle lines fill the rest
    assert left_out["idle"] == 25


def test_idle_step_outs_rank_above_attacker_attacks():
    evs = [ev(1, "stepped_out", companion="Tim")] + [ev(i) for i in range(2, 30)]
    shown, left_out = footer_events(evs)
    assert shown[0]["id"] == 1 and left_out["idle"] == 0


def test_header_names_idle_step_out_lines():
    from factorio_mcp.tools import footer_left_out_text

    assert footer_left_out_text({"ground": 0, "other": 0, "idle": 3, "attacked": 0}) == (
        " (left out: 3 idle step-out lines)")


def test_refusals_that_need_action_stay_class_one():
    from factorio_mcp.tools import footer_class

    assert footer_class(ev(1, "step_out_refused", companion="Tim", reason="on_rail")) == "own"
    assert footer_class(ev(2, "step_out_refused", companion="Tim", reason="error")) == "own"
    assert footer_class(ev(3, "step_out_refused", companion="Tim", reason="no_way")) == "own"  # said once only
    assert footer_class(ev(4, "stepped_out", companion="Tim")) == "idle"
    evs = [ev(5, "step_out_refused", companion="Tim", reason="on_rail")] + [ev(i, "destroyed") for i in range(6, 40)]
    shown, _ = footer_events(evs)
    assert shown[0]["id"] == 5


def test_one_shot_idle_events_stay_class_one():
    from factorio_mcp.tools import footer_class

    summary = ev(1, "stepped_out", companion="Tim", capped={"count": 41, "seconds": 50})
    assert footer_class(summary) == "own"  # after it, step-outs are silent
    assert footer_class(ev(2, "step_out_refused", companion="Tim", reason="timeout")) == "own"
    evs = [summary] + [ev(i, "destroyed") for i in range(3, 40)]
    shown, _ = footer_events(evs)
    assert shown[0]["id"] == 1
