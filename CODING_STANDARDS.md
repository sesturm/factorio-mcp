# Coding standards

This checklist comes from the review findings on PRs #28–#55: nearly every PR needed a fix round,
and the findings kept repeating the same few patterns. Authors check these **before pushing**;
reviewers (human, CodeRabbit, review agents) check them **in the first round**. Each rule names the
PR(s) where breaking it cost us a round.

The mod drives characters in a live, shared game. A mistake here does not throw an exception; it
destroys a building, cuts power to half the base, or blocks a character's job queue for good.

## A. Safety and correctness invariants

1. **Check at the moment of action.** Re-validate the game state right before every step that
   changes the world: mining, deconstructing, firing, inserting, placing, driving. A check made when
   the job started, or a cached verdict, is not enough, because entities move, get built and die in
   between. A cache may only ever err on the safe side (cache "refuse", never "allowed").
   _(#32 wagon moved away, #35 power guard only at start, #50 cached "clear" verdict)_
2. **Fail safe on unknown data.** If something cannot be read or classified (missing prototype,
   unreadable effect, invalid entity, unknown name), refuse or hold, and say why. Never treat unknown
   as harmless, empty, zero or "done". _(#50 unreadable ammo counted as 0 splash, #34 items inserted
   into a wrongly built machine)_
3. **Every job terminates with a result.** Each wait, hold, retry and approach loop has a bound,
   and the job then ends with a terminal result that names the reason and the entities involved.
   A job must never sit in a state without a goal and without an end, because it blocks every job
   queued behind it. _(#50 unit held in the outer range band, endless wait)_
4. **Player rules hold in every code path.** Characters only perceive what a player could
   (`vision.filter_visible` / `filter_known` / `is_known`), only walk or drive to goals the
   exploration rule allows (`vision.require_known`, `explore_radius`), and use normal mechanics
   (reach, crafting time, own inventory). When a rule applies in one branch, check every sibling
   branch: visible vs. hidden targets, units vs. buildings, first try vs. retry.
   _(#32 objects out of sight reported, #50 exploration rule only for hidden buildings)_
5. **Never harm our own base.** No power cut without an explicit `allow_power_cut`, no fire into
   own entities, no building over entities outside the requested route, no driving through
   buildings. The guard must run right before the act (rule 1). _(#29, #35, #46, #50, #52)_
6. **Reports are truthful.** A summary, delta or count says only what is known: no "all clear"
   or "recovered" after thresholds or "+N more" truncation hid steps, partial results are reported as
   partial, and the requested amount is not reported as done. _(#31 ALERTS summary, #33 craft
   counts)_

## B. Consistency

7. **Version gates cannot be bypassed.** A tool or parameter that needs new mod code is listed in
   `TOOL_MIN_MOD` (`src/factorio_mcp/tools.py`), and every entry point that reaches it (`run_plan`,
   `dry_run`, aliases, batch steps) enforces the same gate. The tool description states the minimum
   mod version and what older mods do. _(#30 `set_recipe clear` via `run_plan`, #50 descriptions)_
8. **Python and Lua agree.** Limits, rounding, ranges and defaults that exist on both sides are
   computed the same way and covered by a test on each side. _(#33 recipes with amount ranges)_
9. **Docs match the code in the same PR.** Tool surface changes (names, parameters, minimum mod)
   update the `README.md` tool table and the tool descriptions; mod behaviour changes update
   `docs/PROTOCOL.md` (or the PR says "Protocol: unchanged"). Docs state the real numbers, order
   and conditions the code uses. _(#50 clearance values and target order)_

## C. Tests

10. **Every fix comes with a test that fails without it.** Run it red before the fix.
11. **Fix the pattern, not the instance.** After a finding, search the whole file (and its sibling
    paths) for the same pattern and fix all occurrences in the same commit. When a fix needs a
    second fix, step back and remove the cause instead (for example drop the cache instead of
    patching its staleness). _(#50: three rounds on one cache)_
12. **Stubs model the rule under test.** Test doubles for vision, prototypes and entities must
    behave like the game for the property being tested (positions, visibility, validity), not just
    return a constant.

## D. Process

13. **One concern per PR**, linked to its issue with `Closes #N`. Two features mean two PRs. The
    PR title is a Conventional Commit (`type(scope)!: description`, types in
    `scripts/check_pr_title.py`, checked by CI), because it becomes the squash commit that the
    release tool reads.
14. **The version changes only in the yeet release pull request; no other pull request touches the
    mod manifest version** (`mod/factorio-mcp/info.json`). That PR is titled `chore: release vX.Y.Z`.
    Feature PRs gate new code with `TOOL_MIN_MOD` set to the coming release (the version the open
    release PR shows, see "Releases" in `README.md`).
15. **No local traces.** No local paths, user or host names, e-mail addresses or secrets in code,
    tests, docs or commit messages. Test-only paths come from environment variables.
16. **Behaviour changes get a live check before release.** Changes to how characters act in the game
    (combat, driving, mining, building) are tried on a throwaway copy of a save before the release
    that ships them; the PR states whether that happened.
