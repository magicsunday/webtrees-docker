"""Checks of the standalone options for the database, the bind paths and reused volumes."""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING

from webtrees_installer._byod_invariants import (
    CLI_FLAGS,
    external_db_db_data_path_conflict_error,
    external_db_host_error,
    external_db_password_file_error,
    reuse_volumes_conflict_error,
)
from webtrees_installer._docker import run_docker
from webtrees_installer._term import Term
from webtrees_installer.prompts import PromptError

if TYPE_CHECKING:
    from webtrees_installer.flow import StandaloneArgs

# MariaDB unquoted-identifier charset for --external-db-user /
# --external-db-name. Both end up in SQL identifier positions; the
# regex rejects whitespace, quotes, $, =, #, and other characters that
# corrupt the .env line or break the rendered compose YAML's
# `${EXTERNAL_DB_*}` substitution.
_EXTERNAL_DB_IDENTIFIER_RE = re.compile(r"\A[A-Za-z0-9_.\-]+\Z")

# --external-db-host is broader than a SQL identifier — it must also
# accept IPv6 literals (`fd00::1`, `[fd00::1]`, link-local with zone
# suffix `fe80::1%eth0`). The pattern still rejects whitespace, quotes,
# `$`, `=`, `;`, and other characters that would corrupt the .env line
# or the compose YAML substitution.
_EXTERNAL_DB_HOST_RE = re.compile(r"\A[A-Za-z0-9_.\-:\[\]%]+\Z")


def _validate_db_type_compatibility(args: StandaloneArgs) -> None:
    """Reject incompatible combinations of ``--db`` with the BYOD flags.

    SQLite has no network listener (no host:port to point
    ``--use-external-db`` at) and no ``/var/lib/mysql`` directory to
    bind-mount via ``--db-data-path``. ``--reuse-volumes`` IS
    compatible — the ``app`` volume carries the sqlite file the same
    way the bundled MariaDB variant would, so a previous install's
    ``<project>_app`` volume re-mounts cleanly.
    """
    if args.db_type != "sqlite":
        return
    if args.use_external_db:
        raise PromptError(
            "--db sqlite is incompatible with --use-external-db: "
            "SQLite has no network listener to connect to. Use "
            "--db mariadb if you need an external network DB."
        )
    if args.db_data_path is not None:
        raise PromptError(
            "--db sqlite is incompatible with --db-data-path: "
            "SQLite stores its data inside the `app` volume rather "
            "than a MariaDB /var/lib/mysql directory."
        )


