"""Standalone-mode flow orchestrator."""

from __future__ import annotations

import os
import re
import shlex
import subprocess
import sys
import time
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import IO

from webtrees_installer._alpine import get_helper_image
from webtrees_installer._banner import (
    print_standalone_enforce_https_warning,
    print_standalone_http_security_note,
    print_standalone_http_url_lines,
    print_what_next_section,
)
from webtrees_installer._byod_invariants import (
    CLI_FLAGS,
    external_db_db_data_path_conflict_error,
    external_db_host_error,
    external_db_password_file_error,
    reuse_volumes_conflict_error,
)
from webtrees_installer._cli_resolve import resolve_enforce_https
from webtrees_installer._db_probe import probe_external_db
from webtrees_installer._docker import DOCKER_LONG_TIMEOUT_S, run_docker
from webtrees_installer._io import read_env_file
from webtrees_installer._progress import ProgressReporter
from webtrees_installer._term import Term
from webtrees_installer.demo import generate_tree
from webtrees_installer.gedcom import serialize
from webtrees_installer.ports import PortStatus, probe_port
from webtrees_installer.prereq import (
    PrereqError,
    check_prerequisites,
    check_traefik_network,
    confirm_overwrite,
)
from webtrees_installer.prompts import (
    TRAEFIK_TLS_INCOMPAT_REASON,
    Choice,
    PromptError,
    ask_choice,
    ask_text,
    ask_yesno,
)
from webtrees_installer.render import RenderInput, render_files
from webtrees_installer.secrets import generate_password
from webtrees_installer.stack import StackError, bring_up
from webtrees_installer.versions import load_catalog


@dataclass(frozen=True)
class StandaloneArgs:
    """All inputs the standalone flow needs from the CLI layer."""

    work_dir: Path | None
    interactive: bool

    edition: str | None
    proxy_mode: str | None
    app_port: int | None
    domain: str | None
    traefik_network: str
    admin_bootstrap: bool | None
    admin_user: str | None
    admin_email: str | None

    demo: bool
    demo_seed: int

    # Tristate, mirrors admin_bootstrap above: None = operator didn't
    # pass --no-https; True/False = explicit choice. Resolved to a
    # concrete bool by run_standalone before render time.
    enforce_https: bool | None

    pretty_urls: bool

    force: bool
    no_up: bool

    # #144 bundled database engine. `mariadb` is the default and keeps
    # the historical shape (db service + MARIADB_* env vars). `sqlite`
    # drops the db service entirely — webtrees writes to a single file
    # inside the `app` volume, no separate DB process, no MARIADB_*
    # env vars on phpfpm. Mutually exclusive with use_external_db /
    # db_data_path (both presuppose a network DB engine).
    db_type: str = "mariadb"

    # #41 BYOD external-db. When True the wizard skips the bundled `db:`
    # service and wires phpfpm at the operator-supplied host:port. The
    # password is bind-mounted in from external_db_password_file (host
    # path). The wizard runs a TCP-reachability probe before render so
    # an unreachable host fails fast with an actionable message instead
    # of leaving the operator chasing a phpfpm crash loop.
    use_external_db: bool = False
    external_db_host: str | None = None
    external_db_port: int = 3306
    external_db_name: str = "webtrees"
    external_db_user: str = "webtrees"
    external_db_password_file: str | None = None

    # #41 BYOD slice 2: host-path bind-mount for db data + media. None
    # means "use the Docker named volume" (the default).
    db_data_path: str | None = None
    media_path: str | None = None

    # #41 BYOD slice 3: pin database + media volumes to another compose
    # project's `<project>_database` / `<project>_media` named volumes
    # via `external: true`. Operator-supplied project name; the wizard
    # verifies the volumes exist via `docker volume inspect` before
    # render. None means "create fresh named volumes".
    reuse_volumes_project: str | None = None

    # The address visitors use in standalone proxy mode. The wizard knows
    # only the host port there. None leaves the base URL unset.
    base_url: str | None = None


# Default + fallback ports live in the 28k range (out of the
# 80/8080 drive-by-scan band) to reduce bot traffic on a fresh
# install. Operators still override via `--port`.
#
# Mirrors (keep in lockstep when bumping — run `grep -rn 2808`
# across the repo to catch any new sites for either port):
#   - compose.publish.yaml      `${APP_PORT:-28080}`
#   - switch                    `env_value APP_PORT 28080`
#   - install                   `--port 28080` (usage comment)
#   - README.md                 quickstart
#                               (default), troubleshooting (fallback)
#   - docs/customizing.md       APP_PORT row
#   - docs/developing.md        render-only smoke example
#   - docs/env-vars.md          APP_PORT default cell
_DEFAULT_PORT = 28080
_FALLBACK_PORT = 28081

# Test-patch seam: existing tests patch
# ``webtrees_installer.flow._resolve_manifest_dir``. The thin alias keeps
# that patch path working while the implementation lives in
# ``webtrees_installer.versions``. Tests that want to override the
# bake-location patch ``webtrees_installer.versions.DEFAULT_MANIFEST_DIR``
# directly — a flow-level alias on the constant would silently no-op
# because resolve_manifest_dir reads versions.DEFAULT_MANIFEST_DIR.
from webtrees_installer.versions import (
    resolve_manifest_dir as _resolve_manifest_dir,
)


