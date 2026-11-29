"""The agent files of the Factorio project name MCP tools as
mcp__factorio-<figure>__<tool>. A tool that the server doesn't register is
silently unavailable to the agent, so every name must exist."""

from __future__ import annotations

import re
from pathlib import Path

import pytest

from factorio_mcp.game import Config
from factorio_mcp.server import build_app

AGENTS_DIR = Path("/home/ssturm/factorio/.claude/agents")
NOT_OURS = {"factorio-calc"}  # the calculator is a different MCP server


def registered_tools() -> set[str]:
    app = build_app(Config(eager_bind=False))
    return {t.name for t in app._tool_manager.list_tools()}


def test_registered_tools_include_basics():
    names = registered_tools()
    assert {"status", "walk_to", "job_wait", "read_chat", "say", "respawn"} <= names


@pytest.mark.skipif(not AGENTS_DIR.is_dir(), reason="project agent files not present")
def test_agent_files_name_only_registered_tools():
    names = registered_tools()
    bad = []
    for md in sorted(AGENTS_DIR.glob("*.md")):
        for m in re.finditer(r"mcp__(factorio-[a-z0-9-]+?)__([A-Za-z0-9_]+)", md.read_text(encoding="utf-8")):
            server, tool = m.groups()
            if server in NOT_OURS:
                continue
            if tool not in names:
                bad.append(f"{md.name}: {m.group(0)}")
    assert not bad, "unknown tools in agent files:\n" + "\n".join(bad)


# Tools that come in pairs: an agent allowed the first must also get the
# second, or it can set something it cannot take back (0.3.3: robot
# deconstruction marks).
PAIRS = {"deconstruct": "cancel_deconstruction"}


def test_pairs_are_registered():
    names = registered_tools()
    for a, b in PAIRS.items():
        assert a in names and b in names, f"{a} / {b} not both registered"


@pytest.mark.skipif(not AGENTS_DIR.is_dir(), reason="project agent files not present")
def test_agent_files_carry_tool_pairs():
    bad = []
    for md in sorted(AGENTS_DIR.glob("*.md")):
        text = md.read_text(encoding="utf-8")
        for server in sorted(set(re.findall(r"mcp__(factorio-[a-z0-9-]+?)__", text)) - NOT_OURS):
            for a, b in PAIRS.items():
                if f"mcp__{server}__{a}" in text and f"mcp__{server}__{b}" not in text:
                    bad.append(f"{md.name}: mcp__{server}__{a} without mcp__{server}__{b}")
    assert not bad, "agent files miss a paired tool:\n" + "\n".join(bad)