def _validate_external_db_inputs(args: StandaloneArgs) -> None:
    """Refuse to render an external-db install with missing or hostile inputs.

    Five distinct surfaces a fat-fingered CLI invocation can hit, each
    with its own single-line fix so the operator does not have to bounce
    between docs and shell history to figure out what is wrong.
    """
    host_error = external_db_host_error(
        use_external_db=args.use_external_db,
        host=args.external_db_host,
        naming=CLI_FLAGS,
    )
    if host_error is not None:
        raise PromptError(host_error)
    password_file_error = external_db_password_file_error(
        use_external_db=args.use_external_db,
        password_file=args.external_db_password_file,
        naming=CLI_FLAGS,
    )
    if password_file_error is not None:
        raise PromptError(password_file_error)
    # The two shared invariant checks above have rejected an empty host /
    # password-file path; narrow the Optional[str] for the flow-only
    # regex / FS checks below without a defensive fallback so the contract
    # is explicit (mirrors the assert at the probe_external_db call site).
    assert args.external_db_host is not None
    assert args.external_db_password_file is not None
    if not _EXTERNAL_DB_HOST_RE.match(args.external_db_host):
        raise PromptError(
            f"--external-db-host contains characters that corrupt .env "
            f"substitution: {args.external_db_host!r}. Allowed: A-Z a-z 0-9 "
            f"_ . - : [ ] % (the colons / brackets / percent are for IPv6 "
            f"literals)."
        )
    for label, value in (
        ("--external-db-user", args.external_db_user),
        ("--external-db-name", args.external_db_name),
    ):
        if not _EXTERNAL_DB_IDENTIFIER_RE.match(value):
            raise PromptError(
                f"{label} contains characters that corrupt .env "
                f"substitution: {value!r}. Allowed: A-Z a-z 0-9 _ . -"
            )
    if not 1 <= args.external_db_port <= 65535:
        raise PromptError(
            f"--external-db-port out of range: {args.external_db_port}. "
            f"Must be between 1 and 65535."
        )
    password_path = Path(args.external_db_password_file)
    # Wrap the read+stat under a single try so a transient FS error (race
    # with the operator moving the file, dangling symlink, EACCES) maps to
    # the same exit-code-2 PromptError channel as every other validation
    # failure here, instead of escaping as a raw Python traceback.
    try:
        if not password_path.is_file():
            raise PromptError(
                f"--external-db-password-file path does not exist or is not a "
                f"regular file: {password_path}"
            )
        # Refuse a zero-byte file fast — mariadb client falls back to "no
        # password" silently, which then surfaces as Access-Denied 30 s into
        # the first request.
        raw = password_path.read_bytes()
        mode = password_path.stat().st_mode & 0o777
    except OSError as exc:
        raise PromptError(
            f"--external-db-password-file unreadable: {password_path}: {exc}"
        ) from exc
    if not raw:
        raise PromptError(
            f"--external-db-password-file is empty: {password_path}. "
            f"Write the operator's MariaDB password into it (no trailing newline)."
        )
    # A file containing only a trailing newline (size 1) passes the
    # size>0 gate but produces a "newline" password that MariaDB rejects
    # 30 s into the first phpfpm request. printf '%s' '<pw>' avoids
    # this; `echo` / heredoc do not.
    if raw != raw.strip():
        raise PromptError(
            f"--external-db-password-file contains leading/trailing whitespace: "
            f"{password_path}. MariaDB sends the file bytes verbatim — strip "
            f"with `printf '%s' '<password>' > {password_path}` and try again."
        )
    # World/group-readable secret file: warn (not fatal — operator's call,
    # may intentionally be group-readable on a shared CI fixture). The
    # warning routes to stderr so the install-banner stdout channel stays
    # clean.
    if mode & 0o077:
        print(
            Term.for_stream(sys.stderr).warning(
                f"warning: --external-db-password-file is mode {mode:04o}; "
                f"chmod 0400 {password_path} for tighter handling."
            ),
            file=sys.stderr,
        )


# Host paths the wizard refuses to bind-mount because container images
# typically chown their data directories recursively on first start.
# Pointing those at a system tree (e.g. /var/log, /etc) rewrites host
# file ownership to the service account inside the container, breaking
# host system files (logging, config, package metadata) silently.
_FORBIDDEN_BIND_TREES = (
    "/bin",
    "/boot",
    "/dev",
    "/etc",
    "/home",
    "/lib",
    "/lib64",
    "/proc",
    "/root",
    "/run",
    "/sbin",
    "/sys",
    "/usr",
    "/var",
)


def _check_path_not_in_forbidden_tree(label: str, path: Path) -> None:
    """Refuse if the path equals `/` or sits under a system directory
    the installer must not bind-mount-and-recursively-chown."""
    resolved = path.resolve()
    if resolved == Path("/"):
        raise PromptError(
            f"{label} cannot be `/`; pick a dedicated path like "
            f"/srv/webtrees/{label.removeprefix('--')}."
        )
    for forbidden in _FORBIDDEN_BIND_TREES:
        forbidden_path = Path(forbidden)
        try:
            resolved.relative_to(forbidden_path)
        except ValueError:
            continue
        raise PromptError(
            f"{label} points at the system tree {resolved}. The "
            f"container's first boot may recursively chown the "
            f"directory to its service account, breaking host system "
            f"files. Use a dedicated path like "
            f"/srv/webtrees/{label.removeprefix('--')} instead."
        )