def run_standalone(
    args: StandaloneArgs,
    *,
    stdin: IO[str] | None = None,
    stdout: IO[str] | None = None,
) -> int:
    """Drive the standalone-flow end to end. Returns process exit code."""
    work_dir = args.work_dir or Path("/work")

    check_prerequisites(work_dir=work_dir)

    if not confirm_overwrite(
        work_dir=work_dir,
        interactive=args.interactive,
        force=args.force,
        stdin=stdin,
        stdout=stdout,
    ):
        if stdout:
            print(
                Term.for_stream(stdout).warning("Aborted (existing files preserved)."),
                file=stdout,
            )
        return 1

    edition = ask_choice(
        "Which edition?",
        choices=[
            Choice("core", "Core (plain webtrees)"),
            Choice("full", "Full (with Magic Sunday charts)"),
        ],
        default="full",
        value=args.edition,
        stdin=stdin,
        stdout=stdout,
    )

    proxy_mode = ask_choice(
        "Reverse-proxy mode?",
        choices=[
            Choice("standalone", "Standalone (no proxy)"),
            Choice("traefik", "Behind Traefik"),
        ],
        default="standalone",
        value=args.proxy_mode,
        stdin=stdin,
        stdout=stdout,
    )

    # Second-layer guard for the --no-https + traefik combo: cli.py's
    # _validate_mode_compatibility only fires when the operator passes
    # both flags non-interactively. If proxy_mode comes from this prompt
    # (operator passed only --no-https), the CLI check sees
    # args.proxy_mode is None and skips the rejection — and we would
    # otherwise render the inconsistent stack (websecure router + TLS
    # labels but ENFORCE_HTTPS=FALSE at the app layer).
    if proxy_mode == "traefik" and args.enforce_https is False:
        raise PromptError(
            "--no-https is incompatible with proxy mode 'traefik': "
            f"{TRAEFIK_TLS_INCOMPAT_REASON}. "
            "Drop --no-https for Traefik, or pick standalone at the proxy prompt."
        )

    app_port: int | None = None
    domain: str | None = None
    if proxy_mode == "standalone":
        app_port = _resolve_port(args, stdin=stdin, stdout=stdout)
    else:
        domain = ask_text(
            "Public domain (e.g. webtrees.example.org)",
            default=None,
            value=args.domain,
            stdin=stdin,
            stdout=stdout,
        )

    admin_bootstrap = ask_yesno(
        "Create an admin user automatically?",
        default=True,
        value=args.admin_bootstrap,
        stdin=stdin,
        stdout=stdout,
    )
    if not admin_bootstrap:
        _refuse_demo_without_configuration(args, work_dir=work_dir)
    if args.base_url is not None:
        _validate_base_url(
            args.base_url,
            proxy_mode=proxy_mode,
            admin_bootstrap=admin_bootstrap,
        )

    # After the refusal, so that no volume is wiped for a run it stops.
    _handle_surviving_volumes(
        work_dir=work_dir,
        interactive=args.interactive,
        stdin=stdin,
        stdout=stdout,
    )

    admin_user: str | None = None
    admin_email: str | None = None
    admin_password: str | None = None
    if admin_bootstrap:
        admin_user = ask_text(
            "Admin username",
            default="admin",
            value=args.admin_user,
            stdin=stdin,
            stdout=stdout,
        )
        admin_email = ask_text(
            "Admin email",
            default="admin@example.org",
            value=args.admin_email,
            stdin=stdin,
            stdout=stdout,
        )
        admin_password = generate_password()

    # The value of an existing .env counts in standalone mode only. A FALSE
    # in it can stem from the standalone default, and Traefik needs TRUE.
    # No text of the file is copied, so a comment in another encoding does no harm.
    existing = (
        read_env_file(work_dir / ".env", errors="replace")
        if proxy_mode == "standalone"
        else {}
    )
    # `proxy_mode` is the answer of the prompt, `args.proxy_mode` can be None.
    enforce_https = resolve_enforce_https(
        cli_value=args.enforce_https,
        env_value=existing.get("ENFORCE_HTTPS"),
        proxy_mode=proxy_mode,
    )

    # #41 BYOD external-db: verify reachability before render so an
    # operator who fat-fingered the hostname / port sees an
    # operator-actionable message in the same exit-code-2 channel as
    # every other PromptError, instead of a phpfpm crash loop 60 s
    # later. The probe is a TCP connect — credentials are validated
    # later, by phpfpm at first DB use.
    # #144 SQLite: validate engine-vs-BYOD compatibility before any
    # other validator runs.
    _validate_db_type_compatibility(args)

    if args.use_external_db:
        _validate_external_db_inputs(args)
        # _validate_external_db_inputs has already rejected an empty
        # host; narrow the Optional[str] without a defensive fallback so
        # the contract between validator and probe is explicit.
        assert args.external_db_host is not None
        probe_external_db(
            host=args.external_db_host,
            port=args.external_db_port,
        )
    # #41 BYOD slice 2: host-path bind-mounts. Validate before render
    # so a typo'd path fails fast instead of producing a compose.yaml
    # that errors out with `mount: not found` at first up.
    if args.db_data_path is not None or args.media_path is not None:
        _validate_byod_bind_paths(args)
    # #41 BYOD slice 3: reuse named volumes from another compose project.
    # Verify the volumes actually exist before rendering, otherwise
    # compose-up reports a "volume not found" trail.
    if args.reuse_volumes_project is not None:
        _validate_byod_reuse_volumes(args)

    catalog = load_catalog(_resolve_manifest_dir())
    render_input = RenderInput(
        edition=edition,
        proxy_mode=proxy_mode,
        app_port=app_port,
        domain=domain,
        traefik_network=args.traefik_network,
        admin_bootstrap=admin_bootstrap,
        admin_user=admin_user,
        admin_email=admin_email,
        catalog=catalog,
        generated_at=datetime.now(tz=UTC),
        enforce_https=enforce_https,
        pretty_urls=args.pretty_urls,
        db_type=args.db_type,
        use_external_db=args.use_external_db,
        # Empty strings are valid RenderInput defaults for the
        # use_external_db=False branch; the validator above guarantees
        # non-empty values when use_external_db is True.
        external_db_host=args.external_db_host or "",
        external_db_port=args.external_db_port,
        external_db_name=args.external_db_name,
        external_db_user=args.external_db_user,
        external_db_password_file=args.external_db_password_file or "",
        db_data_path=args.db_data_path or "",
        media_path=args.media_path or "",
        reuse_volumes_project=args.reuse_volumes_project or "",
        base_url=args.base_url or "",
    )

    progress = ProgressReporter(
        total=_compute_stage_total(no_up=args.no_up, demo=args.demo),
        stream=stdout,
    )

    # Stage 1: render + write admin password secret. The secret write
    # spins up a one-shot helper container which can take 1-2s on a cold
    # docker daemon, so pulling it under the same stage that prints
    # `[1/M]` keeps that work visible rather than silent.
    with progress.stage("Rendering compose.yaml + .env"):
        render_files(input_model=render_input, target_dir=work_dir)
        if admin_password is not None:
            _write_admin_password_secret(work_dir=work_dir, password=admin_password)

    _print_banner(
        stdout=stdout,
        work_dir=work_dir,
        proxy_mode=proxy_mode,
        app_port=app_port,
        domain=domain,
        admin_user=admin_user,
        admin_password=admin_password,
        enforce_https=enforce_https,
        no_up=args.no_up,
    )

    # GEDCOM generation is CPU-bound and finishes in < 100 ms — running
    # it outside a `progress.stage(...)` frame keeps the [N/M] layout
    # stable for the --no-up + --demo combination (which writes the
    # GEDCOM but does not import). On the rare failure path (disk full)
    # the operator sees the python traceback, not a dangling stage.
    demo_gedcom: Path | None = None
    if args.demo:
        demo_gedcom = _write_demo_gedcom(work_dir=work_dir, seed=args.demo_seed)
        if stdout:
            term = Term.for_stream(stdout)
            print(f"{term.success('✓')} Demo GEDCOM written to {demo_gedcom}", file=stdout)

    if not args.no_up:
        # Validate Traefik prerequisites before `compose up` so the
        # banner doesn't claim success while the operator's browser
        # hits a 404 (issue #131). The compose file renders the
        # Traefik network as `external: true`; `compose up` would
        # otherwise fail with an opaque "network not found" error,
        # or — worse — succeed silently if a stale empty network
        # exists but no Traefik instance is bound to it.
        if proxy_mode == "traefik":
            check_traefik_network(network=args.traefik_network)

        # bring_up may raise StackError; the context manager emits ✘ Xs
        # on the failure path, then the exception bubbles to the CLI
        # layer (exit code 3, same channel as PrereqError / PromptError).
        with progress.stage(
            "Bringing up the stack (first run pulls images; this can take a minute)"
        ):
            bring_up(work_dir=work_dir, progress=progress)
        if demo_gedcom is not None:
            with progress.stage("Importing demo tree"):
                imported = _import_demo_tree(work_dir=work_dir, gedcom_path=demo_gedcom)
            if stdout:
                term = Term.for_stream(stdout)
                outcome = (
                    "Demo tree imported into the `demo` tree."
                    if imported
                    else "A `demo` tree already exists and was left as it is. To import "
                    "the demo data again, delete that tree in the control panel, stop "
                    "the stack with `docker compose down` and run the installer again "
                    "with the options of this installation plus "
                    f"`{'--demo' if admin_bootstrap else '--no-admin --demo'}`. "
                    "That run writes `.env` anew, so repeat the changes made there."
                )
                print(f"{term.success('✓')} {outcome}", file=stdout)

    return 0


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


