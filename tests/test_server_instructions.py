"""FACTORIO_MCP_INSTRUCTIONS=short|full: the server instructions every agent
gets in its context. full (default) is the whole world model; short keeps
only the rules whose violation costs a failed build."""

from __future__ import annotations

import argparse

import pytest

from factorio_mcp.cli import _server_env, config_from
from factorio_mcp.game import Config
from factorio_mcp.server import INSTRUCTIONS, build_app, instructions_for


def _args(**kw):
    base = dict(host=None, port=None, password=None, character=None, takeover=False)
    base.update(kw)
    return argparse.Namespace(**base)


def test_default_is_full(monkeypatch):
    monkeypatch.delenv("FACTORIO_MCP_INSTRUCTIONS", raising=False)
    cfg = config_from(_args())
    assert cfg.instructions == "full"
    text = instructions_for(Config(character="Bob"))
    assert text == INSTRUCTIONS.format(character="Bob", wait=0.0)


def test_env_selects_short(monkeypatch):
    monkeypatch.setenv("FACTORIO_MCP_INSTRUCTIONS", " Short ")
    assert config_from(_args()).instructions == "short"


def test_unknown_value_falls_back_to_full(monkeypatch, capsys):
    monkeypatch.setenv("FACTORIO_MCP_INSTRUCTIONS", "tiny")
    assert config_from(_args()).instructions == "full"
    assert "FACTORIO_MCP_INSTRUCTIONS" in capsys.readouterr().err


def test_short_carries_the_core_rules():
    text = instructions_for(Config(character="AnnaAussenposten", instructions="short"))
    assert 400 <= len(text) <= 600, len(text)
    assert '"AnnaAussenposten"' in text
    assert "y grows SOUTH" in text
    for d in ("0=north", "4=east", "8=south", "12=west"):
        assert d in text
    assert "cancels every job queued after it" in text
    assert "not after your queued jobs" in text
    assert "ALERTS" in text
    assert "player mechanics" in text
    assert len(text) < len(instructions_for(Config(character="AnnaAussenposten"))) / 4


def test_server_env_passes_mode_to_child(monkeypatch):
    monkeypatch.delenv("FACTORIO_MCP_INSTRUCTIONS", raising=False)
    env = _server_env(Config(instructions="short"))
    assert env["FACTORIO_MCP_INSTRUCTIONS"] == "short"


@pytest.mark.parametrize("mode", ["short", "full"])
def test_build_app_uses_mode(mode):
    cfg = Config(character="Rudi", instructions=mode)
    app = build_app(cfg)
    assert app.instructions == instructions_for(cfg)