def _validate_byod_bind_paths(args: StandaloneArgs) -> None:
    """Refuse to render a BYOD bind-mount install with bad host paths.

    Compose accepts a missing source path at `up` time and reports a
    cryptic `mount: <path>: not found`; refusing at install time gives
    the operator the actionable single-line fix instead.

    Mutual-exclusivity with --use-external-db is enforced in
    render._validate, but we mirror the check here so the operator gets
    a PromptError (exit-code 2) with the correct flag names rather than
    a ValueError that bypasses the wizard's error channel.
    """
    db_data_path_error = external_db_db_data_path_conflict_error(
        use_external_db=args.use_external_db,
        db_data_path=args.db_data_path is not None,
        naming=CLI_FLAGS,
    )
    if db_data_path_error is not None:
        raise PromptError(db_data_path_error)
    for label, value in (
        ("--db-data-path", args.db_data_path),
        ("--media-path", args.media_path),
    ):
        if value is None:
            continue
        path = Path(value)
        if not path.is_absolute():
            raise PromptError(
                f"{label} must be an absolute path, got {value!r}. "
                f"Compose bind-mounts resolve against the host root."
            )
        # System-tree check runs before existence — the operator's
        # intent (/var/log vs /srv/...) is the diagnostic that matters
        # most. A non-existent /var/log is still the wrong path.
        _check_path_not_in_forbidden_tree(label, path)
        if not path.exists():
            raise PromptError(
                f"{label} does not exist on the host: {path}. "
                f"Create the directory (mkdir -p {path}) first; the "
                f"container's service user must be able to read+write "
                f"it (chown to the image's mysql / www-data uid)."
            )
        if not path.is_dir():
            raise PromptError(
                f"{label} is not a directory: {path}. "
                f"Bind-mount source must be a directory."
            )
    # MariaDB-signature probe: if --db-data-path is non-empty, refuse
    # unless it carries the marker files mariadb expects (mysql/ subdir
    # OR ibdata1). Catches the operator who points at a postgres
    # datadir, a $HOME, or an unrelated dump dir; mariadb otherwise
    # refuses to initialise but may write partial files into the dir
    # before noticing.
    if args.db_data_path is not None:
        _probe_db_data_path(Path(args.db_data_path))


def _probe_db_data_path(path: Path) -> None:
    """Refuse non-empty --db-data-path that does not look like a MariaDB datadir."""
    try:
        contents = list(path.iterdir())
    except OSError as exc:
        raise PromptError(
            f"--db-data-path {path} is unreadable: {exc}. "
            f"Fix the host permissions or pick a different path."
        ) from exc
    if not contents:
        return  # Empty dir → mariadb initialises fresh; nothing to probe.
    if (path / "PG_VERSION").exists():
        raise PromptError(
            f"--db-data-path {path} contains a PostgreSQL data directory "
            f"(PG_VERSION present). MariaDB will refuse to start; pick a "
            f"different path or convert via pg_dump → mysqldump first."
        )
    if (path / "mysql.sock").exists():
        raise PromptError(
            f"--db-data-path {path} contains a live mysql.sock — another "
            f"mariadb/mysqld is running against this directory. Two "
            f"engines on one data dir corrupts InnoDB. Stop the other "
            f"engine first."
        )
    has_mariadb_marker = (path / "mysql").is_dir() or (path / "ibdata1").exists()
    if not has_mariadb_marker:
        raise PromptError(
            f"--db-data-path {path} is non-empty but does not look like "
            f"a MariaDB/MySQL data directory (no `mysql/` subdir, no "
            f"`ibdata1`). Pass an empty directory for a fresh init, or "
            f"a real DB data dir for reuse."
        )


# Compose project names must match this regex per Docker Engine docs
# (lowercase alnum, _ and - allowed; cannot start with _ or -). Use the
# same shape for --reuse-volumes <project> so a fat-fingered name
# fails fast rather than producing a compose with an external volume
# reference Docker cannot resolve.
_COMPOSE_PROJECT_NAME_RE = re.compile(r"\A[a-z0-9][a-z0-9_-]*\Z")

_DOCKER_PROBE_TIMEOUT_S = 10.0


