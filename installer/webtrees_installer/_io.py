"""Shared filesystem helpers for the wizard.

Kept tiny on purpose: the two renderers (`render.py` for compose+env in
standalone mode, `dev_flow.py` for the dev `.env`) share the same
"never leave a half-written file in /work" contract, and the only way
to keep them aligned is to make them call the same helper. Both flows
also share the reader for the `.env` of an earlier run.
"""

from __future__ import annotations

import contextlib
import os
import re
import stat
from pathlib import Path


def _write_temporary(path: Path, content: str) -> Path:
    """Write content to the sibling .tmp file of path and return that file.

    An existing file passes its owner and its mode on, so that a private
    `.env` stays private and readable for its owner. When the owner cannot
    be set, the file gets the default mode.
    """
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.unlink(missing_ok=True)
    current = path.stat() if path.exists() else None
    # The successor of a file is closed to others from the start, because an
    # account that opens it early can read it later.
    created_mode = 0o666 if current is None else 0o600
    descriptor = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, created_mode)
    with open(descriptor, "w") as handle:
        if current is not None:
            mode = stat.S_IMODE(current.st_mode)
            try:
                os.fchown(descriptor, current.st_uid, current.st_gid)
            except OSError:
                # A private file of root would shut the caller out.
                mode = 0o644
            # A file system without modes still takes the content.
            with contextlib.suppress(OSError):
                os.fchmod(descriptor, mode)
        handle.write(content)
    return tmp


def atomic_write(path: Path, content: str) -> None:
    """Write content to path via a sibling .tmp file + os.replace swap.

    A Ctrl-C before `Path.replace` leaves the content, complete or not,
    in `<path>.tmp` and not at `<path>` itself, so a
    follow-up `docker compose ...` always sees either the prior good
    file or the fully-rendered new one.
    """
    _write_temporary(path, content).replace(path)


def atomic_write_all(files: list[tuple[Path, str]]) -> None:
    """Write several files with the smallest practical cross-file window.

    Every temp file is written first; only then do the ``Path.replace``
    swaps run back-to-back with no rendering / I/O in between. That shrinks
    the interruption window to the gap between bare ``rename(2)`` syscalls,
    instead of the much wider window left by N separate ``atomic_write``
    calls (each of which wrote its temp file just before swapping it).

    This is NOT true cross-file atomicity — a crash between two
    ``replace`` calls can still leave file A swapped and file B not, which
    no POSIX primitive prevents without a transactional filesystem. It is
    the practical minimum, and the only honest guarantee the renderers can
    make about their multi-file output.

    A failure during the staging loop (e.g. ENOSPC writing the 2nd temp)
    leaves already-written ``*.tmp`` orphans on disk but never a
    half-swapped real file — no ``replace`` has run yet. The orphans are
    benign, because compose never reads ``*.tmp`` and the next run removes them.
    """
    staged = [(_write_temporary(path, content), path) for path, content in files]
    for tmp, path in staged:
        tmp.replace(path)


def read_env_file(path: Path, *, errors: str = "strict") -> dict[str, str]:
    """Read the assignments of an existing `.env`, empty when there is none.

    Best effort for the defaults of a repeated run. The values stay as
    written, so quotes and trailing comments are part of them. A caller that
    writes values back keeps `errors` strict, because `replace` would hand
    over a damaged value without a notice.
    """
    if not path.is_file():
        return {}
    values: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8", errors=errors).splitlines():
        if line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        values[re.sub(r"^export\s+", "", key.strip())] = value.strip()
    return values
