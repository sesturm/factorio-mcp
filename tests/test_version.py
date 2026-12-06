"""The MCP server and the mod share one version number: the release tool bumps
only the mod manifest, and the Python package reads its version from it."""

from __future__ import annotations

import json
from importlib.metadata import version
from pathlib import Path

MANIFEST = Path(__file__).resolve().parents[1] / "mod" / "factorio-mcp" / "info.json"


def test_package_version_matches_mod_manifest():
    manifest_version = json.loads(MANIFEST.read_text(encoding="utf-8"))["version"]
    assert version("factorio-mcp") == manifest_version


def test_mcp_server_reports_the_mod_manifest_version():
    # MCP clients see this in serverInfo.version on initialize.
    from factorio_mcp.game import Config
    from factorio_mcp.server import build_app

    manifest_version = json.loads(MANIFEST.read_text(encoding="utf-8"))["version"]
    app = build_app(Config(eager_bind=False))
    assert app._lowlevel_server.version == manifest_version
