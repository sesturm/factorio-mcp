#!/usr/bin/env python3
"""Check that a pull request title is a Conventional Commit header.

The title becomes the squash commit subject on main, and the release tool
(yeet, see .yeet.yaml) reads those subjects to pick the next version and to
write the changelog. Run by .github/workflows/pr-title.yml:

    PR_TITLE="feat(drive): stop before buildings" python3 scripts/check_pr_title.py

Exit code 0 if the title is valid, 1 otherwise (with the expected format).
Standard library only, so the check needs no dependencies and no checkout
beyond this file.
"""
from __future__ import annotations

import os
import re
import sys

# Single source of the allowed types; README, PR template and CodeRabbit point here.
TYPES = ("feat", "fix", "perf", "docs", "test", "ci", "chore", "refactor", "build", "revert")
FORMAT = "type(scope)!: description"
_TITLE = re.compile(
    r"(?P<type>[a-z]+)"
    r"(?:\((?P<scope>[a-z0-9][a-z0-9._/-]*)\))?"
    r"(?P<breaking>!)?"
    r": (?P<description>\S(?:.*\S)?)"
)

HELP = f"""\
Expected a Conventional Commits title: {FORMAT}
  type:        one of {", ".join(TYPES)}
  (scope):     optional, lower case, e.g. (drive), (mod), (calc)
  !:           optional, marks a breaking change
  description: after ": ", no leading or trailing spaces
Examples:
  feat(drive): stop before buildings in the way
  fix: count partial crafts as partial
  docs: explain the release flow
feat bumps the minor version, fix and perf the patch version, a breaking change
("!" or a BREAKING CHANGE: footer) of any type the minor version (before 1.0);
other non-breaking types cause no release on their own."""


def problem(title: str) -> str | None:
    """None if `title` is a valid header, else a message naming the format."""
    m = _TITLE.fullmatch(title)
    if m is None:
        return f"PR title {title!r} is not a Conventional Commit.\n{HELP}"
    if m["type"] not in TYPES:
        return f"PR title type {m['type']!r} is not allowed.\n{HELP}"
    return None


def main() -> int:
    title = os.environ.get("PR_TITLE")
    if title is None:
        print("PR_TITLE is not set.", file=sys.stderr)
        return 1
    msg = problem(title)
    if msg is not None:
        print(msg)
        return 1
    print(f"PR title OK: {title}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