def _run_docker_probe(argv: list[str]) -> subprocess.CompletedProcess[str]:
    """Run a docker CLI probe with a bounded timeout + OSError handling.

    ``argv`` is the docker subcommand WITHOUT the leading ``docker`` token
    (run_docker prepends it). A daemon that wedges (deadlocked grpc, slow
    snapshotter) otherwise blocks the installer indefinitely; a missing
    docker binary leaks a bare FileNotFoundError past the exit-code-2
    PromptError channel. Both surfaces translate to operator-actionable
    PromptErrors here.
    """
    try:
        return run_docker(argv, timeout=_DOCKER_PROBE_TIMEOUT_S)
    except subprocess.TimeoutExpired as exc:
        raise PromptError(
            f"docker daemon did not respond within "
            f"{_DOCKER_PROBE_TIMEOUT_S:g}s while running "
            f"docker {' '.join(argv)}. Check `docker info` and retry."
        ) from exc
    except OSError as exc:
        raise PromptError(
            f"docker CLI unavailable ({exc}); install docker before "
            f"running the wizard."
        ) from exc


def _validate_byod_reuse_volumes(args: StandaloneArgs) -> None:
    """Verify the operator's --reuse-volumes project actually has the
    three named volumes (`_database` + `_media` + `_secrets`) Docker
    can serve via `external: true` references, and that none of them
    are currently mounted by a running container.

    Refuse fast with the exact `docker volume ls` filter the operator
    can paste back.
    """
    project = args.reuse_volumes_project
    assert project is not None  # the call site gates on this
    if not _COMPOSE_PROJECT_NAME_RE.match(project):
        raise PromptError(
            f"--reuse-volumes value is not a valid compose project name: "
            f"{project!r}. Allowed: lowercase a-z 0-9 _ -, cannot start "
            f"with _ or -."
        )
    # Mutual exclusion: render._validate also catches this via the same
    # shared predicate, but the flow layer's PromptError gives the
    # operator the actionable flag names in the exit-code-2 channel.
    reuse_error = reuse_volumes_conflict_error(
        use_external_db=args.use_external_db,
        db_data_path=args.db_data_path is not None,
        media_path=args.media_path is not None,
        naming=CLI_FLAGS,
    )
    if reuse_error is not None:
        raise PromptError(reuse_error)
    # All three volumes (database, media, secrets) must exist — the
    # `secrets` volume carries the original install's
    # mariadb_root_password / mariadb_password files; without it the
    # init container would generate fresh random passwords that no
    # longer match the user-rows inside the reused DB.
    for suffix in ("database", "media", "secrets"):
        volume_name = f"{project}_{suffix}"
        probe = _run_docker_probe(
            ["volume", "inspect", volume_name],
        )
        if probe.returncode != 0:
            stderr = probe.stderr.strip()
            # Daemon-down sterr has a recognisable prefix; surface it
            # distinctly so the operator does not chase a non-existent
            # volume when the daemon is the actual problem.
            if "Cannot connect to the Docker daemon" in stderr:
                raise PromptError(
                    f"docker daemon unreachable while inspecting "
                    f"{volume_name!r}: {stderr}"
                )
            raise PromptError(
                f"--reuse-volumes target {volume_name!r} not found. "
                f"Confirm with `docker volume ls | grep {project}_`; the "
                f"project name is the compose project, not the install "
                f"directory. All three of {project}_database / _media / "
                f"_secrets must be present."
            )
        # Detached-check: refuse if the volume is currently mounted by
        # a running container. Two engines (the original install +
        # this new one) on the same DB datadir corrupts InnoDB.
        in_use = _run_docker_probe(
            ["ps",
             "--filter", f"volume={volume_name}",
             "--format", "{{.Names}}"],
        )
        if in_use.returncode != 0:
            raise PromptError(
                f"docker cannot tell whether --reuse-volumes target {volume_name!r} "
                f"is in use: {in_use.stderr.strip()}. Check `docker info` and retry."
            )
        running = in_use.stdout.strip()
        if running:
            raise PromptError(
                f"--reuse-volumes target {volume_name!r} is currently "
                f"mounted by {running!r}. Stop the other stack first "
                f"(`docker compose -p {project} down`) — two engines "
                f"on one data directory corrupts InnoDB."
            )