# No `$`, quote or whitespace, so the value is one literal YAML string that
# Compose does not interpolate.
_BASE_URL_RE = re.compile(
    r"https?://(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::(?P<port>[0-9]{1,5}))?(?:/[A-Za-z0-9._~%/-]*)?"
)


def _validate_base_url(
    base_url: str, *, proxy_mode: str, admin_bootstrap: bool,
) -> None:
    """Refuse a base URL that the stack ignores or that webtrees cannot use."""
    if proxy_mode != "standalone":
        raise PromptError(
            "--base-url is for the standalone proxy mode. In Traefik mode "
            "the base URL comes from --domain."
        )
    if not admin_bootstrap:
        raise PromptError(
            "--base-url needs the automatic admin user. Without it the "
            "setup wizard of webtrees writes the configuration."
        )
    match = _BASE_URL_RE.fullmatch(base_url)
    if match is None or not 1 <= int(match["port"] or 80) <= 65535:
        raise PromptError(
            f"--base-url is not a usable address: {base_url!r}. Expected "
            f"http:// or https://, a host name or IP address and optionally "
            f"a port and a path, for example http://nas.local:28080."
        )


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

# `_write_admin_password_secret` issues three docker calls (volume
# create / docker run seed / volume rm rollback). 30 s is generous for
# the no-network paths (`docker volume`) and covers a slow daemon-side
# container start for the seed; a wedged daemon is bounded rather than
# hanging the interactive wizard indefinitely. Bigger than the probe
# timeout because `docker run` includes container creation + the
# subprocess-piped password write.
_DOCKER_SEED_TIMEOUT_S = 30.0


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
        running = in_use.stdout.strip()
        if running:
            raise PromptError(
                f"--reuse-volumes target {volume_name!r} is currently "
                f"mounted by {running!r}. Stop the other stack first "
                f"(`docker compose -p {project} down`) — two engines "
                f"on one data directory corrupts InnoDB."
            )


