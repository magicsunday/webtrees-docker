"""Standalone-mode flow orchestrator."""

from __future__ import annotations

import os
import re
import shlex
import subprocess
import time
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import IO

from webtrees_installer._banner import (
    print_standalone_enforce_https_warning,
    print_standalone_http_security_note,
    print_standalone_http_url_lines,
    print_what_next_section,
)
from webtrees_installer._byod_validate import (
    _validate_byod_bind_paths,
    _validate_byod_reuse_volumes,
    _validate_db_type_compatibility,
    _validate_external_db_inputs,
)
from webtrees_installer._cli_resolve import resolve_enforce_https
from webtrees_installer._db_probe import probe_external_db
from webtrees_installer._docker import run_docker
from webtrees_installer._io import read_env_file
from webtrees_installer._progress import ProgressReporter
from webtrees_installer._term import Term
from webtrees_installer._volumes import (
    _extract_subprocess_detail,
    _handle_surviving_volumes,
    _refuse_demo_without_configuration,
    _write_admin_password_secret,
)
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
