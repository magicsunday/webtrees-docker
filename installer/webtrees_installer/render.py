"""Render Jinja2 templates into compose.yaml + .env."""

from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from urllib.parse import urlsplit

from jinja2 import Environment, PackageLoader, StrictUndefined

from webtrees_installer._alpine import ALPINE_BASE_IMAGE
from webtrees_installer._byod_invariants import (
    FIELD_NAMES,
    external_db_db_data_path_conflict_error,
    external_db_host_error,
    external_db_password_file_error,
    reuse_volumes_conflict_error,
)
from webtrees_installer._io import atomic_write_all
from webtrees_installer.versions import Catalog


@dataclass(frozen=True)
class RenderInput:
    """All values the templates need."""

    edition: str
    proxy_mode: str
    app_port: int | None
    domain: str | None
    admin_bootstrap: bool
    admin_user: str | None
    admin_email: str | None
    catalog: Catalog
    generated_at: datetime
    traefik_network: str = "traefik"
    enforce_https: bool = True
    pretty_urls: bool = False

    # #144 bundled database engine. `mariadb` keeps the historical
    # shape (db service + MARIADB_* env vars on phpfpm). `sqlite`
    # drops the db service entirely — webtrees writes to a single
    # file inside the `app` volume; phpfpm gets a SQLITE_DBNAME env
    # (the basename webtrees resolves to data/<dbname>.sqlite)
    # instead of MARIADB_*. The default keeps render_files()
    # backward-compatible.
    db_type: str = "mariadb"

    # #41 BYOD external-db: when True the rendered compose drops the
    # bundled `db:` service and points phpfpm at the operator-supplied
    # host. The four `external_db_*` strings carry the connection details
    # the wizard wrote to .env; `external_db_password_file` is the host
    # path bind-mounted into phpfpm at /secrets/external_db_password.
    # Defaults below keep render_files() backward-compatible for the
    # local-db path (all five values unused when use_external_db=False).
    use_external_db: bool = False
    external_db_host: str = ""
    external_db_port: int = 3306
    external_db_name: str = "webtrees"
    external_db_user: str = "webtrees"
    external_db_password_file: str = ""

    # #41 BYOD slice 2: host-path bind-mount for the database + media
    # named volumes. Empty string means "use a Docker-managed named
    # volume" (the default); non-empty means the compose template renders
    # `driver_opts: type=none, device=<path>, o=bind`. db_data_path is
    # only meaningful when use_external_db=False (validated upstream).
    db_data_path: str = ""
    media_path: str = ""

    # #41 BYOD slice 3: reuse named volumes from another compose project.
    # The string is a compose project name; the rendered compose pins
    # `database:` and `media:` to `<project>_database` / `<project>_media`
    # with `external: true`. Mutually exclusive with use_external_db,
    # db_data_path, and media_path — operators who want to mix patterns
    # layer compose.override.yaml manually.
    reuse_volumes_project: str = ""
    standalone_base_url: str | None = None


_VALID_EDITIONS = {"core", "full"}
_VALID_PROXY_MODES = {"standalone", "traefik"}
_VALID_DB_TYPES = {"mariadb", "sqlite"}


def render_files(*, input_model: RenderInput, target_dir: Path) -> None:
    """Write compose.yaml + .env + Makefile into target_dir from input_model.

    The renderer prepares all three texts first, then commits them via
    ``atomic_write_all``: every temp file is written before any swap, and
    the ``Path.replace`` swaps then run back-to-back. An interrupted run
    therefore never leaves a half-written individual file, and the window
    in which compose.yaml could be new while .env still points at the
    previous run's image tags is shrunk to the gap between bare rename(2)
    syscalls (it cannot be fully closed without a transactional
    filesystem — see ``atomic_write_all``). ``target_dir`` is created if it
    does not exist; all files land at mode 0644.
    """
    _validate(input_model)

    env_jinja = Environment(
        loader=PackageLoader("webtrees_installer", "templates"),
        undefined=StrictUndefined,
        keep_trailing_newline=True,
        trim_blocks=False,
        lstrip_blocks=False,
    )

    php_entry = input_model.catalog.default_php_entry
    context = {
        "edition": input_model.edition,
        "proxy_mode": input_model.proxy_mode,
        "app_port": input_model.app_port,
        "domain": input_model.domain,
        "admin_bootstrap": input_model.admin_bootstrap,
        "admin_user": input_model.admin_user,
        "admin_email": input_model.admin_email,
        "webtrees_version": php_entry.webtrees,
        "php_version": php_entry.php,
        "nginx_tag": input_model.catalog.nginx_tag,
        "installer_version": input_model.catalog.installer_version,
        "generated_at": input_model.generated_at.isoformat(),
        "traefik_network": input_model.traefik_network,
        "enforce_https": input_model.enforce_https,
        "base_url": _base_url(input_model),
        "pretty_urls": input_model.pretty_urls,
        "db_type": input_model.db_type,
        "use_external_db": input_model.use_external_db,
        "external_db_host": input_model.external_db_host,
        "external_db_port": input_model.external_db_port,
        "external_db_name": input_model.external_db_name,
        "external_db_user": input_model.external_db_user,
        "external_db_password_file": input_model.external_db_password_file,
        "db_data_path": input_model.db_data_path,
        "media_path": input_model.media_path,
        "reuse_volumes_project": input_model.reuse_volumes_project,
        # Pin lives in webtrees_installer._alpine and is consumed verbatim;
        # the templates carry no fallback, so a renaming bug here trips
        # Jinja's StrictUndefined immediately.
        "alpine_image": ALPINE_BASE_IMAGE,
    }

    compose_template = (
        "compose.standalone.j2"
        if input_model.proxy_mode == "standalone"
        else "compose.traefik.j2"
    )

    compose_text = env_jinja.get_template(compose_template).render(**context)
    env_text = env_jinja.get_template("env.j2").render(**context)
    makefile_text = env_jinja.get_template("Makefile.j2").render(**context)

    if target_dir.exists() and not target_dir.is_dir():
        raise NotADirectoryError(
            f"target_dir {target_dir} exists but is not a directory"
        )
    target_dir.mkdir(parents=True, exist_ok=True)
    atomic_write_all(
        [
            (target_dir / "compose.yaml", compose_text),
            (target_dir / ".env", env_text),
            (target_dir / "Makefile", makefile_text),
        ]
    )