def _compute_stage_total(*, no_up: bool, demo: bool) -> int:
    """Number of ProgressReporter stages run_standalone will open.

    Single source of truth for the `[N/M]` prefix — keep in lock-step
    with the conditional `progress.stage(...)` blocks in
    ``run_standalone``. A drift between this formula and the actual
    stage count would print `[N/M]` lines whose denominator lies.

    Layout:
        1. render compose.yaml + .env (always)
        2. bring up the stack (when ``no_up`` is False)
        3. import demo tree (when ``no_up`` is False AND ``demo`` is True)
    """
    stages = 1
    if not no_up:
        stages += 1
        if demo:
            stages += 1
    return stages


def _resolve_port(
    args: StandaloneArgs,
    *,
    stdin: IO[str] | None,
    stdout: IO[str] | None,
) -> int:
    """Ask for the port, probe it, fall back to ``_FALLBACK_PORT`` if busy, warn on probe failure."""
    requested = ask_text(
        "Host port for the webtrees UI",
        default=str(_DEFAULT_PORT),
        value=str(args.app_port) if args.app_port is not None else None,
        stdin=stdin,
        stdout=stdout,
    )
    try:
        port = int(requested)
    except ValueError as exc:
        raise PrereqError(f"port must be numeric: {requested!r}") from exc

    status = probe_port(port)
    if status is PortStatus.FREE:
        return port
    if status is PortStatus.CHECK_FAILED:
        if stdout:
            term = Term.for_stream(stdout)
            print(
                f"{term.warning('Warning:')} could not probe port {port}; proceeding regardless.",
                file=stdout,
            )
        return port

    if port == _FALLBACK_PORT:
        raise PrereqError(
            f"port {port} is in use; pass --port to pick a free one"
        )

    if stdout:
        term = Term.for_stream(stdout)
        print(
            f"{term.info('•')} Port {port} is in use; trying {_FALLBACK_PORT} instead.",
            file=stdout,
        )
    fallback_status = probe_port(_FALLBACK_PORT)
    if fallback_status is PortStatus.FREE:
        return _FALLBACK_PORT
    raise PrereqError(
        f"port {port} is in use and fallback {_FALLBACK_PORT} is too; "
        "pass --port to pick a free one"
    )


def _normalize_project_name(name: str) -> str:
    """Turn a name into the project name Docker Compose gives it, or into ""."""
    return re.sub(r"[^a-z0-9_-]", "", name.lower()).lstrip("_-")


def _compose_project_name(work_dir: Path) -> str:
    """Mirror docker compose v2's project-name derivation: honour
    `COMPOSE_PROJECT_NAME` if set, else lowercase the cwd basename and
    strip every char that isn't `[a-z0-9_-]`, then leading underscores
    and hyphens. Raises `PrereqError` when
    `work_dir` is the in-container mount point `/work` and the env var
    is unset — refuses to silently mismatch the secrets volume.

    Used to align the wizard's pre-seeded secrets volume with the volume
    compose actually mounts at runtime — a custom derivation would land
    in a different bucket whenever the cwd had uppercase letters or
    special chars.

    The wizard runs inside the installer container with cwd `/work`, so
    its idea of "cwd basename" is the mount point — not the user's
    install directory. The launchers therefore export
    `COMPOSE_PROJECT_NAME` derived from the host's cwd before invoking
    the wizard; this helper honours that env var first so the pre-seed
    volume and the runtime compose stack agree on the project name even
    when the host path differs from the in-container mount, includes
    symlink hops, or contains characters compose strips. `.resolve()` is
    deliberately NOT called on `work_dir`: compose v2 derives its name
    from the logical (PWD) cwd basename, not the realpath, and the
    bash launchers use `basename "$(pwd)"` for the same reason — keep
    the three derivations symmetrical.
    """
    env_name = os.environ.get("COMPOSE_PROJECT_NAME")
    if env_name:
        normalized = _normalize_project_name(env_name)
        if not normalized:
            raise PrereqError(
                f"compose project name derived from COMPOSE_PROJECT_NAME={env_name!r} "
                "is empty after normalisation; pick an alphanumeric value"
            )
        return normalized

    # Without COMPOSE_PROJECT_NAME, work_dir.name is the only signal — but
    # inside the installer container that name is "work" (the in-container
    # mount point of `-v <hostdir>:/work`). Pre-seeding the secrets volume
    # as `work_secrets` while compose-up on the host mounts
    # `<hostdir>_secrets` silently mismatches: the operator-facing banner
    # shows the installer-generated password but the running stack uses
    # whatever the init container random-generated when the empty volume
    # turned up. Refuse to guess — force the caller (the bundled `install`
    # launcher, CI, or a manual `docker run`) to pass the env var.
    if work_dir.name == "work":
        raise PrereqError(
            "COMPOSE_PROJECT_NAME is not set and work_dir is the in-container "
            "mount point `/work`. Without the env var the installer cannot "
            "derive the same project name compose will use on the host, so "
            "the secrets volume would be mismatched. Re-run with "
            "`-e COMPOSE_PROJECT_NAME=<your-project-name>` (the bundled "
            "`install` launcher does this for you)."
        )

    normalized = _normalize_project_name(work_dir.name)
    if not normalized:
        raise PrereqError(
            f"compose project name derived from {work_dir.name!r} is empty "
            "after normalisation; set COMPOSE_PROJECT_NAME to an "
            "alphanumeric value or rename your install directory"
        )
    return normalized


