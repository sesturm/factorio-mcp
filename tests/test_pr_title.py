"""Pull request titles become the squash commit subject, which yeet reads to
pick the next version and build the changelog, so they must be Conventional
Commits with one of the allowed types (scripts/check_pr_title.py, run by
.github/workflows/pr-title.yml)."""

from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "check_pr_title.py"
_spec = importlib.util.spec_from_file_location("check_pr_title", SCRIPT)
check_pr_title = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check_pr_title)


@pytest.mark.parametrize(
    "title",
    [
        "feat: add distribute_items",
        "fix(drive): stop before buildings",
        "perf(mod): cache prototype lookups",
        "docs: explain releases",
        "test(calc): cover belt tiers",
        "ci: release automation with yeet, conventional PR titles, mod zip on releases",
        "chore: release v0.4.0",
        "refactor(vision)!: drop filter_known",
        "build: read the package version from the mod manifest",
        "revert: feat: add distribute_items",
        "feat!: rename tools",
        "fix(route-belt): keep lanes",
    ],
)
def test_accepts_conventional_titles(title):
    assert check_pr_title.problem(title) is None


@pytest.mark.parametrize(
    "title",
    [
        "Release mod 0.3.8",
        "Vehicle fight: no friendly fire",
        "feature: add a tool",
        "style: format",
        "Feat: add a tool",
        "feat:add a tool",
        "feat: ",
        "feat:  leading space",
        "feat(): empty scope",
        "feat(Drive): upper-case scope",
        "feat (drive): space before scope",
        "feat!(drive): bang before scope",
        "fix: trailing space ",
        "",
        "feat: two\nlines",
    ],
)
def test_rejects_other_titles(title):
    msg = check_pr_title.problem(title)
    assert msg is not None
    assert "type(scope)!: description" in msg


def _env(title: str | None) -> dict[str, str]:
    env = os.environ.copy()
    env.pop("PR_TITLE", None)
    if title is not None:
        env["PR_TITLE"] = title
    return env


def test_cli_reads_title_from_environment():
    bad = subprocess.run([sys.executable, str(SCRIPT)], env=_env("Release mod 0.3.8"), capture_output=True, text=True)
    assert bad.returncode == 1
    assert "feat, fix, perf" in bad.stdout + bad.stderr
    good = subprocess.run([sys.executable, str(SCRIPT)], env=_env("ci: check pull request titles"), capture_output=True, text=True)
    assert good.returncode == 0, good.stdout + good.stderr


def test_cli_fails_without_title():
    res = subprocess.run([sys.executable, str(SCRIPT)], env=_env(None), capture_output=True, text=True)
    assert res.returncode == 1
