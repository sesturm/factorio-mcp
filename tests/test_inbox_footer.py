"""The inbox footer: every non-attacked event is shown, only attacked lines are trimmed."""

from factorio_mcp.tools import footer_events


def ev(i, kind="attacked"):
    return {"id": i, "kind": kind, "text": f"t{i}"}


def test_short_list_is_untouched():
    evs = [ev(1), ev(2, "job_done")]
    assert footer_events(evs) == (evs, 0)


def test_job_lines_survive_many_attacks():
    evs = [ev(1, "job_failed")] + [ev(i) for i in range(2, 40)] + [ev(40, "job_done")]
    shown, left_out = footer_events(evs)
    kinds = [e["kind"] for e in shown]
    assert len(shown) == 20
    assert shown[0]["id"] == 1 and shown[-1]["id"] == 40  # order kept, both job lines there
    assert kinds.count("attacked") == 18 and left_out == 20
    attacked_ids = [e["id"] for e in shown if e["kind"] == "attacked"]
    assert attacked_ids == list(range(22, 40))  # the newest attacked lines


def test_more_than_twenty_job_lines_all_shown():
    evs = [ev(i, "job_done") for i in range(1, 26)] + [ev(26), ev(27)]
    shown, left_out = footer_events(evs)
    assert [e["id"] for e in shown] == list(range(1, 26))
    assert left_out == 2