def _extract_subprocess_detail(exc: Exception) -> str:
    """Render a one-line diagnostic for every subprocess failure class.

    ``CalledProcessError`` carries the child's stderr; ``OSError``
    (binary missing, exec bit dropped, socket EACCES at connect)
    carries ``strerror`` plus a ``filename``; ``TimeoutExpired``
    carries the deadline. Either way the caller wants the
    most-specific available detail folded into the PrereqError
    message without branching at every wrap site.

    Defensive about the stderr attribute's type: a future wrap site
    that drops ``text=True`` (or hands a custom wrapper a non-string
    stderr) would otherwise leak a ``b'...'`` literal into the
    operator-facing message, or escape ``AttributeError`` past the
    PrereqError translation when ``.strip()`` is called on a non-str.
    """
    if isinstance(exc, subprocess.TimeoutExpired):
        # ``str(exc)`` formats the full docker argv plus the timeout —
        # too verbose for an operator banner. The deadline alone is
        # what makes timeouts diagnosable.
        return f"timed out after {exc.timeout:g}s"
    stderr_raw = getattr(exc, "stderr", None)
    if isinstance(stderr_raw, bytes):
        stderr = stderr_raw.decode("utf-8", errors="replace").strip()
    elif isinstance(stderr_raw, str):
        stderr = stderr_raw.strip()
    else:
        stderr = ""
    if stderr:
        return stderr
    # OSError / its subclasses: prefer strerror (+ filename when set).
    strerror_raw = getattr(exc, "strerror", None)
    strerror = strerror_raw if isinstance(strerror_raw, str) else ""
    if strerror:
        filename = getattr(exc, "filename", None)
        return f"{strerror} ({filename})" if filename else strerror
    # Last resort: str(exc) usually carries enough context even for
    # exotic subclasses without stderr/strerror attributes.
    return str(exc) or "<no detail>"


def _list_surviving_volumes(work_dir: Path) -> list[str]:
    """Return docker volumes named `<project>_*` that already exist
    on the daemon.

    These survive `rm -rf <work_dir>` because they live in the docker
    namespace, not on the filesystem the user deleted. On the next
    `compose up` they are silently re-mounted with their stale data —
    the installer's freshly-generated admin password would then never
    match the running stack.

    When the project name cannot be derived (cwd is `/work` and
    COMPOSE_PROJECT_NAME is unset — typical for the `--no-admin
    --no-up` CI smoke cells that never materialise a secrets volume)
    we cannot scope the scan, so report "nothing surviving" rather
    than aborting an otherwise-valid run.
    """
    try:
        project = _compose_project_name(work_dir)
    except PrereqError:
        return []
    try:
        result = run_docker(
            [
                "volume", "ls",
                "--filter", f"name=^{project}_",
                "--format", "{{.Name}}",
            ],
            check=True,
        )
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as exc:
        # Catch every class of failure:
        #   * CalledProcessError — docker ran but returned non-zero
        #     (daemon down, permission denied on the socket, filter
        #     syntax reshaped on a future CLI version).
        #   * TimeoutExpired — the daemon does not answer.
        #   * OSError (incl. FileNotFoundError / PermissionError) —
        #     subprocess never executed docker at all (binary missing
        #     from PATH, exec bit dropped). Surface them as PrereqError
        #     so cli.py's _run_with_exit_codes translates them into a
        #     clean exit 2 with the underlying detail instead of a bare
        #     Python traceback.
        raise PrereqError(
            f"failed to list docker volumes for project '{project}':"
            f" {_extract_subprocess_detail(exc)}"
        ) from exc
    return [name for name in result.stdout.splitlines() if name.strip()]


def _wipe_volumes(volumes: list[str]) -> None:
    """Force-remove the named docker volumes one at a time.

    No-op on an empty list. Iterates per-volume so a single
    held-by-sibling-stack volume cannot trip the whole wipe and leave
    the operator with a partial-wipe state: every volume gets its own
    `docker volume rm -f` invocation. Successes proceed; failures are
    collected and surfaced as a single PrereqError at the end so the
    operator can see exactly which volumes still need manual cleanup.
    """
    if not volumes:
        return

    failures: list[tuple[str, str]] = []
    for volume in volumes:
        try:
            run_docker(
                ["volume", "rm", "-f", volume],
                check=True,
                # Docker answers once the files are deleted, which takes a
                # while for a large media volume on a slow disk.
                timeout=DOCKER_LONG_TIMEOUT_S,
            )
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as exc:
            # Common case: the volume is still mounted by another stack
            # sharing the project-name prefix. Daemon-down / docker-
            # missing also lands here. Record and keep going.
            failures.append((volume, _extract_subprocess_detail(exc)))

    if failures:
        lines = [f"  - {name}: {detail}" for name, detail in failures]
        raise PrereqError(
            "failed to remove the following docker volumes "
            "(other volumes in the same batch may have succeeded; "
            "run `docker compose -p <project> down` to release "
            "any remaining mounts, then re-run the installer. The "
            "app volume is never part of the removal):\n"
            + "\n".join(lines)
        )


def _refuse_demo_without_configuration(args: StandaloneArgs, *, work_dir: Path) -> None:
    """Stop a run without the admin bootstrap that asks for a demo import into
    a webtrees that nothing has configured.

    The import needs config.ini.php, which only the admin bootstrap writes
    during the run. An existing app volume can hold one already, and the exact
    name keeps out a project named like this one plus a suffix."""
    if not args.demo or args.no_up:
        return
    # Derived before the scan, which finds nothing when the name is unknown.
    app_volume = f"{_compose_project_name(work_dir)}_app"
    if app_volume in _list_surviving_volumes(work_dir):
        return
    raise PromptError(
        "--demo needs the automatic admin user on a fresh installation. "
        "Without it webtrees has no configuration to import the tree into. "
        "Drop --no-admin (or answer yes to the admin question). Or finish the "
        "webtrees setup wizard first, stop the stack with `docker compose down` "
        "and run the installer again with the options of that installation plus "
        "--no-admin --demo, so that it keeps the configuration of the wizard. "
        "That run writes `.env` anew, so repeat the changes made there."
    )


