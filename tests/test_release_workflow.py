"""Trust boundaries of .github/workflows/release.yml that a reviewer cannot see in a
test of the scripts alone: the job with the write token runs only code from the
workflow's own commit, never from the release tag or the build."""

from __future__ import annotations

import re
from pathlib import Path

WORKFLOW = (Path(__file__).resolve().parents[1] / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")


def job(name: str) -> str:
    m = re.search(rf"^  {re.escape(name)}:\n(.*?)(?=^  [a-z][a-z0-9-]*:\n|\Z)", WORKFLOW, re.S | re.M)
    assert m, f"job {name} not found"
    return m.group(1)


def test_publish_runs_the_verifier_from_the_workflow_commit():
    publish = job("publish-zip")
    assert "ref: ${{ github.sha }}" in publish
    assert "python3 -I verifier/scripts/release_asset.py verify-payload" in publish
    assert "python3 -I verifier/scripts/release_asset.py prepare-upload" in publish
    assert "tagged/scripts" not in publish


def test_publish_takes_only_the_mod_tree_from_the_tag():
    publish = job("publish-zip")
    tagged = publish[publish.index("path: tagged") - 400 : publish.index("path: tagged") + 400]
    assert "refs/tags/" in tagged
    sparse = re.search(r"path: tagged\n(?:.*\n)*?\s+sparse-checkout: (.*)\n", publish)
    assert sparse and sparse.group(1).strip() == "mod/factorio-mcp/"


def test_only_publish_can_write():
    for name in ("plan-zip", "build-zip"):
        assert "contents: write" not in job(name)
    assert "permissions:\n      contents: write" in job("publish-zip")


def test_build_uses_the_workflow_checker_and_the_tag_tree():
    build = job("build-zip")
    assert "checker/scripts/release_asset.py verify" in build
    assert "ref: refs/tags/${{ needs.plan-zip.outputs.tag }}" in build
    assert "GH_TOKEN" not in build


def test_no_asset_ids_travel_between_jobs():
    # The publisher re-reads the release; a plan made before the build cannot be stale.
    assert "delete" not in job("plan-zip").split("outputs:")[1].split("steps:")[0]
    assert "outputs.delete" not in WORKFLOW


def test_release_runs_never_overlap():
    top = WORKFLOW.split("\njobs:\n")[0]
    assert "group: release-${{ github.repository }}" in top
    assert "cancel-in-progress: false" in top
