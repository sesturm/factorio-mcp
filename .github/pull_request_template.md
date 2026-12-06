<!--
Title: a Conventional Commit, type(scope)!: description (checked by CI; it becomes the squash
commit that the release tool reads). Allowed types: TYPES in scripts/check_pr_title.py.
Scope and "!" (breaking change) are optional. Examples:
  feat(drive): stop before buildings in the way
  fix: count partial crafts as partial
  docs: explain the release flow
feat bumps the minor version, fix/perf the patch version, a breaking change (any type) the
minor version before 1.0; other non-breaking types cause no release.
-->
Closes #

## What and why

<!-- One concern per PR. What changes for the agents/players, and why. -->

## Checklist ([CODING_STANDARDS.md](https://github.com/sesturm/factorio-mcp/blob/main/CODING_STANDARDS.md))

- [ ] Checks run at the moment of action; caches only err on the safe side (1)
- [ ] Unknown or unreadable data refuses/holds with a reason (2)
- [ ] Every new wait/hold/retry is bounded and ends with a result (3)
- [ ] Vision, exploration and normal-mechanics rules hold in every code path, sibling branches checked (4)
- [ ] Nothing of ours gets damaged, cut off or overbuilt; guard runs right before the act (5)
- [ ] Reports and counts claim only what is known (6)
- [ ] Version gate in `TOOL_MIN_MOD` covers every entry point; description names the minimum mod (7)
- [ ] Python and Lua agree on shared limits and rounding (8)
- [ ] README tool table, `docs/PROTOCOL.md` and tool descriptions match the code (9)
- [ ] Each fix has a test that failed before it; same pattern searched in the whole file (10, 11)
- [ ] Title is a Conventional Commit; no manifest version bump (only the yeet release PR); no local paths, names or secrets (13, 14, 15)

## Tests

- [ ] `uv run pytest`
- [ ] `uv run --with lupa python scripts/run_mod_tests.py`
- [ ] `cd calc && uv run pytest`
- Live check on a save copy: <!-- done / not needed (why) / pending before release -->