def _handle_surviving_volumes(
    *,
    work_dir: Path,
    interactive: bool,
    stdin: IO[str] | None,
    stdout: IO[str] | None,
) -> None:
    """Detect docker volumes left behind by an earlier install at the
    same project name and let the operator deal with them. In
    interactive mode the operator is prompted (default: keep, because
    wiping data is irreversible). In non-interactive mode the
    volumes are preserved and a loud warning is printed — automating
    a destructive default would let a stray CI run torch user data.
    When any surviving volume is an app volume (name ending in `_app`),
    neither mode offers a removal and only a warning that names it is
    printed.
    """
    surviving = _list_surviving_volumes(work_dir)
    if not surviving:
        return

    project = _compose_project_name(work_dir)
    # An app volume holds data/ with config.ini.php and, for a SQLite
    # installation, the database. The scan also matches the volumes of a
    # project named like this one plus an underscore and more, so every name
    # ending in _app counts. Removing only the other volumes would leave a configuration
    # that no longer matches its database, so nothing is offered then.
    app_volumes = [name for name in surviving if name.endswith("_app")]
    volume_list = ", ".join(surviving)
    volume_args = " ".join(surviving)
    app_note = (
        f"{', '.join(app_volumes)} holds data/ with config.ini.php and, for a "
        "SQLite installation, the database, so none of these volumes is offered "
        "for removal. Do not remove it. "
        "See https://github.com/magicsunday/webtrees-docker/issues/300."
    )
    # `compose down` first because docker volume rm refuses to delete a
    # volume that is still mounted by a running container.
    cleanup_lines = (
        f"    docker compose -p {project} down",
        f"    docker volume rm {volume_args}",
    )
    # Bind once per render path so isatty / NO_COLOR get probed exactly
    # once — see _term.Term docstring.
    term = Term.for_stream(stdout)

    if interactive and not app_volumes:
        wipe = ask_yesno(
            f"Existing docker volumes from a previous install were detected: "
            f"{volume_list}. These will be re-mounted on the next `compose up` "
            "and the install banner's admin password may not match the data "
            "they carry. Wipe them now? (irreversible)",
            default=False,
            stdin=stdin,
            stdout=stdout,
        )
        if wipe:
            _wipe_volumes(surviving)
            if stdout:
                print(
                    f"{term.success('✓')} Wiped {len(surviving)} stale volume(s).",
                    file=stdout,
                )
        else:
            if stdout:
                print(
                    f"{term.warning('⚠')} Keeping existing volumes — admin password from the "
                    "banner below may not match the running stack. To start "
                    "clean later, run (irreversible):",
                    file=stdout,
                )
                for line in cleanup_lines:
                    print(line, file=stdout)
        return

    # Without a question, either non-interactive or with a surviving app volume:
    # never delete data. Loud warning, plus ready-to-paste cleanup commands when
    # no app volume survives.
    if stdout:
        print(file=stdout)
        print(
            f"{term.warning('WARNING:')} existing docker volumes from a previous install at "
            f"this project name were detected: {volume_list}. They will be "
            "re-mounted on the next `compose up`, so the install banner's "
            "admin password may not match the running stack. Reused volumes "
            "from a CRASHED previous install can also carry incomplete state "
            "(e.g. partial webtrees source under `<project>_app`) — that "
            "surfaces later as a failed demo-tree import or a failing first "
            "browser request (issue #124).",
            file=stdout,
        )
        if app_volumes:
            print(app_note, file=stdout)
        else:
            print(
                "To start clean (irreversible data loss), run:",
                file=stdout,
            )
            for line in cleanup_lines:
                print(line, file=stdout)
        print(file=stdout)


