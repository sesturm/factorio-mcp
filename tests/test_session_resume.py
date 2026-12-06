"""Offline tests for resuming one's own binding (issue #19): an MCP process
keeps its session token in a per-character file it holds locked while it
runs. A later process for the same character on the same machine (after a
crash, a client restart or a game-server restart) reuses the token, so the
mod sees the same session and binds at once instead of refusing for the
60 s lease. A process that is still alive keeps its lock, so a second,
concurrent session gets a fresh token and is refused as before."""
import asyncio
import os
import signal
import subprocess
import sys
import textwrap

import pytest

from factorio_mcp import session as sess
from factorio_mcp.game import Config, Game

pytestmark = pytest.mark.skipif(not sess.RESUME_SUPPORTED, reason="no file locking on this platform")

KEY = "127.0.0.1:27015/coal"


@pytest.fixture(autouse=True)
def state_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    return tmp_path


def test_first_claim_creates_a_token():
    c = sess.claim(KEY)
    try:
        assert len(c.token) == 32 and not c.resumed
        assert c.path is not None and c.path.read_text().strip() == c.token
    finally:
        c.release()


def test_next_process_resumes_the_released_token():
    first = sess.claim(KEY)
    first.release()
    second = sess.claim(KEY)
    try:
        assert second.token == first.token and second.resumed
    finally:
        second.release()


def test_a_live_holder_keeps_its_token():
    holder = sess.claim(KEY)
    try:
        other = sess.claim(KEY)  # a second session while the first still runs
        try:
            assert other.token != holder.token and not other.resumed
            assert other.path is None  # it never owns (or rewrites) the file
            assert holder.path.read_text().strip() == holder.token
        finally:
            other.release()
    finally:
        holder.release()
    # the second session did not displace the first's token
    again = sess.claim(KEY)
    try:
        assert again.token == holder.token
    finally:
        again.release()


def test_tokens_are_per_server_and_character():
    a = sess.claim(KEY)
    b = sess.claim("127.0.0.1:27015/iron")
    c = sess.claim("127.0.0.1:27099/coal")
    try:
        assert len({a.token, b.token, c.token}) == 3
    finally:
        for x in (a, b, c):
            x.release()


def test_garbage_in_the_file_is_replaced():
    c = sess.claim(KEY)
    path = c.path
    c.release()
    path.write_text("not a token\n")
    d = sess.claim(KEY)
    try:
        assert not d.resumed and len(d.token) == 32
        assert path.read_text().strip() == d.token
    finally:
        d.release()


def test_a_killed_process_releases_its_token():
    """A process killed without any cleanup (crash, SIGKILL) frees the lock,
    so the next process resumes its session."""
    script = textwrap.dedent(f"""
        import sys, time
        from factorio_mcp import session
        c = session.claim({KEY!r})
        print(c.token, flush=True)
        time.sleep(60)
    """)
    p = subprocess.Popen([sys.executable, "-c", script], stdout=subprocess.PIPE, text=True, env=os.environ.copy())
    try:
        token = p.stdout.readline().strip()
        assert len(token) == 32
        busy = sess.claim(KEY)  # still alive: not ours
        assert busy.token != token
        busy.release()
    finally:
        p.send_signal(signal.SIGKILL if hasattr(signal, "SIGKILL") else signal.SIGTERM)
        p.wait(timeout=10)
        p.stdout.close()
    resumed = sess.claim(KEY)
    try:
        assert resumed.token == token and resumed.resumed
    finally:
        resumed.release()


class BindRecorder:
    """Stands in for the Bridge: records the session each bind used."""

    def __init__(self, session):
        self.session = session
        self.binds = []

    async def connect_and_bind(self, takeover=False):
        self.binds.append(self.session)
        return {"ping": {"mod_version": "0.3.7", "tick": 0},
                "body": {"position": {"x": 0, "y": 0}}}

    async def call(self, method, params=None, _rebound=False):
        return {}


def game_with_recorder():
    g = Game(Config(character="coal"))
    g._bridge = BindRecorder(g._bridge.session)
    return g


def test_game_binds_with_the_previous_processes_session():
    first = game_with_recorder()
    asyncio.run(first.bridge())
    asyncio.run(first.close())  # the process ends
    second = game_with_recorder()
    asyncio.run(second.bridge())
    try:
        assert second._bridge.binds == first._bridge.binds  # same token: the mod sees the same session
    finally:
        asyncio.run(second.close())


def test_two_live_games_use_different_sessions():
    a = game_with_recorder()
    b = game_with_recorder()
    asyncio.run(a.bridge())
    asyncio.run(b.bridge())
    try:
        assert a._bridge.binds[0] != b._bridge.binds[0]
    finally:
        asyncio.run(a.close())
        asyncio.run(b.close())


