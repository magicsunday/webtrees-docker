"""Docker volumes of the standalone stack."""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path
from typing import IO, TYPE_CHECKING

from webtrees_installer._alpine import get_helper_image
from webtrees_installer._docker import DOCKER_LONG_TIMEOUT_S, run_docker
from webtrees_installer._term import Term
from webtrees_installer.prereq import PrereqError
from webtrees_installer.prompts import PromptError, ask_yesno

if TYPE_CHECKING:
    from webtrees_installer.flow import StandaloneArgs

# `_write_admin_password_secret` issues three docker calls (volume
# create / docker run seed / volume rm rollback). 30 s is generous for
# the no-network paths (`docker volume`) and covers a slow daemon-side
# container start for the seed; a wedged daemon is bounded rather than
# hanging the interactive wizard indefinitely. Bigger than the probe
# timeout because `docker run` includes container creation + the
# subprocess-piped password write.
_DOCKER_SEED_TIMEOUT_S = 30.0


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
