"""Tests for the shared filesystem helpers.

The write helpers carry the crash-safety contract. A follow-up
`docker compose ...` must never see a half-written file. The tests pin
that contract directly instead of relying on the renderers' indirect
coverage.
"""

from __future__ import annotations

import os
import pathlib
import resource
import stat
from collections.abc import Callable
from pathlib import Path
from typing import Any

import pytest

from webtrees_installer._io import atomic_write, atomic_write_all, read_env_file


def test_atomic_write_creates_file(tmp_path: Path) -> None:
    target = tmp_path / "out.txt"
    atomic_write(target, "hello")
    assert target.read_text() == "hello"
    # The sibling temp must not linger after a successful swap.
    assert not (tmp_path / "out.txt.tmp").exists()


def test_atomic_write_replace_failure_preserves_original(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """If the rename swap fails, the prior good file is left untouched."""
    target = tmp_path / "out.txt"
    target.write_text("ORIGINAL")

    real_replace = pathlib.Path.replace

    def boom(self: Path, *args: object, **kwargs: object) -> Path:
        if self.name == "out.txt.tmp":
            raise OSError("simulated rename failure")
        return real_replace(self, *args, **kwargs)

    monkeypatch.setattr(pathlib.Path, "replace", boom)

    with pytest.raises(OSError, match="simulated rename failure"):
        atomic_write(target, "NEW")

    # The target keeps the prior content; the partial write sits in .tmp.
    assert target.read_text() == "ORIGINAL"


def _write_all(path: Path, content: str) -> None:
    atomic_write_all([(path, content)])


@pytest.mark.parametrize("write", [atomic_write, _write_all])
def test_a_private_file_stays_private(
    tmp_path: Path, write: Callable[[Path, str], None]
) -> None:
    """The .env holds passwords, and its owner can have closed it to others."""
    target = tmp_path / ".env"
    target.write_text("old, and longer than the new content")
    target.chmod(0o600)

    write(target, "new")

    assert target.read_text() == "new"
    assert stat.S_IMODE(target.stat().st_mode) == 0o600


@pytest.mark.skipif(os.geteuid() != 0, reason="only root can give a file away")
@pytest.mark.parametrize("write", [atomic_write, _write_all])
def test_a_rewritten_file_keeps_its_owner(
    tmp_path: Path, write: Callable[[Path, str], None]
) -> None:
    """The installer runs as root, and a private file of root shuts the caller out."""
    target = tmp_path / ".env"
    target.write_text("old")
    os.chown(target, 1234, 5678)

    write(target, "new")

    assert (target.stat().st_uid, target.stat().st_gid) == (1234, 5678)


def test_a_half_written_private_file_is_private(tmp_path: Path) -> None:
    """A full disk leaves a part of the content in the temporary file."""
    target = tmp_path / ".env"
    target.write_text("old")
    target.chmod(0o600)

    limits = resource.getrlimit(resource.RLIMIT_FSIZE)
    resource.setrlimit(resource.RLIMIT_FSIZE, (4, limits[1]))
    try:
        with pytest.raises(OSError, match="File too large"):
            atomic_write(target, "a password longer than a buffer" * 10000)
    finally:
        resource.setrlimit(resource.RLIMIT_FSIZE, limits)

    left = tmp_path / ".env.tmp"
    assert left.read_text() == "a pa"
    assert stat.S_IMODE(left.stat().st_mode) == 0o600


def test_a_private_file_is_never_open_to_others(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Another account could open the file before its mode is set and read it later."""
    target = tmp_path / ".env"
    target.write_text("old")
    target.chmod(0o600)
    left = tmp_path / ".env.tmp"
    left.write_text("of an interrupted run")
    left.chmod(0o644)
    modes = []
    real_fchown = os.fchown

    def spy(descriptor: int, user: int, group: int) -> None:
        modes.append(stat.S_IMODE(os.fstat(descriptor).st_mode))
        real_fchown(descriptor, user, group)

    monkeypatch.setattr(os, "fchown", spy)
    with left.open() as early_reader:
        atomic_write(target, "new")
        assert early_reader.read() == "of an interrupted run"

    assert modes == [0o600]


def test_a_foreign_temporary_file_gets_no_content(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Another account of the folder can create the file at the last moment."""
    target = tmp_path / ".env"
    target.write_text("old")
    left = tmp_path / ".env.tmp"
    real_open = os.open

    def create_first(path: Any, *args: Any, **kwargs: Any) -> int:
        left.write_text("foreign")
        return real_open(path, *args, **kwargs)

    monkeypatch.setattr(os, "open", create_first)
    with pytest.raises(FileExistsError):
        atomic_write(target, "a password")

    assert left.read_text() == "foreign"
    assert target.read_text() == "old"


@pytest.mark.parametrize("write", [atomic_write, _write_all])
def test_a_new_file_gets_the_default_mode(
    tmp_path: Path, write: Callable[[Path, str], None]
) -> None:
    """The installer runs as root, and the caller has to read its files."""
    umask = os.umask(0o022)
    try:
        write(tmp_path / "compose.yaml", "new")
    finally:
        os.umask(umask)

    assert stat.S_IMODE((tmp_path / "compose.yaml").stat().st_mode) == 0o644


def test_a_file_that_cannot_be_given_away_is_written_with_the_default_mode(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A private file of another owner would shut the caller out."""
    target = tmp_path / ".env"
    target.write_text("old")
    target.chmod(0o600)

    def refuse(*_arguments: int) -> None:
        raise PermissionError("not permitted")

    monkeypatch.setattr(os, "fchown", refuse)
    atomic_write(target, "new")

    assert target.read_text() == "new"
    assert stat.S_IMODE(target.stat().st_mode) == 0o644


def test_a_file_system_without_modes_takes_the_content(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Some network and removable drives refuse to change a mode."""
    target = tmp_path / ".env"
    target.write_text("old")

    def refuse(*_arguments: int) -> None:
        raise PermissionError("not permitted")

    monkeypatch.setattr(os, "fchmod", refuse)
    atomic_write(target, "new")

    assert target.read_text() == "new"


def test_atomic_write_all_writes_every_file(tmp_path: Path) -> None:
    files = [
        (tmp_path / "compose.yaml", "compose"),
        (tmp_path / ".env", "env"),
        (tmp_path / "Makefile", "make"),
    ]
    atomic_write_all(files)
    assert (tmp_path / "compose.yaml").read_text() == "compose"
    assert (tmp_path / ".env").read_text() == "env"
    assert (tmp_path / "Makefile").read_text() == "make"
    for path, _ in files:
        assert not path.with_suffix(path.suffix + ".tmp").exists()


def test_atomic_write_all_writes_all_temps_before_any_swap(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A failure writing the 2nd temp must leave EVERY target unswapped.

    This is the discriminator between the new "write all temps, then swap
    all" ordering and the old "write+swap per file" loop: if the first
    file had already been swapped when the second write fails, the first
    original would be clobbered. Seed three originals, blow up on the
    second temp write, and assert all three originals survive intact.
    """
    a = tmp_path / "compose.yaml"
    b = tmp_path / ".env"
    c = tmp_path / "Makefile"
    a.write_text("ORIG-A")
    b.write_text("ORIG-B")
    c.write_text("ORIG-C")

    real_open = os.open

    def boom(path: Any, *args: Any, **kwargs: Any) -> int:
        if Path(path).name == ".env.tmp":
            raise OSError("simulated write failure")
        return real_open(path, *args, **kwargs)

    monkeypatch.setattr(os, "open", boom)

    with pytest.raises(OSError, match="simulated write failure"):
        atomic_write_all([(a, "NEW-A"), (b, "NEW-B"), (c, "NEW-C")])

    assert a.read_text() == "ORIG-A"
    assert b.read_text() == "ORIG-B"
    assert c.read_text() == "ORIG-C"


def test_read_env_file_reads_past_a_comment_in_another_encoding(tmp_path: Path) -> None:
    """A hand-edited comment that is not UTF-8 does not stop a repeated run."""
    path = tmp_path / ".env"
    path.write_bytes("# für Müller\nENFORCE_HTTPS=TRUE\n".encode("latin-1"))

    assert read_env_file(path, errors="replace") == {"ENFORCE_HTTPS": "TRUE"}


def test_read_env_file_refuses_a_value_in_another_encoding(tmp_path: Path) -> None:
    """The dev wizard writes the values back, so a damaged password must not
    come out of the reader."""
    path = tmp_path / ".env"
    path.write_bytes("MARIADB_PASSWORD=Müller\n".encode("latin-1"))

    with pytest.raises(UnicodeDecodeError):
        read_env_file(path)


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        pytest.param("export KEY=a\n", {"KEY": "a"}, id="exported, as switch reads it"),
        pytest.param("export\tKEY=a\n", {"KEY": "a"}, id="exported with a tab"),
        pytest.param("exportKEY=a\n", {"exportKEY": "a"}, id="name that starts with export"),
        pytest.param("KEY=a=b\n", {"KEY": "a=b"}, id="value with an equals sign"),
        pytest.param("KEY=a\nKEY=b\n", {"KEY": "b"}, id="last assignment wins"),
        pytest.param(" KEY = a \n", {"KEY": "a"}, id="spaces around key and value"),
        pytest.param("# KEY=a\nKEY\n", {}, id="comment and line without assignment"),
        pytest.param("\n   \nKEY=a\n", {"KEY": "a"}, id="blank lines"),
    ],
)
def test_read_env_file_reads_an_assignment(
    tmp_path: Path, text: str, expected: dict[str, str]
) -> None:
    """Each form can stand in a file that was edited by hand."""
    path = tmp_path / ".env"
    path.write_text(text)

    assert read_env_file(path) == expected


def test_read_env_file_is_empty_without_a_file(tmp_path: Path) -> None:
    """A first run has no `.env` to take defaults from."""
    assert read_env_file(tmp_path / ".env") == {}