def test_rebinding_keeps_the_session():
    g = game_with_recorder()
    asyncio.run(g.bridge())
    g.lost_binding()
    asyncio.run(g.bridge())
    try:
        assert len(g._bridge.binds) == 2 and g._bridge.binds[0] == g._bridge.binds[1]
    finally:
        asyncio.run(g.close())


# ------------------------------------------------------------ review follow-ups

def test_names_differing_only_in_unsafe_characters_get_their_own_files():
    """The mod tells "ore 1" and "ore_1" apart: so do the session files."""
    assert sess.token_path("127.0.0.1:27015/ore 1") != sess.token_path("127.0.0.1:27015/ore_1")
    a = sess.claim("127.0.0.1:27015/ore 1")
    b = sess.claim("127.0.0.1:27015/ore_1")
    try:
        assert a.path is not None and b.path is not None and a.path != b.path
    finally:
        a.release()
        b.release()


class FailingFile:
    """Wraps the token file: fsync (or flush and close) fail like a full disk."""

    def __init__(self, fh, fail_close):
        self._fh = fh
        self._fail_close = fail_close

    def __getattr__(self, name):
        return getattr(self._fh, name)

    def flush(self):
        if self._fail_close:
            raise OSError("disk full")
        self._fh.flush()

    def close(self):
        self._fh.close()
        if self._fail_close:
            raise OSError("disk full")


def test_a_failed_fsync_returns_a_token_other_than_the_written_one(monkeypatch):
    """The written token is left behind unlocked: a later process may resume
    it, so this process must not bind with it."""
    def no_fsync(fd):
        raise OSError("fsync failed")

    monkeypatch.setattr(sess.os, "fsync", no_fsync)
    c = sess.claim(KEY)
    assert c.path is None and len(c.token) == 32
    assert c.token != sess.token_path(KEY).read_text().strip()


def test_a_failing_close_still_returns_a_token(monkeypatch):
    real = sess.os.fdopen
    monkeypatch.setattr(sess.os, "fdopen", lambda *a, **k: FailingFile(real(*a, **k), fail_close=True))
    c = sess.claim(KEY)  # must not raise: storage trouble only costs the resume
    assert c.path is None and len(c.token) == 32


@pytest.mark.skipif(not hasattr(os, "getuid"), reason="POSIX permissions")
def test_a_token_file_others_can_read_is_not_resumed(state_dir):
    c = sess.claim(KEY)
    path, token = c.path, c.token
    c.release()
    os.chmod(path, 0o644)
    d = sess.claim(KEY)
    try:
        assert not d.resumed and d.token != token
        assert (os.stat(path).st_mode & 0o077) == 0
    finally:
        d.release()


@pytest.mark.skipif(not hasattr(os, "O_NOFOLLOW"), reason="no O_NOFOLLOW")
def test_a_symlinked_token_file_is_not_used(state_dir):
    target = state_dir / "elsewhere"
    target.write_text("a" * 32 + "\n")
    path = sess.token_path(KEY)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.symlink_to(target)
    c = sess.claim(KEY)
    assert c.path is None and not c.resumed and c.token != "a" * 32
    assert target.read_text() == "a" * 32 + "\n"


class RefusingBind(BindRecorder):
    """The first bind fails (wrong RCON password, unreachable server, ...)."""

    fail = True

    async def connect_and_bind(self, takeover=False):
        if self.fail:
            raise ConnectionError("rcon refused the password")
        return await super().connect_and_bind(takeover)


def test_a_process_that_never_bound_does_not_keep_the_token():
    g = Game(Config(character="coal"))
    g._bridge = RefusingBind(g._bridge.session)
    with pytest.raises(ConnectionError):
        asyncio.run(g.bridge())
    other = sess.claim(g._queue_key())  # a correctly configured successor
    try:
        assert other.path is not None  # it owns the file: the failed process let go
    finally:
        other.release()
    asyncio.run(g.close())


def test_a_failed_rebind_keeps_the_token():
    g = Game(Config(character="coal"))
    g._bridge = RefusingBind(g._bridge.session)
    g._bridge.fail = False
    asyncio.run(g.bridge())
    g.lost_binding()
    g._bridge.fail = True
    with pytest.raises(ConnectionError):
        asyncio.run(g.bridge())
    other = sess.claim(g._queue_key())
    try:
        assert other.path is None  # the mod knows our token: we keep it
    finally:
        other.release()
        asyncio.run(g.close())