def _base_url(input_model: RenderInput) -> str:
    """Return the public base URL, or an empty string when it cannot be known.

    Traefik knows the visitor-facing domain. Standalone uses only an
    explicitly supplied URL; the local port alone cannot identify it.
    """
    if input_model.proxy_mode != "traefik":
        return input_model.standalone_base_url or ""

    scheme = "https" if input_model.enforce_https else "http"

    return f"{scheme}://{input_model.domain}"


def validate_standalone_base_url(value: str) -> None:
    """Validate an explicit absolute URL safe to emit in Compose."""
    message = "--base-url must be an absolute HTTP(S) URL without credentials, query, or fragment."
    # Exclude quotes, controls, and Compose dollar expansion before rendering.
    if re.fullmatch(r"https?://[A-Za-z0-9._~:/\[\]%-]+", value) is None:
        raise ValueError(message)
    try:
        url = urlsplit(value)
        port = url.port
    except ValueError as exc:
        raise ValueError(message) from exc
    if not url.hostname or re.fullmatch(r"[A-Za-z0-9.:-]+", url.hostname) is None or port == 0:
        raise ValueError(message)


def _validate(input_model: RenderInput) -> None:
    """Reject obviously malformed RenderInput before any I/O happens."""
    if input_model.edition not in _VALID_EDITIONS:
        raise ValueError(
            f"edition must be one of {_VALID_EDITIONS}, got {input_model.edition!r}"
        )
    if input_model.proxy_mode not in _VALID_PROXY_MODES:
        raise ValueError(
            f"proxy_mode must be one of {_VALID_PROXY_MODES}, "
            f"got {input_model.proxy_mode!r}"
        )
    if input_model.db_type not in _VALID_DB_TYPES:
        raise ValueError(
            f"db_type must be one of {_VALID_DB_TYPES}, "
            f"got {input_model.db_type!r}"
        )
    if input_model.proxy_mode == "standalone" and input_model.app_port is None:
        raise ValueError("standalone proxy_mode requires app_port")
    if input_model.proxy_mode == "traefik" and not input_model.domain:
        raise ValueError("traefik proxy_mode requires domain")
    if input_model.standalone_base_url is not None:
        if input_model.proxy_mode != "standalone" or not input_model.admin_bootstrap:
            raise ValueError("--base-url requires a standalone-proxy headless install.")
        validate_standalone_base_url(input_model.standalone_base_url)
    if input_model.admin_bootstrap and not input_model.admin_user:
        raise ValueError("admin_bootstrap=True requires admin_user")
    if input_model.admin_bootstrap and not input_model.admin_email:
        raise ValueError("admin_bootstrap=True requires admin_email")
    # External-db invariants: the flow layer's _validate_external_db_inputs
    # rejects every realistic failure mode (missing host, missing /
    # malformed password file, identifier shell-escape, port range) with
    # operator-actionable PromptError messages. The two checks below are a
    # thin safety net for callers that bypass the flow (direct
    # render_files() invocations from tests / scripts) — they catch the
    # two unrecoverable invariants that would otherwise emit a broken
    # compose.yaml: empty host (no MARIADB_HOST resolution) and empty
    # password-file path (the EXTERNAL_DB_PASSWORD_FILE:?... compose
    # guard in compose.standalone.j2 catches it at up-time, but failing
    # at render time is cheaper). The predicates are shared with the flow
    # layer via _byod_invariants; only the field-shaped wording differs.
    host_error = external_db_host_error(
        use_external_db=input_model.use_external_db,
        host=input_model.external_db_host,
        naming=FIELD_NAMES,
    )
    if host_error is not None:
        raise ValueError(host_error)
    password_file_error = external_db_password_file_error(
        use_external_db=input_model.use_external_db,
        password_file=input_model.external_db_password_file,
        naming=FIELD_NAMES,
    )
    if password_file_error is not None:
        raise ValueError(password_file_error)
    # --db-data-path bind-mounts the bundled `db:` service's
    # /var/lib/mysql. With use_external_db=True there is no `db:`
    # service to mount into, so the two flags are mutually exclusive.
    # Shared with the flow layer's _validate_byod_bind_paths via the same
    # predicate; only the conflict-label vocabulary differs.
    db_data_path_error = external_db_db_data_path_conflict_error(
        use_external_db=input_model.use_external_db,
        db_data_path=bool(input_model.db_data_path),
        naming=FIELD_NAMES,
    )
    if db_data_path_error is not None:
        raise ValueError(db_data_path_error)
    # reuse_volumes_project is the operator's "pick up an existing
    # compose project's named volumes" shortcut; mixing it with the
    # other BYOD shapes confuses both layers and produces a compose
    # that compose itself rejects (cannot both `external: true` and
    # carry `driver_opts`). One-of-three discipline.
    if input_model.reuse_volumes_project:
        reuse_error = reuse_volumes_conflict_error(
            use_external_db=input_model.use_external_db,
            db_data_path=bool(input_model.db_data_path),
            media_path=bool(input_model.media_path),
            naming=FIELD_NAMES,
        )
        if reuse_error is not None:
            raise ValueError(reuse_error)