def _write_admin_password_secret(*, work_dir: Path, password: str) -> None:
    """Pre-seed the secrets volume with the wizard's admin password.

    The init container's command checks `[ -s "/secrets/wt_admin_password" ]`
    and only generates a fresh password if the file is empty. By creating the
    project-scoped volume (`<project>_secrets`, where `<project>` mirrors
    compose's own project-name derivation) up-front and writing the password
    through a short-lived helper container (image resolved via
    `_alpine.get_helper_image()`), the init step finds the file already
    populated and leaves it alone — which means the password the wizard
    shows in the banner is the one the bootstrap hook will use.
    """
    volume = f"{_compose_project_name(work_dir)}_secrets"

    try:
        run_docker(
            ["volume", "create", volume],
            check=True,
            timeout=_DOCKER_SEED_TIMEOUT_S,
        )
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as exc:
        # No volume exists yet (or it exists but the daemon cannot list
        # it), so there is nothing to roll back — just surface a clean
        # error instead of a raw subprocess traceback. The OSError band
        # mirrors `_list_surviving_volumes` / `_wipe_volumes` so a missing
        # docker binary / socket EACCES at this call surfaces the same
        # way the rest of the file already handles it.
        raise PrereqError(
            f"failed to create secrets volume {volume}: {_extract_subprocess_detail(exc)}"
        ) from exc

    try:
        run_docker(
            [
                "run", "--rm", "-i",
                # `--pull=missing` pulls the helper image only when it
                # is not already on the host daemon. The launcher path
                # and the CI matrix pre-pull the helper, so this is a
                # no-op there; direct `python -m webtrees_installer`
                # users get a transparent first-run pull instead of an
                # opaque `no such image` failure. The bounded
                # subprocess timeout caps any pull-induced hang.
                "--pull=missing", "--quiet",
                # `--entrypoint=sh` overrides any ENTRYPOINT the helper
                # image declares (e.g. the installer image when
                # WEBTREES_HELPER_IMAGE points at it). Without it the
                # trailing `-ec …` arrive as CLI args to the image's
                # entrypoint binary, the seed never runs, and the
                # password stays empty on a half-created volume.
                "--entrypoint=sh",
                "-v", f"{volume}:/secrets",
                get_helper_image(),
                "-ec",
                "umask 077 && cat > /secrets/wt_admin_password && chmod 444 /secrets/wt_admin_password",
            ],
            input=password,
            check=True,
            timeout=_DOCKER_SEED_TIMEOUT_S,
        )
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as exc:
        # Pre-seeding into the volume failed; the volume itself was either
        # just created or already existed but is now in an indeterminate
        # state (the helper may have partially written the file). Drop it
        # so the next run starts clean, then re-raise as PrereqError so the
        # CLI surfaces a clean message instead of a Python traceback. The
        # rollback is best-effort: if the daemon is wedged enough that the
        # seed timed out, the rollback will likely time out too — swallow
        # that secondary failure (and a missing docker binary / EACCES
        # via OSError) so the operator gets the ORIGINAL error rather
        # than a confusing exception from the cleanup path.
        try:
            run_docker(
                ["volume", "rm", "-f", volume],
                check=False,
                timeout=_DOCKER_SEED_TIMEOUT_S,
            )
        except (subprocess.TimeoutExpired, OSError):
            pass
        raise PrereqError(
            f"failed to pre-seed admin password into {volume}: {_extract_subprocess_detail(exc)}"
        ) from exc


def _print_banner(
    *,
    stdout: IO[str] | None,
    work_dir: Path,
    proxy_mode: str,
    app_port: int | None,
    domain: str | None,
    admin_user: str | None,
    admin_password: str | None,
    enforce_https: bool,
    no_up: bool,
) -> None:
    if stdout is None:
        return

    term = Term.for_stream(stdout)
    bar = "-" * 60
    print(term.bold(bar), file=stdout)
    print(term.bold("Webtrees install ready."), file=stdout)
    print(term.bold(bar), file=stdout)
    print(f"{term.success('✓')} Wrote: {work_dir / 'compose.yaml'}", file=stdout)
    print(f"{term.success('✓')} Wrote: {work_dir / '.env'}", file=stdout)

    if proxy_mode == "standalone":
        # _resolve_port (called from run_standalone before this banner)
        # guarantees app_port is non-None in standalone mode. Use an
        # explicit raise rather than `assert` because the latter is
        # stripped under `python -O` / PYTHONOPTIMIZE — the contract
        # check has to survive optimisation to actually catch a future
        # call site that bypasses _resolve_port. RuntimeError because
        # this is an internal-invariant break, not an operator-input
        # error worth wrapping in PrereqError.
        if app_port is None:
            raise RuntimeError(
                "standalone proxy mode requires a resolved app_port; "
                "check _resolve_port"
            )
        if enforce_https:
            # See _banner.print_standalone_enforce_https_warning for
            # the full rationale (SSL_ERROR_RX_RECORD_TOO_LONG trap).
            # Both flow.py + dev_flow.py share this snippet so the
            # operator-facing text stays consistent.
            print_standalone_enforce_https_warning(
                stdout=stdout,
                term=term,
                redirect_target=f"this-host:{app_port}",
                rerun_verb="installer",
            )
        else:
            # See _banner.print_standalone_http_url_lines for the
            # HOST_LAN_IP-detection rationale (operator browsing from
            # a different machine — WSL→NAS, SSH session, etc.).
            print_standalone_http_url_lines(
                stdout=stdout,
                term=term,
                app_port=app_port,
                host_lan_ip=os.environ.get("HOST_LAN_IP", "").strip() or None,
            )
            # Symmetric advisory: when HTTPS is off (now the smart
            # default for `proxy standalone` without a domain) the
            # operator gets plaintext HTTP. Make the trade-off
            # explicit so it isn't inherited silently.
            print_standalone_http_security_note(stdout=stdout, term=term)
    else:
        print(f"{term.info('•')} Webtrees URL: https://{domain}/", file=stdout)
        # Issue #131 reminder: the stack only routes via this URL when
        # a Traefik instance is already running on the docker network
        # rendered into compose.yaml (TRAEFIK_NETWORK in .env, default
        # 'traefik'). The prereq check in run_standalone catches the
        # missing-network case; this line tells the operator what the
        # stack depends on so a 404 doesn't surprise them.
        print(
            "  Requires Traefik already running on the configured "
            "docker network (TRAEFIK_NETWORK in .env) with a router "
            "for this host.",
            file=stdout,
        )

    if admin_user is not None:
        # GitHub Actions log redaction: emit ::add-mask:: so the password is
        # rewritten to *** in any subsequent log capture (the smoke job's
        # installer stdout is publicly visible). Harmless outside GHA — the
        # directive is just a normal line that the runner consumes.
        if admin_password is not None and os.environ.get("GITHUB_ACTIONS") == "true":
            print(f"::add-mask::{admin_password}", file=stdout)

        print(file=stdout)
        print(
            f"{term.warning('WARNING:')} the box below contains a cleartext password — redact before sharing.",
            file=stdout,
        )
        # Draw the box in the info colour. Each complete line is wrapped
        # AFTER its `:<48` padding so the ANSI escape lands at the line
        # edges only and the column alignment is preserved; colour
        # collapses to plain ASCII on a non-TTY / NO_COLOR stream.
        print(term.info("╔══════════════════════════════════════════════════════════════╗"), file=stdout)
        print(term.info("║                 webtrees admin credentials                   ║"), file=stdout)
        print(term.info("╠══════════════════════════════════════════════════════════════╣"), file=stdout)
        print(term.info(f"║  user:      {admin_user:<48} ║"), file=stdout)
        print(term.info(f"║  password:  {admin_password:<48} ║"), file=stdout)
        print(term.info("╚══════════════════════════════════════════════════════════════╝"), file=stdout)
        print(
            "The password is autogenerated and not saved to disk — copy it "
            "now. Rotate after first login (Control panel → Users).",
            file=stdout,
        )

    print(file=stdout)
    if no_up:
        print(f"{term.info('•')} Next: docker compose up -d", file=stdout)
    else:
        print(f"{term.info('•')} Starting the stack now (docker compose up -d).", file=stdout)

    # Re-entry guide so an operator who closes the terminal can still find
    # the commands for re-running the wizard and switching edition or proxy
    # mode, and the upgrade status (issue #119).
    print_what_next_section(stdout=stdout, term=term)

    print(term.bold(bar), file=stdout)


