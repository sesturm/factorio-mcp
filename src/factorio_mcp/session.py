"""Resumable session tokens: rebinding one's own character at once.

The mod keeps each character's binding (session token + last activity) in
the save and refuses a different session for 60 s (the lease). Without help,
every MCP process starts with a fresh token, so after a crash, a client
restart or a game-server restart the character stays locked for a minute
although the session holding it is gone.

Each MCP process therefore keeps its token in a small per-server, per-character
file under the user's state directory and holds an exclusive lock on that
file for as long as it runs. A new process that gets the lock knows the
previous holder has ended (the OS drops the lock with the process, even on a
crash) and reuses its token: the mod sees the same session and binds without
waiting. A process that cannot get the lock runs next to a live holder; it
takes a fresh token, leaves the file alone, and is refused by the mod like
any other second session. Sessions from another user account or another
machine never see the file, so they are protected by the lease as before.
A token file that is a symlink, belongs to another account or is readable
by others is not trusted (no resume).
"""

from __future__ import annotations

import hashlib
import os
import re
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import IO, Any

try:  # POSIX
    import fcntl
except ImportError:  # pragma: no cover - Windows
    fcntl = None  # type: ignore[assignment]
try:  # Windows
    import msvcrt
except ImportError:
    msvcrt = None  # type: ignore[assignment]

RESUME_SUPPORTED = fcntl is not None or msvcrt is not None

_TOKEN_RE = re.compile(r"[0-9a-f]{32}")
_UNSAFE = re.compile(r"[^A-Za-z0-9._-]")


def state_dir() -> Path:
    base = os.environ.get("XDG_STATE_HOME") or os.path.join(os.path.expanduser("~"), ".local", "state")
    return Path(base) / "factorio-mcp"


def token_path(key: str) -> Path:
    # readable part for people, digest of the whole key so that names the mod
    # tells apart ("ore 1", "ore_1") never share a file
    digest = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
    return state_dir() / "sessions" / f"{_UNSAFE.sub('_', key)}-{digest}.session"


@dataclass
class SessionClaim:
    token: str
    resumed: bool = False  # the token came from an earlier, ended process
    path: Path | None = None  # set while this process owns the token file
    _fh: IO[Any] | None = field(default=None, repr=False)

    def release(self) -> None:
        """Drops the lock (the process ending does the same)."""
        fh, self._fh, self.path = self._fh, None, None
        if fh is not None:
            try:
                _unlock(fh)
            finally:
                fh.close()


def _try_lock(fh: IO[Any]) -> bool:
    try:
        if fcntl is not None:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        else:  # pragma: no cover - Windows
            fh.seek(0)
            msvcrt.locking(fh.fileno(), msvcrt.LK_NBLCK, 1)
        return True
    except OSError:
        return False


def _unlock(fh: IO[Any]) -> None:
    try:
        if fcntl is not None:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
        else:  # pragma: no cover - Windows
            fh.seek(0)
            msvcrt.locking(fh.fileno(), msvcrt.LK_UNLCK, 1)
    except OSError:
        pass


def _close(fh: IO[Any]) -> None:
    try:
        fh.close()
    except OSError:
        pass


def _private(fh: IO[Any]) -> bool | None:
    """True when only we can read the file; False when it is ours but others
    could read it (made private now, its token no longer trusted); None when
    it belongs to another account."""
    if not hasattr(os, "getuid"):  # pragma: no cover - Windows: the profile directory is private
        return True
    st = os.fstat(fh.fileno())
    if st.st_uid != os.getuid():
        return None
    if st.st_mode & 0o077:
        os.fchmod(fh.fileno(), 0o600)
        return False
    return True


def claim(key: str) -> SessionClaim:
    """The session token for `key` (host:port/character): the previous
    process's token when no live process holds it, otherwise a fresh one.
    Never fails: any file problem just means no resume."""
    fresh = uuid.uuid4().hex
    if not RESUME_SUPPORTED:
        return SessionClaim(fresh)
    path = token_path(key)
    try:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        # never follow a symlink planted where the token file belongs
        fd = os.open(path, os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
        fh = os.fdopen(fd, "r+", encoding="ascii", errors="replace")
    except OSError:
        return SessionClaim(fresh)
    if not _try_lock(fh):
        _close(fh)
        return SessionClaim(fresh)  # a live process holds this character's token
    try:
        private = _private(fh)
        if private is None:  # another account's file: leave it alone
            _unlock(fh)
            _close(fh)
            return SessionClaim(fresh)
        fh.seek(0)
        old = fh.read(64).strip()
        if private and _TOKEN_RE.fullmatch(old):
            return SessionClaim(old, resumed=True, path=path, _fh=fh)
        fh.seek(0)
        fh.truncate()
        fh.write(fresh + "\n")
        fh.flush()
        os.fsync(fh.fileno())
        return SessionClaim(fresh, path=path, _fh=fh)
    except OSError:
        # `fresh` may be in the file already, and the file is unlocked now: a
        # later process could resume it while this one runs, so bind with another
        _unlock(fh)
        _close(fh)
        return SessionClaim(uuid.uuid4().hex)