def _write_demo_gedcom(*, work_dir: Path, seed: int) -> Path:
    """Generate the demo GEDCOM and write it next to compose.yaml."""
    doc = generate_tree(seed=seed)
    out = work_dir / "demo.ged"
    out.write_text(serialize(doc, submitter="webtrees-installer demo"))
    return out


# Front controller of the runtime image, also its command line entry point.
_FRONT_CONTROLLER = "/var/www/html/public/index.php"

_PHPFPM_SEED_TIMEOUT_S = 60
_PHPFPM_SEED_POLL_INTERVAL_S = 2

# Each step works on the small generated tree, so only a hanging one reaches it.
_DEMO_IMPORT_TIMEOUT_S = 900.0


def _wait_for_phpfpm_seed(*, work_dir: Path) -> None:
    """Poll until the front controller exists inside the phpfpm
    container, or raise StackError on deadline.

    Guards the demo import against an app volume without a seeded webtrees
    tree, so the operator gets a diagnosis instead of PHP's `Could not open
    input file` (issue #124).
    """
    deadline = time.monotonic() + _PHPFPM_SEED_TIMEOUT_S
    probe = ["compose", "exec", "-T", "phpfpm",
             "test", "-f", _FRONT_CONTROLLER]
    while True:
        try:
            if run_docker(probe, cwd=work_dir).returncode == 0:
                return
        except subprocess.TimeoutExpired:
            # Counts as "not there yet", the deadline below ends the wait.
            pass
        if time.monotonic() >= deadline:
            raise StackError(
                f"phpfpm did not finish seeding /var/www/html within "
                f"{_PHPFPM_SEED_TIMEOUT_S}s. Two plausible causes:\n"
                f"  (a) First-run seed in progress on a slow disk — "
                f"check `docker compose logs phpfpm` for entrypoint errors.\n"
                f"  (b) The `<project>_app` volume from a previous install "
                f"is missing {_FRONT_CONTROLLER} (crashed install, "
                f"interrupted seed). Do not remove the app volume. "
                f"It may hold the configuration and SQLite database. "
                f"See https://github.com/magicsunday/webtrees-docker/issues/300."
            )
        time.sleep(_PHPFPM_SEED_POLL_INTERVAL_S)


def _import_demo_tree(*, work_dir: Path, gedcom_path: Path) -> bool:
    """Copy the GEDCOM into the phpfpm container, create the `demo` tree and
    import the file as www-data.

    A `demo` tree that exists already is left as it is and the result is False.
    """
    _wait_for_phpfpm_seed(work_dir=work_dir)

    as_www_data = ["compose", "exec", "-T", "phpfpm", "su", "www-data", "-s", "/bin/sh", "-c"]
    create_step = [*as_www_data, f"php {_FRONT_CONTROLLER} tree --create demo --title=Demo"]
    import_steps = [
        ["compose", "cp", str(gedcom_path), "phpfpm:/tmp/demo.ged"],
        create_step,
        [*as_www_data, f"php {_FRONT_CONTROLLER} tree-import demo /tmp/demo.ged"],
    ]
    for step in import_steps:
        try:
            result = run_docker(step, cwd=work_dir, timeout=_DEMO_IMPORT_TIMEOUT_S)
        except subprocess.TimeoutExpired as exc:
            raise StackError(
                f"demo-tree import step {_extract_subprocess_detail(exc)}: "
                f"{shlex.join(['docker', *step])}\n"
                "The command may still be running in the phpfpm container."
            ) from exc
        if result.returncode != 0:
            # The command prints its own error for a tree that it can see. It
            # does not see a private tree, and webtrees 2.2.6 does not look, so
            # the database refuses the second create then.
            if step is create_step and (
                "Integrity constraint violation" in result.stderr
                or 'A tree with the name "demo" already exists.' in result.stdout
            ):
                return False
            # `shlex.join` keeps the quoting intact so a user copy-pasting
            # the failing command runs exactly what the wizard tried,
            # rather than a flattened bag of tokens.
            raise StackError(
                f"demo-tree import step failed: {shlex.join(['docker', *step])}\n"
                f"{result.stderr.strip() or result.stdout.strip()}"
            )
    return True
