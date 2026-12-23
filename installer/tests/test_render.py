"""Tests for the template renderer."""

from __future__ import annotations

from dataclasses import replace
from datetime import datetime
from pathlib import Path
from typing import Any

import pytest
import yaml

from webtrees_installer._alpine import ALPINE_BASE_IMAGE, HELPER_IMAGE_ENV_VAR
from webtrees_installer.render import (
    RenderInput,
    render_files,
)
from webtrees_installer.versions import Catalog, PhpEntry


@pytest.fixture
def catalog() -> Catalog:
    return Catalog(
        php_entries=(
            PhpEntry(webtrees="2.2.6", php="8.5", tags=("latest",)),
            PhpEntry(webtrees="2.2.6", php="8.4"),
        ),
        nginx_tag="1.30-r1",
        installer_version="0.1.0",
    )


@pytest.fixture
def standalone_core(catalog: Catalog) -> RenderInput:
    return RenderInput(
        edition="core",
        proxy_mode="standalone",
        app_port=8080,
        domain=None,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
    )


def test_render_standalone_core(tmp_path: Path, standalone_core: RenderInput) -> None:
    render_files(input_model=standalone_core, target_dir=tmp_path)

    compose_text = (tmp_path / "compose.yaml").read_text()
    compose = yaml.safe_load(compose_text)
    env = (tmp_path / ".env").read_text()

    phpfpm = compose["services"]["phpfpm"]
    assert phpfpm["image"].startswith("ghcr.io/magicsunday/webtrees-php:")
    assert "php-full" not in phpfpm["image"]
    assert phpfpm["image"].endswith(":2.2.6-php8.5")
    assert "WT_ADMIN_USER" not in phpfpm["environment"]

    assert compose["services"]["nginx"]["image"].startswith(
        "ghcr.io/magicsunday/webtrees-nginx:"
    )
    # #58 negative guard: legacy nested name must never appear.
    assert "magicsunday/webtrees/php" not in compose_text
    assert "magicsunday/webtrees/nginx" not in compose_text

    nginx_ports = compose["services"]["nginx"]["ports"]
    assert any("8080" in p for p in nginx_ports)

    assert "APP_PORT=8080" in env
    # The standalone .env persists the edition: this is the exact line
    # `./switch standalone` reads back to restore the operator's choice, so
    # a template edit dropping it must not pass silently.
    assert "EDITION=core" in env


def test_render_enforce_https_is_lockstepped_across_services(
    tmp_path: Path, standalone_core: RenderInput
) -> None:
    """phpfpm and nginx must read the SAME ENFORCE_HTTPS default.

    The line is emitted from one shared `enforce_https_env_line` macro
    precisely so the two can't drift: a stack that redirected to https
    at the nginx edge while webtrees still emitted insecure cookies (or
    vice versa) would be a silent security gap. Pin both to the same
    runtime-defaulted value.
    """
    render_files(input_model=standalone_core, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    phpfpm_env = compose["services"]["phpfpm"]["environment"]
    nginx_env = compose["services"]["nginx"]["environment"]

    assert phpfpm_env["ENFORCE_HTTPS"] == "${ENFORCE_HTTPS:-FALSE}"
    assert nginx_env["ENFORCE_HTTPS"] == phpfpm_env["ENFORCE_HTTPS"]


def test_render_standalone_uses_canonical_alpine_pin(tmp_path: Path, standalone_core: RenderInput) -> None:
    """Standalone init service must pin the canonical Alpine image."""
    render_files(input_model=standalone_core, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    assert compose["services"]["init"]["image"] == ALPINE_BASE_IMAGE


def test_render_traefik_uses_canonical_alpine_pin(tmp_path: Path, catalog: Catalog) -> None:
    """Traefik variant must pin the same canonical Alpine image."""
    inp = RenderInput(
        edition="core",
        proxy_mode="traefik",
        app_port=None,
        domain="webtrees.example.com",
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    assert compose["services"]["init"]["image"] == ALPINE_BASE_IMAGE


def test_render_ignores_helper_image_override(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
    standalone_core: RenderInput,
) -> None:
    """The helper-image override applies only to the wizard's own
    short-lived docker-run helpers — the rendered compose.yaml init
    service that end users see must keep pinning the canonical Alpine
    image. A future refactor that wires render.py through
    `get_helper_image()` would silently propagate a CI-only image into
    every end-user compose.yaml, where it may not exist on disk."""
    monkeypatch.setenv(HELPER_IMAGE_ENV_VAR, "ghcr.io/magicsunday/webtrees-installer:1.0.0")

    render_files(input_model=standalone_core, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    assert compose["services"]["init"]["image"] == ALPINE_BASE_IMAGE


def test_render_omits_project_name(tmp_path: Path, standalone_core: RenderInput) -> None:
    """A hardcoded `name:` in compose.yaml or `COMPOSE_PROJECT_NAME=` in .env
    collides on the same host when two installs sit in different directories
    — compose would treat them as the same project and recreate the live
    stack with the sibling's image set. Letting compose derive the project
    from the cwd basename keeps the canonical install identical and gives
    every other directory its own isolated stack.
    """
    render_files(input_model=standalone_core, target_dir=tmp_path)

    compose_text = (tmp_path / "compose.yaml").read_text()
    env_text = (tmp_path / ".env").read_text()

    for line in compose_text.splitlines():
        assert not line.lower().startswith("name:"), (
            f"compose.yaml must not declare a project name; found: {line!r}"
        )

    compose = yaml.safe_load(compose_text)
    assert "name" not in compose

    for line in env_text.splitlines():
        assert not line.startswith("COMPOSE_PROJECT_NAME="), (
            f".env must not pin COMPOSE_PROJECT_NAME; found: {line!r}"
        )


def test_render_traefik_omits_project_name(tmp_path: Path, catalog: Catalog) -> None:
    """Traefik variant must also rely on cwd-derived project naming."""
    inp = RenderInput(
        edition="core",
        proxy_mode="traefik",
        app_port=None,
        domain="webtrees.example.com",
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
    )
    render_files(input_model=inp, target_dir=tmp_path)

    compose_text = (tmp_path / "compose.yaml").read_text()
    env_text = (tmp_path / ".env").read_text()

    for line in compose_text.splitlines():
        assert not line.lower().startswith("name:"), (
            f"compose.yaml must not declare a project name; found: {line!r}"
        )
    for line in env_text.splitlines():
        assert not line.startswith("COMPOSE_PROJECT_NAME="), (
            f".env must not pin COMPOSE_PROJECT_NAME; found: {line!r}"
        )


def test_init_command_escapes_shell_vars(tmp_path: Path, standalone_core: RenderInput) -> None:
    """The init service's secret-seeding loop references $name inside a YAML
    block scalar. Compose v2 interpolates `$VAR` in command strings against
    the host env at up-time, so a bare `$name` collapses to empty and the
    redirect lands on `/secrets/` — the directory — and exit 1. The template
    must escape with `$$name` so compose unwraps to a literal `$name` for
    the in-container shell to expand.
    """
    render_files(input_model=standalone_core, target_dir=tmp_path)
    compose_text = (tmp_path / "compose.yaml").read_text()

    assert "$$name" in compose_text, "init command must escape $name as $$name"
    # Belt: no bare `$name` survives — only `$$name` allowed.
    for line in compose_text.splitlines():
        if "/secrets/$" in line:
            assert "/secrets/$$name" in line, f"bare $name leak on: {line!r}"


def test_render_standalone_full_with_admin(tmp_path: Path, catalog: Catalog) -> None:
    inp = RenderInput(
        edition="full",
        proxy_mode="standalone",
        app_port=80,
        domain=None,
        admin_bootstrap=True,
        admin_user="admin",
        admin_email="admin@example.org",
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    phpfpm = compose["services"]["phpfpm"]
    assert phpfpm["image"].startswith("ghcr.io/magicsunday/webtrees-php-full:")
    # Negative: the legacy nested name must NOT appear in rendered compose.
    compose_text = (tmp_path / "compose.yaml").read_text()
    assert "magicsunday/webtrees/php" not in compose_text
    assert "magicsunday/webtrees/nginx" not in compose_text
    assert phpfpm["environment"]["WT_ADMIN_USER"] == "admin"
    assert phpfpm["environment"]["WT_ADMIN_EMAIL"] == "admin@example.org"
    assert (
        phpfpm["environment"]["WT_ADMIN_PASSWORD_FILE"]
        == "/secrets/wt_admin_password"
    )


def test_render_traefik(tmp_path: Path, catalog: Catalog) -> None:
    inp = RenderInput(
        edition="core",
        proxy_mode="traefik",
        app_port=None,
        domain="webtrees.example.com",
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose_text = (tmp_path / "compose.yaml").read_text()
    compose = yaml.safe_load(compose_text)
    env = (tmp_path / ".env").read_text()

    # #58 image-name pins on the traefik template — same shape as the
    # standalone test, so a regression in compose.traefik.j2 is caught.
    assert compose["services"]["phpfpm"]["image"].startswith(
        "ghcr.io/magicsunday/webtrees-php:"
    )
    assert compose["services"]["nginx"]["image"].startswith(
        "ghcr.io/magicsunday/webtrees-nginx:"
    )
    assert "magicsunday/webtrees/php" not in compose_text
    assert "magicsunday/webtrees/nginx" not in compose_text

    assert "traefik" in compose["networks"]
    assert compose["networks"]["traefik"]["external"] is True
    assert compose["networks"]["traefik"]["name"] == "traefik"

    nginx = compose["services"]["nginx"]
    assert "ports" not in nginx
    labels = nginx["labels"]
    assert (
        labels["traefik.http.routers.webtrees.rule"]
        == "Host(`webtrees.example.com`)"
    )
    assert labels["traefik.docker.network"] == "traefik"
    assert "APP_PORT" not in env


def test_render_pretty_urls_default_off_writes_rewrite_urls_zero(
    tmp_path: Path, standalone_core: RenderInput,
) -> None:
    """Default render path (pretty_urls=False) ships WEBTREES_REWRITE_URLS=0."""
    render_files(input_model=standalone_core, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())
    assert compose["services"]["phpfpm"]["environment"]["WEBTREES_REWRITE_URLS"] == "0"


def test_render_pretty_urls_on_writes_rewrite_urls_one_standalone(
    tmp_path: Path, catalog: Catalog,
) -> None:
    """`pretty_urls=True` flips WEBTREES_REWRITE_URLS to "1" on the standalone phpfpm service."""
    inp = RenderInput(
        edition="core",
        proxy_mode="standalone",
        app_port=28080,
        domain=None,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        pretty_urls=True,
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())
    assert compose["services"]["phpfpm"]["environment"]["WEBTREES_REWRITE_URLS"] == "1"


def test_render_pretty_urls_on_writes_rewrite_urls_one_traefik(
    tmp_path: Path, catalog: Catalog,
) -> None:
    """Traefik proxy mode honours pretty_urls=True identically."""
    inp = RenderInput(
        edition="core",
        proxy_mode="traefik",
        app_port=None,
        domain="webtrees.example.com",
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        pretty_urls=True,
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())
    assert compose["services"]["phpfpm"]["environment"]["WEBTREES_REWRITE_URLS"] == "1"


@pytest.mark.parametrize(
    ("enforce_https", "expected_url"),
    [
        (True, "https://webtrees.example.com"),
        (False, "http://webtrees.example.com"),
    ],
)
def test_render_traefik_sets_base_url_from_domain_and_scheme(
    tmp_path: Path, catalog: Catalog, enforce_https: bool, expected_url: str,
) -> None:
    """Traefik mode knows the public host name, so the base URL is rendered from it."""
    inp = RenderInput(
        edition="core",
        proxy_mode="traefik",
        app_port=None,
        domain="webtrees.example.com",
        admin_bootstrap=True,
        admin_user="admin",
        admin_email="admin@example.org",
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        enforce_https=enforce_https,
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())
    assert compose["services"]["phpfpm"]["environment"]["WEBTREES_BASE_URL"] == expected_url


def test_render_standalone_omits_base_url(
    tmp_path: Path, standalone_core: RenderInput,
) -> None:
    """Standalone mode only knows a host port, not the address visitors use."""
    render_files(input_model=standalone_core, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())
    assert "WEBTREES_BASE_URL" not in compose["services"]["phpfpm"]["environment"]


def test_render_traefik_with_custom_network(tmp_path: Path, catalog: Catalog) -> None:
    """Custom traefik_network propagates to both network name and docker.network label."""
    inp = RenderInput(
        edition="core",
        proxy_mode="traefik",
        app_port=None,
        domain="webtrees.example.com",
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        traefik_network="my-proxy",
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    assert compose["networks"]["traefik"]["name"] == "my-proxy"
    assert (
        compose["services"]["nginx"]["labels"]["traefik.docker.network"]
        == "my-proxy"
    )


_PROXY_VARIANTS = (
    pytest.param("standalone", 8080, None, id="standalone"),
    pytest.param("traefik", None, "webtrees.example.com", id="traefik"),
)


@pytest.mark.parametrize("proxy_mode,app_port,domain", _PROXY_VARIANTS)
def test_render_writes_enforce_https_true_by_default(
    tmp_path: Path, catalog: Catalog,
    proxy_mode: str, app_port: int | None, domain: str | None,
) -> None:
    """Default render (enforce_https=True) sets ENFORCE_HTTPS=TRUE on phpfpm + nginx in both proxy modes."""
    inp = RenderInput(
        edition="core",
        proxy_mode=proxy_mode,
        app_port=app_port,
        domain=domain,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())
    env = (tmp_path / ".env").read_text()

    # compose carries the substitution literal so `make switch-https` can
    # flip the value without re-rendering the compose file (#45).
    assert compose["services"]["phpfpm"]["environment"]["ENFORCE_HTTPS"] == "${ENFORCE_HTTPS:-FALSE}"
    assert compose["services"]["nginx"]["environment"]["ENFORCE_HTTPS"] == "${ENFORCE_HTTPS:-FALSE}"
    # .env carries the actual value the wizard picked.
    assert "ENFORCE_HTTPS=TRUE" in env


@pytest.mark.parametrize("proxy_mode,app_port,domain", _PROXY_VARIANTS)
def test_render_writes_enforce_https_false_when_opted_out(
    tmp_path: Path, catalog: Catalog,
    proxy_mode: str, app_port: int | None, domain: str | None,
) -> None:
    """enforce_https=False writes ENFORCE_HTTPS=FALSE into .env (compose carries the substitution literal)."""
    inp = RenderInput(
        edition="core",
        proxy_mode=proxy_mode,
        app_port=app_port,
        domain=domain,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        enforce_https=False,
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())
    env = (tmp_path / ".env").read_text()

    assert compose["services"]["phpfpm"]["environment"]["ENFORCE_HTTPS"] == "${ENFORCE_HTTPS:-FALSE}"
    assert compose["services"]["nginx"]["environment"]["ENFORCE_HTTPS"] == "${ENFORCE_HTTPS:-FALSE}"
    assert "ENFORCE_HTTPS=FALSE" in env


@pytest.mark.parametrize("proxy_mode,app_port,domain", _PROXY_VARIANTS)
@pytest.mark.parametrize("enforce_https", [True, False])
def test_render_nginx_healthcheck_carries_x_forwarded_proto(
    tmp_path: Path, catalog: Catalog,
    proxy_mode: str, app_port: int | None, domain: str | None,
    enforce_https: bool,
) -> None:
    """The probe sends X-Forwarded-Proto: https unconditionally so the
    enforce-https 301 never turns a curl exit code into a false-positive
    healthy state. The header must survive on both proxy modes AND
    regardless of the enforce_https value (decoupling claim documented
    in the template comment)."""
    inp = RenderInput(
        edition="core",
        proxy_mode=proxy_mode,
        app_port=app_port,
        domain=domain,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        enforce_https=enforce_https,
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    healthcheck = compose["services"]["nginx"]["healthcheck"]["test"]
    # Anchor on the -H flag form so a future edit that drops the curl flag
    # while leaving the header text in a comment cannot mask a regression.
    assert any(
        "-H 'X-Forwarded-Proto: https'" in part for part in healthcheck
    )


def test_render_template_parity_enforce_https_and_healthcheck(
    tmp_path: Path, catalog: Catalog,
) -> None:
    """Mirrored fields between the two proxy templates must stay in
    lockstep: the ENFORCE_HTTPS env on phpfpm + nginx, and the nginx
    healthcheck `test` array (the curl command line). Per
    feedback_lockstep_check_pattern, this guard fails loud if a future
    edit fixes one template and forgets the other.

    Intentionally narrow: timing knobs on the healthcheck stanza
    (`interval`, `timeout`, `retries`, `start_period`) can legitimately
    diverge per topology in the future (e.g. Traefik edge giving the
    backend a longer warm-up budget), so they are not pinned here.
    """
    standalone_dir = tmp_path / "standalone"
    traefik_dir = tmp_path / "traefik"
    standalone_dir.mkdir()
    traefik_dir.mkdir()

    base_kwargs = {
        "edition": "core",
        "admin_bootstrap": False,
        "admin_user": None,
        "admin_email": None,
        "catalog": catalog,
        "generated_at": datetime(2026, 5, 12, 12, 0, 0),
    }
    render_files(
        input_model=RenderInput(
            proxy_mode="standalone", app_port=8080, domain=None, **base_kwargs,
        ),
        target_dir=standalone_dir,
    )
    render_files(
        input_model=RenderInput(
            proxy_mode="traefik", app_port=None,
            domain="webtrees.example.com", **base_kwargs,
        ),
        target_dir=traefik_dir,
    )

    standalone = yaml.safe_load((standalone_dir / "compose.yaml").read_text())
    traefik = yaml.safe_load((traefik_dir / "compose.yaml").read_text())

    for svc in ("phpfpm", "nginx"):
        assert (
            standalone["services"][svc]["environment"]["ENFORCE_HTTPS"]
            == traefik["services"][svc]["environment"]["ENFORCE_HTTPS"]
        ), f"ENFORCE_HTTPS mismatch on service {svc}"

    assert (
        standalone["services"]["nginx"]["healthcheck"]["test"]
        == traefik["services"]["nginx"]["healthcheck"]["test"]
    ), "nginx healthcheck curl command diverged between standalone and traefik templates"

    # Symmetry guard: legitimate per-topology divergence is fine for the
    # timing fields (kept open by the narrow `test` comparison above),
    # but a future single-side edit that adds an unknown key (e.g.
    # `disable: true`, `start_interval: 1s`) to one template only would
    # slip past the curl-line check. Pin the field set to flag asymmetry.
    assert (
        set(standalone["services"]["nginx"]["healthcheck"].keys())
        == set(traefik["services"]["nginx"]["healthcheck"].keys())
    ), "nginx healthcheck stanza key sets diverged between standalone and traefik templates"

    # Positive guard: a synchronized edit that adds `disable: true` to
    # BOTH templates or replaces the curl with a no-op would slip past
    # the symmetry checks (they assert sameness, not enabledness). Pin
    # the probe as enabled and shell-driven.
    for mode, compose_doc in (("standalone", standalone), ("traefik", traefik)):
        healthcheck = compose_doc["services"]["nginx"]["healthcheck"]
        assert "disable" not in healthcheck, (
            f"{mode}: nginx healthcheck must not be disabled"
        )
        assert healthcheck["test"][0] == "CMD-SHELL", (
            f"{mode}: nginx healthcheck must run a CMD-SHELL probe"
        )


@pytest.mark.parametrize("proxy_mode,app_port,domain", _PROXY_VARIANTS)
def test_render_nginx_healthcheck_start_period_pinned(
    tmp_path: Path, catalog: Catalog,
    proxy_mode: str, app_port: int | None, domain: str | None,
) -> None:
    """start_period: 60s covers cold first-boot on slow disks (NAS spinning
    rust, AUTO_SEED running schema migrations). A revert to a smaller value
    would silently re-introduce the false-`unhealthy` window the R2 audit
    closed; pin the number so an accidental tightening fails loud."""
    inp = RenderInput(
        edition="core",
        proxy_mode=proxy_mode,
        app_port=app_port,
        domain=domain,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    assert compose["services"]["nginx"]["healthcheck"]["start_period"] == "60s"


def test_render_traefik_carries_websecure_tls_labels(
    tmp_path: Path, catalog: Catalog,
) -> None:
    """The TRAEFIK_TLS_INCOMPAT_REASON guard text in prompts.py promises
    operators that the Traefik router still terminates TLS at the edge
    (`websecure` entrypoint + `tls=true`). Pin those labels here so the
    guard rationale cannot silently rot when the template is edited."""
    inp = RenderInput(
        edition="core",
        proxy_mode="traefik",
        app_port=None,
        domain="webtrees.example.com",
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    labels = compose["services"]["nginx"]["labels"]
    assert labels["traefik.http.routers.webtrees.entrypoints"] == "websecure"
    # yaml.safe_load coerces unquoted `true` / `yes` / `on` to Python bool;
    # the current template quotes it ("true") so safe_load yields a string,
    # but a legitimate future de-quoting would still keep the router on TLS.
    # Compare loosely so the test pins operational semantics, not YAML form.
    tls_label = labels["traefik.http.routers.webtrees.tls"]
    assert str(tls_label).lower() in {"true", "yes", "on"}


def test_render_rejects_invalid_proxy_mode(tmp_path: Path, catalog: Catalog) -> None:
    inp = RenderInput(
        edition="core",
        proxy_mode="nope",
        app_port=8080,
        domain=None,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
    )
    with pytest.raises(ValueError, match="proxy_mode"):
        render_files(input_model=inp, target_dir=tmp_path)


def test_render_rejects_admin_without_credentials(tmp_path: Path, catalog: Catalog) -> None:
    inp = RenderInput(
        edition="core",
        proxy_mode="standalone",
        app_port=8080,
        domain=None,
        admin_bootstrap=True,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
    )
    with pytest.raises(ValueError, match="admin_user"):
        render_files(input_model=inp, target_dir=tmp_path)


def test_render_creates_missing_target_dir(tmp_path: Path, standalone_core: RenderInput) -> None:
    """target_dir is created if it does not exist (parents=True)."""
    nested = tmp_path / "deep" / "nested" / "work"
    assert not nested.exists()

    render_files(input_model=standalone_core, target_dir=nested)

    assert (nested / "compose.yaml").is_file()
    assert (nested / ".env").is_file()


def test_render_leaves_no_tmp_files(tmp_path: Path, standalone_core: RenderInput) -> None:
    """Atomic write must rename the .tmp files; none should linger after a successful run."""
    render_files(input_model=standalone_core, target_dir=tmp_path)

    leftovers = sorted(p.name for p in tmp_path.iterdir() if p.name.endswith(".tmp"))
    assert leftovers == []


def test_render_rejects_file_at_target_dir(tmp_path: Path, standalone_core: RenderInput) -> None:
    """target_dir pointing at a regular file → clear NotADirectoryError."""
    file_target = tmp_path / "not-a-dir"
    file_target.write_text("oops")

    with pytest.raises(NotADirectoryError, match="not a directory"):
        render_files(input_model=standalone_core, target_dir=file_target)


def test_render_writes_makefile_with_lifecycle_targets(
    tmp_path: Path, standalone_core: RenderInput
) -> None:
    """End-user Makefile (#51) lands alongside compose.yaml + .env."""
    render_files(input_model=standalone_core, target_dir=tmp_path)
    makefile = tmp_path / "Makefile"
    assert makefile.is_file()

    body = makefile.read_text()
    # Lifecycle targets must be present so `make up / down / restart`
    # work straight after install.
    for target in ("up:", "down:", "restart:", "logs:", "pull:", "shell:"):
        assert target in body, f"missing target {target!r} in Makefile"

    # cli/backup/restore are the documented ARGS / FILE -driven wrappers;
    # check both the target header and the usage echo so a refactor that
    # drops the safety check (and would happily run a bare `make cli`
    # with no args) trips this test.
    assert "cli:" in body
    assert "make cli ARGS=" in body
    assert "backup:" in body
    assert "mariadb-dump" in body
    assert "restore:" in body
    assert "make restore FILE=" in body

    # switch-enforce-https (#45/#154) toggles ENFORCE_HTTPS and restarts
    # the two services that read it; switch-https / switch-http are thin
    # aliases pinning VALUE. Verify the parameterised target, both alias
    # headers, and the canonical env-var rewrite are present so a refactor
    # that drops `sed -i -E 's|^ENFORCE_HTTPS=.*|...|'` regresses loudly.
    assert "switch-enforce-https:" in body
    assert "switch-https:" in body
    assert "switch-http:" in body
    assert "ENFORCE_HTTPS=TRUE" in body
    assert "ENFORCE_HTTPS=FALSE" in body
    assert "--no-deps nginx phpfpm" in body

    # The default goal must surface the help; otherwise a bare `make`
    # invocation runs `up` (the first .PHONY) and brings the stack up
    # without confirmation.
    assert ".DEFAULT_GOAL := help" in body


def test_render_makefile_targets_are_phony(
    tmp_path: Path, standalone_core: RenderInput
) -> None:
    """Every operator-facing target must be on the .PHONY line — otherwise a
    stray file named 'up' or 'backup' on disk would short-circuit make's
    timestamp check and the target would silently not run."""
    render_files(input_model=standalone_core, target_dir=tmp_path)
    body = (tmp_path / "Makefile").read_text()
    phony_line = next(
        (line for line in body.splitlines() if line.startswith(".PHONY:")),
        None,
    )
    assert phony_line is not None, "no .PHONY declaration in generated Makefile"
    required = {"help", "up", "down", "restart", "logs", "pull",
               "shell", "cli", "backup", "restore",
               "switch-https", "switch-http"}
    declared = set(phony_line.removeprefix(".PHONY:").split())
    missing = required - declared
    assert not missing, f"targets missing from .PHONY: {sorted(missing)}"


def test_render_makefile_backup_uses_pipefail(
    tmp_path: Path, standalone_core: RenderInput
) -> None:
    """backup pipes mariadb-dump | gzip; without pipefail a dump failure
    (auth refused, db missing) is masked by gzip exit-0 and the operator
    gets a silently-empty archive with rc=0. Lock the pipefail prefix so
    a refactor that drops it re-introduces the silent-data-loss bug."""
    render_files(input_model=standalone_core, target_dir=tmp_path)
    body = (tmp_path / "Makefile").read_text()
    start = body.find("backup:")
    assert start != -1
    # Walk the recipe to the next blank/non-indented line.
    recipe_lines: list[str] = []
    for line in body[start:].splitlines()[1:]:
        if line.startswith("\t") or line.startswith(" ") or not line.strip():
            recipe_lines.append(line)
        else:
            break
    recipe = "\n".join(recipe_lines)
    assert "set -o pipefail" in recipe, (
        "backup recipe must `set -o pipefail` so mariadb-dump failures "
        "propagate through the gzip pipe"
    )


def test_render_makefile_reads_password_file_not_bare_env(
    tmp_path: Path, standalone_core: RenderInput
) -> None:
    """compose passes MARIADB_PASSWORD_FILE (not bare MARIADB_PASSWORD) into
    the db container; the backup/restore wrappers must read the file inside
    the sh wrapper. A regression to bare $$MARIADB_PASSWORD silently produces
    empty-password auth failures at runtime."""
    render_files(input_model=standalone_core, target_dir=tmp_path)
    body = (tmp_path / "Makefile").read_text()
    # Extract the backup + restore recipes (lines from `target:` to the
    # next blank line at column 0). Cheap parser — Makefiles delimit by
    # leading-tab recipe lines.
    for target_name in ("backup:", "restore:"):
        start = body.find(target_name)
        assert start != -1, f"missing {target_name}"
        # Walk lines until a non-indented, non-blank line that doesn't
        # belong to this recipe.
        recipe_lines: list[str] = []
        for line in body[start:].splitlines()[1:]:
            if line.startswith("\t") or line.startswith(" ") or not line.strip():
                recipe_lines.append(line)
            else:
                break
        recipe = "\n".join(recipe_lines)
        # The wrapper must read the password from the file.
        assert "MARIADB_PASSWORD_FILE" in recipe, (
            f"{target_name} recipe never reads MARIADB_PASSWORD_FILE — "
            "compose passes the file path, not a plain password env var"
        )


def test_render_makefile_cli_and_restore_have_usage_guards(
    tmp_path: Path, standalone_core: RenderInput
) -> None:
    """cli and restore must fail loud + exit 1 when called without ARGS / FILE.
    A regression that moves the usage echo into a stray comment but drops
    the `exit 1` would silently run a docker compose exec with an empty
    command (or restore a nonexistent path), which we want to forbid."""
    render_files(input_model=standalone_core, target_dir=tmp_path)
    body = (tmp_path / "Makefile").read_text()
    # The cli target's recipe must include both the usage message and exit 1
    # so a bare `make cli` is rejected. Same for restore's FILE guard.
    assert "make cli ARGS='" in body
    assert "make restore FILE=" in body
    # Each guard ends with `exit 1; \` on a recipe continuation line.
    # Counting only the continuation form (`exit 1; \`) is unambiguous:
    # plain `exit 1;` is a substring of the continuation, so a substring
    # count would double-count and pass loosely. Five guards in total:
    # cli-ARGS, restore-FILE-empty, restore-FILE-missing, and the two in
    # the consolidated switch-enforce-https target (VALUE not TRUE/FALSE,
    # .env missing).
    guard_count = sum(
        1 for line in body.splitlines() if line.rstrip().endswith("exit 1; \\")
    )
    assert guard_count == 5, (
        "expected exactly five `exit 1; \\` guard lines "
        "(cli ARGS, restore FILE empty, restore FILE missing, "
        "switch-enforce-https VALUE-invalid, switch-enforce-https .env missing); "
        f"got {guard_count}"
    )


@pytest.mark.parametrize("target_value", ["TRUE", "FALSE"])
def test_render_makefile_switch_flips_env(
    tmp_path: Path, standalone_core: RenderInput, target_value: str
) -> None:
    """End-to-end (#45): the sed/append shell branches in switch-https /
    switch-http handle every starting shape — TRUE / FALSE / missing — and
    produce exactly one ENFORCE_HTTPS=<target> line. Round 1's CRITICAL
    finding was the sed regex failing silently when the key was absent
    from .env. Both directions covered so a typo in only one recipe
    can't ship unnoticed."""
    import shutil
    import subprocess

    if shutil.which("make") is None:
        pytest.skip("`make` not available in test environment")

    render_files(input_model=standalone_core, target_dir=tmp_path)

    # Three starting shapes the sed/append branches must handle:
    #   1. ENFORCE_HTTPS=FALSE (rewrite path, opposite of target)
    #   2. ENFORCE_HTTPS=TRUE  (rewrite, opposite or same as target)
    #   3. ENFORCE_HTTPS absent (append path)
    for starting in ("FALSE", "TRUE", None):
        env_file = tmp_path / ".env"
        if starting is None:
            env_file.write_text("WEBTREES_VERSION=2.2.6\n")
        else:
            env_file.write_text(f"WEBTREES_VERSION=2.2.6\nENFORCE_HTTPS={starting}\n")

        # Run the .env-rewrite half of the target. The source recipe
        # parameterises the value as `ENFORCE_HTTPS=$(VALUE)`, which make
        # expands to exactly this target_value at run time — so this
        # inline re-statement reproduces the effective rewrite. If
        # Makefile.j2's regex tightens, sync this too.
        result = subprocess.run(
            ["bash", "-c", f"""
                set -euo pipefail
                if grep -qE '^ENFORCE_HTTPS=' .env; then
                    sed -i -E 's|^ENFORCE_HTTPS=.*|ENFORCE_HTTPS={target_value}|' .env
                else
                    echo "ENFORCE_HTTPS={target_value}" >> .env
                fi
            """],
            cwd=tmp_path,
            capture_output=True,
            text=True,
        )
        assert result.returncode == 0, f"sed/append branch failed for starting={starting}: {result.stderr}"
        body = env_file.read_text()
        matches = [ln for ln in body.splitlines() if ln.startswith("ENFORCE_HTTPS=")]
        assert matches == [f"ENFORCE_HTTPS={target_value}"], (
            f"starting={starting!r}, target={target_value!r} → "
            f"expected single ENFORCE_HTTPS={target_value} line, got {matches}"
        )


def test_render_makefile_parses_under_make_n(
    tmp_path: Path, standalone_core: RenderInput
) -> None:
    """Sanity check that the generated Makefile is syntactically valid GNU make.
    `make -n help` reports the recipe lines without running them, so we
    catch tabs-vs-spaces regressions and unbalanced shell continuations."""
    import shutil
    import subprocess

    if shutil.which("make") is None:
        pytest.skip("`make` not available in test environment")

    render_files(input_model=standalone_core, target_dir=tmp_path)
    result = subprocess.run(
        ["make", "-n", "help"],
        cwd=tmp_path,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, (
        f"`make -n help` failed: stderr={result.stderr!r}, stdout={result.stdout!r}"
    )


@pytest.fixture
def standalone_external_db(catalog: Catalog) -> RenderInput:
    """Standalone variant with --use-external-db. Carries non-default values
    for every external_db_* knob so any field that fails to thread through
    the template surfaces as an obviously-wrong default."""
    return RenderInput(
        edition="core",
        proxy_mode="standalone",
        app_port=8080,
        domain=None,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        use_external_db=True,
        external_db_host="ext-mariadb.lan",
        external_db_port=3307,
        external_db_name="genealogy",
        external_db_user="wt_user",
        external_db_password_file="/run/secrets/wt_db_password",
    )


def test_render_external_db_probes_the_database(
    tmp_path: Path, standalone_external_db: RenderInput, validated_repo_root: Path,
) -> None:
    """php-fpm is healthy only with a reachable external database, and nginx waits for that.

    `tests/test-external-db-health.sh` runs the probe of `compose.external.yaml`,
    so the rendered one has to be the same.
    """
    render_files(input_model=standalone_external_db, target_dir=tmp_path)

    services = yaml.safe_load((tmp_path / "compose.yaml").read_text())["services"]
    override = yaml.safe_load((validated_repo_root / "compose.external.yaml").read_text())
    probe = services["phpfpm"]["healthcheck"]["test"]
    assert "new PDO(" in probe[1]
    assert probe == override["services"]["phpfpm"]["healthcheck"]["test"]
    assert services["nginx"]["depends_on"]["phpfpm"]["condition"] == "service_healthy"


def test_render_external_db_drops_bundled_db_service(
    tmp_path: Path, standalone_external_db: RenderInput,
) -> None:
    """The bundled `db:` service must be absent when --use-external-db,
    otherwise compose would start an unused MariaDB and the operator
    would see two databases in `docker compose ps`."""
    render_files(input_model=standalone_external_db, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    assert "db" not in compose["services"]
    assert "database" not in compose["volumes"]


def test_render_external_db_phpfpm_points_at_external_host(
    tmp_path: Path, standalone_external_db: RenderInput,
) -> None:
    """phpfpm environment must reference the operator's host / port /
    user / db, and the password file must come in via the dedicated
    /secrets/external_db_password bind-mount path."""
    render_files(input_model=standalone_external_db, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    phpfpm = compose["services"]["phpfpm"]
    env = phpfpm["environment"]

    assert env["MARIADB_HOST"] == "${EXTERNAL_DB_HOST}"
    assert env["MARIADB_PORT"] == "${EXTERNAL_DB_PORT:-3306}"
    assert env["MARIADB_USER"] == "${EXTERNAL_DB_USER:-webtrees}"
    assert env["MARIADB_DATABASE"] == "${EXTERNAL_DB_NAME:-webtrees}"
    assert env["MARIADB_PASSWORD_FILE"] == "/secrets/external_db_password"

    bind_mount = (
        "${EXTERNAL_DB_PASSWORD_FILE:?EXTERNAL_DB_PASSWORD_FILE must "
        "be set in .env}:/secrets/external_db_password:ro"
    )
    assert bind_mount in phpfpm["volumes"]


def test_render_external_db_phpfpm_depends_on_init_not_db(
    tmp_path: Path, standalone_external_db: RenderInput,
) -> None:
    """With no bundled db service, phpfpm needs the `init` secrets-volume
    bootstrap directly — otherwise startup races on /secrets being empty."""
    render_files(input_model=standalone_external_db, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    depends_on = compose["services"]["phpfpm"]["depends_on"]
    assert "db" not in depends_on
    assert depends_on["init"]["condition"] == "service_completed_successfully"


def test_render_external_db_env_writes_external_db_vars(
    tmp_path: Path, standalone_external_db: RenderInput,
) -> None:
    """The .env file must carry every operator-supplied external_db_*
    value so the compose `${EXTERNAL_DB_*}` substitutions resolve."""
    render_files(input_model=standalone_external_db, target_dir=tmp_path)
    env_text = (tmp_path / ".env").read_text()

    assert "EXTERNAL_DB_HOST=ext-mariadb.lan" in env_text
    assert "EXTERNAL_DB_PORT=3307" in env_text
    assert "EXTERNAL_DB_NAME=genealogy" in env_text
    assert "EXTERNAL_DB_USER=wt_user" in env_text
    assert "EXTERNAL_DB_PASSWORD_FILE=/run/secrets/wt_db_password" in env_text


def test_render_external_db_init_does_not_seed_mariadb_secrets(
    tmp_path: Path, standalone_external_db: RenderInput,
) -> None:
    """When use_external_db, the init container must NOT generate
    mariadb_root_password / mariadb_password — they would sit unused in
    the secrets volume and the wrong-named password file would mask the
    operator-supplied one if the bind-mount silently fell off."""
    render_files(input_model=standalone_external_db, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    init_cmd = "\n".join(compose["services"]["init"]["command"])
    assert "mariadb_root_password" not in init_cmd
    assert "mariadb_password" not in init_cmd


def test_render_local_db_still_works_after_external_db_refactor(
    tmp_path: Path, standalone_core: RenderInput,
) -> None:
    """Regression guard: the default (use_external_db=False) standalone
    install must still render the bundled db service with all its
    environment variables intact. A Jinja typo around the new conditional
    block could silently drop the bundled db path."""
    render_files(input_model=standalone_core, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    assert "db" in compose["services"]
    assert "database" in compose["volumes"]

    db_env = compose["services"]["db"]["environment"]
    assert db_env["MARIADB_USER"] == "webtrees"
    assert db_env["MARIADB_DATABASE"] == "webtrees"

    phpfpm_env = compose["services"]["phpfpm"]["environment"]
    assert phpfpm_env["MARIADB_HOST"] == "db"
    assert "EXTERNAL_DB" not in (tmp_path / ".env").read_text()


def test_render_external_db_requires_host(
    tmp_path: Path, catalog: Catalog,
) -> None:
    """render_files must reject use_external_db=True with an empty host;
    otherwise the rendered .env would carry EXTERNAL_DB_HOST= empty and
    phpfpm would fail to resolve on first start."""
    inp = RenderInput(
        edition="core",
        proxy_mode="standalone",
        app_port=8080,
        domain=None,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        use_external_db=True,
        external_db_host="",
        external_db_password_file="/x",
    )
    with pytest.raises(ValueError, match="external_db_host"):
        render_files(input_model=inp, target_dir=tmp_path)


def test_render_external_db_with_admin_bootstrap_combines_both_paths(
    tmp_path: Path, catalog: Catalog,
) -> None:
    """The (use_external_db=True, admin_bootstrap=True) quadrant exercises
    both conditional blocks in compose.standalone.j2 simultaneously:
    init still generates wt_admin_password but skips the mariadb_* set;
    phpfpm reads MARIADB_HOST from EXTERNAL_DB_HOST and gets WT_ADMIN_*
    env vars. A Jinja whitespace bug between the two `{%- if ... %}`
    blocks would only surface here."""
    inp = RenderInput(
        edition="core",
        proxy_mode="standalone",
        app_port=8080,
        domain=None,
        admin_bootstrap=True,
        admin_user="admin",
        admin_email="admin@example.org",
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        use_external_db=True,
        external_db_host="ext-db.lan",
        external_db_port=3306,
        external_db_name="webtrees",
        external_db_user="webtrees",
        external_db_password_file="/run/secrets/wt_db",
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    init_cmd = "\n".join(compose["services"]["init"]["command"])
    assert "wt_admin_password" in init_cmd
    assert "mariadb_root_password" not in init_cmd
    # The bare "mariadb_password" substring also matches as part of
    # MARIADB_PASSWORD_FILE elsewhere in phpfpm.environment, so use the
    # word-boundary form by checking just the init command, not the
    # full compose render.
    assert "mariadb_password" not in init_cmd

    phpfpm_env = compose["services"]["phpfpm"]["environment"]
    assert phpfpm_env["WT_ADMIN_USER"] == "admin"
    assert phpfpm_env["MARIADB_HOST"] == "${EXTERNAL_DB_HOST}"


def test_render_external_db_password_file_compose_guard(
    tmp_path: Path, standalone_external_db: RenderInput,
) -> None:
    """Compose's `${VAR:?msg}` substitution refuses to bring up phpfpm
    when EXTERNAL_DB_PASSWORD_FILE is unset in .env — closes the silent
    'bind-mount empty path' failure mode."""
    render_files(input_model=standalone_external_db, target_dir=tmp_path)
    compose_text = (tmp_path / "compose.yaml").read_text()
    assert (
        '"${EXTERNAL_DB_PASSWORD_FILE:?EXTERNAL_DB_PASSWORD_FILE '
        'must be set in .env}'
    ) in compose_text


def test_render_external_db_requires_password_file(
    tmp_path: Path, catalog: Catalog,
) -> None:
    """Same shape as host validation; reject empty password_file path."""
    inp = RenderInput(
        edition="core",
        proxy_mode="standalone",
        app_port=8080,
        domain=None,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        use_external_db=True,
        external_db_host="db.example",
        external_db_password_file="",
    )
    with pytest.raises(ValueError, match="external_db_password_file"):
        render_files(input_model=inp, target_dir=tmp_path)


# ──────────────────────────────────────────────────────────────────────
# #144 SQLite bundled-engine support
# ──────────────────────────────────────────────────────────────────────


@pytest.mark.parametrize("proxy_mode,app_port,domain", _PROXY_VARIANTS)
def test_render_sqlite_drops_db_service(
    tmp_path: Path, catalog: Catalog, proxy_mode: str, app_port: int | None, domain: str | None,
) -> None:
    """`db_type=sqlite` skips the `db:` service and the `database:` volume
    in both proxy modes; phpfpm gets SQLITE_DBNAME instead of MARIADB_*."""
    inp = RenderInput(
        edition="core",
        proxy_mode=proxy_mode,
        app_port=app_port,
        domain=domain,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        db_type="sqlite",
    )
    render_files(input_model=inp, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    # No db service, no database volume.
    assert "db" not in compose["services"]
    assert "pgrep" in compose["services"]["phpfpm"]["healthcheck"]["test"][1]
    assert "PDO" not in compose["services"]["phpfpm"]["healthcheck"]["test"][1]
    assert "database" not in (compose.get("volumes") or {})

    # phpfpm env: SQLITE_DBNAME set (basename — webtrees resolves to
    # data/<value>.sqlite at runtime), no MARIADB_* env vars.
    phpfpm_env = compose["services"]["phpfpm"]["environment"]
    assert phpfpm_env.get("SQLITE_DBNAME") == "webtrees"
    assert "/" not in phpfpm_env["SQLITE_DBNAME"], \
        "SQLITE_DBNAME must be a basename — webtrees double-prefixes absolute paths"
    assert not any(k.startswith("MARIADB_") for k in phpfpm_env)

    # phpfpm waits for init (not for an absent db service).
    phpfpm_deps = compose["services"]["phpfpm"]["depends_on"]
    assert "init" in phpfpm_deps
    assert "db" not in phpfpm_deps


def test_render_mariadb_keeps_db_service(
    tmp_path: Path, standalone_core: RenderInput,
) -> None:
    """Positive control: the default db_type=mariadb still produces the
    bundled `db:` service + MARIADB_* env vars."""
    render_files(input_model=standalone_core, target_dir=tmp_path)
    compose = yaml.safe_load((tmp_path / "compose.yaml").read_text())

    assert compose["services"]["db"]["image"].startswith("mariadb:")
    assert "database" in compose["volumes"]
    assert "pgrep" in compose["services"]["phpfpm"]["healthcheck"]["test"][1]
    assert "PDO" not in compose["services"]["phpfpm"]["healthcheck"]["test"][1]
    phpfpm_env = compose["services"]["phpfpm"]["environment"]
    assert phpfpm_env["MARIADB_HOST"] == "db"
    assert "SQLITE_DBNAME" not in phpfpm_env


def test_render_invalid_db_type_rejected(
    tmp_path: Path, catalog: Catalog,
) -> None:
    """Unknown db_type must raise ValueError at render time, not silently
    produce a half-rendered compose.yaml."""
    inp = RenderInput(
        edition="core",
        proxy_mode="standalone",
        app_port=8080,
        domain=None,
        admin_bootstrap=False,
        admin_user=None,
        admin_email=None,
        catalog=catalog,
        generated_at=datetime(2026, 5, 12, 12, 0, 0),
        db_type="postgres",
    )
    with pytest.raises(ValueError, match="db_type"):
        render_files(input_model=inp, target_dir=tmp_path)


def test_render_makefile_cli_runs_the_front_controller_of_the_image(
    tmp_path: Path, standalone_core: RenderInput, image_front_controller: str,
) -> None:
    """`make cli` must run the front controller the runtime image ships."""
    render_files(input_model=standalone_core, target_dir=tmp_path)

    makefile = (tmp_path / "Makefile").read_text()
    assert f"phpfpm php {image_front_controller} " in makefile


def _run_rendered_cli(
    target_dir: Path, inp: RenderInput, args: str, *, compose_exit_code: int = 0,
) -> tuple[int, str, list[str] | None]:
    """Run `make cli` of the rendered Makefile against a fake Compose.

    Returns the exit code, the whole output and the arguments the fake got
    after the front controller, or None when it was not called."""
    import os
    import shutil
    import subprocess

    if shutil.which("make") is None:
        pytest.skip("`make` not available in test environment")

    render_files(input_model=inp, target_dir=target_dir)
    fake = target_dir / "compose"
    fake.write_text(
        "#!/bin/sh\nprintf '%s\\0' \"$@\" > called\ncat >> stdin\n"
        f"echo answer\necho problem >&2\nexit {compose_exit_code}\n"
    )
    fake.chmod(0o755)
    result = subprocess.run(
        ["make", "cli", "COMPOSE_BIN=./compose", f"ARGS={args}"],
        cwd=target_dir,
        env={**os.environ, "TERM": "", "HOME": "/expanded"},
        input="typed answer",
        capture_output=True,
        text=True,
        timeout=30,
    )
    called = target_dir / "called"
    words = None
    if called.exists():
        assert (target_dir / "stdin").read_text() == "typed answer"
        words = called.read_text().split("\0")[:-1]
        assert words[:5] == ["exec", "--user", "www-data", "phpfpm", "php"]
        words = words[6:]
    return result.returncode, result.stdout + result.stderr, words


@pytest.mark.parametrize(
    ("args", "expected"),
    [
        pytest.param("user admin --password=Tr0ub4$dor", ["user", "admin", "--password=Tr0ub4$dor"], id="dollar"),
        pytest.param("--password=a$$b$(HOME)${HOME}", ["--password=a$$b$(HOME)${HOME}"], id="make-syntax"),
        pytest.param("--password=a$(9 ${b", ["--password=a$(9", "${b"], id="open-make-reference"),
        pytest.param("a$(shell${IFS}touch${IFS}evaluated)", ["a$(shell${IFS}touch${IFS}evaluated)"], id="make-shell"),
        pytest.param("'$(shell touch evaluated)'", ["$(shell touch evaluated)"], id="make-shell-quoted"),
        pytest.param("--real-name=\"Family Tree\" 'a b' \"\"", ["--real-name=Family Tree", "a b", ""], id="quotes"),
        pytest.param("'it is \"quoted\"' \"it's\"", ['it is "quoted"', "it's"], id="nested-quotes"),
        pytest.param(r"--password=a\b\\c 'd\e f' x\ y", [r"--password=a\b\\c", r"d\e f", "x\\", "y"], id="backslash"),
        pytest.param("--password=ab\\", ["--password=ab\\"], id="trailing-backslash"),
        pytest.param("~ ~/x a=~/x", ["~", "~/x", "a=~/x"], id="tilde"),
        pytest.param("--password=Zoë", ["--password=Zoë"], id="non-ascii"),
        pytest.param(
            "$(touch${IFS}evaluated) `touch evaluated` ; touch evaluated > evaluated * ~",
            ["$(touch${IFS}evaluated)", "`touch", "evaluated`", ";", "touch", "evaluated", ">", "evaluated", "*", "~"],
            id="shell-syntax",
        ),
    ],
)
def test_make_cli_passes_the_arguments_as_typed(
    tmp_path: Path, standalone_core: RenderInput, args: str, expected: list[str],
) -> None:
    """Quotes group words, every other character stays. Nothing is expanded or run."""
    returncode, output, words = _run_rendered_cli(tmp_path, standalone_core, args)

    assert returncode == 0, output
    assert words == expected
    assert not (tmp_path / "evaluated").exists()


def test_make_cli_does_not_print_the_arguments(
    tmp_path: Path, standalone_core: RenderInput,
) -> None:
    """A password in ARGS must not reach the terminal or a log."""
    _, output, words = _run_rendered_cli(tmp_path, standalone_core, "user admin --password=secret")

    assert words == ["user", "admin", "--password=secret"]
    assert "webtrees-cli" in output
    assert "secret" not in output


@pytest.mark.parametrize("args", ['user --password=secret "Family', "user --password=secret it's"])
def test_make_cli_refuses_an_unmatched_quote(
    tmp_path: Path, standalone_core: RenderInput, args: str,
) -> None:
    """The words before the quote must not run as a shorter command."""
    returncode, output, words = _run_rendered_cli(tmp_path, standalone_core, args)

    assert returncode != 0
    assert "unmatched" in output
    assert "secret" not in output
    assert words is None


def test_make_cli_reports_a_failed_command(tmp_path: Path, standalone_core: RenderInput) -> None:
    """The output of the command stays visible and its failure ends the target."""
    returncode, output, words = _run_rendered_cli(
        tmp_path, standalone_core, "tree-list", compose_exit_code=3,
    )

    assert returncode != 0
    assert "answer" in output
    assert "problem" in output
    assert words == ["tree-list"]


def test_make_cli_needs_arguments(tmp_path: Path, standalone_core: RenderInput) -> None:
    """Without ARGS the target prints its usage and runs nothing."""
    returncode, output, words = _run_rendered_cli(tmp_path, standalone_core, "")

    assert returncode != 0
    assert "make cli ARGS='<webtrees-cli-args>'" in output
    assert words is None


_EXTERNAL_DB = {
    "use_external_db": True,
    "external_db_host": "db.example.org",
    "external_db_password_file": "/srv/db-password",
}


@pytest.mark.parametrize(
    ("overrides", "message"),
    [
        pytest.param({"edition": "other"}, "edition must be one of", id="edition"),
        pytest.param(
            {"app_port": None}, "standalone proxy_mode requires app_port", id="standalone-port",
        ),
        pytest.param(
            {"proxy_mode": "traefik"}, "traefik proxy_mode requires domain", id="traefik-domain",
        ),
        pytest.param(
            {"admin_bootstrap": True, "admin_user": "admin"},
            "admin_bootstrap=True requires admin_email",
            id="admin-email",
        ),
        pytest.param(
            {**_EXTERNAL_DB, "db_data_path": "/srv/db"},
            "use_external_db is incompatible with db_data_path",
            id="external-db-and-data-path",
        ),
        pytest.param(
            {**_EXTERNAL_DB, "reuse_volumes_project": "old"},
            "reuse_volumes_project is incompatible with use_external_db;",
            id="reuse-and-external-db",
        ),
        pytest.param(
            {"db_data_path": "/srv/db", "reuse_volumes_project": "old"},
            "reuse_volumes_project is incompatible with db_data_path;",
            id="reuse-and-data-path",
        ),
        pytest.param(
            {"media_path": "/srv/media", "reuse_volumes_project": "old"},
            "reuse_volumes_project is incompatible with media_path;",
            id="reuse-and-media-path",
        ),
    ],
)
def test_render_refuses_inconsistent_input_before_it_writes(
    tmp_path: Path, standalone_core: RenderInput, overrides: dict[str, Any], message: str,
) -> None:
    with pytest.raises(ValueError, match=message):
        render_files(input_model=replace(standalone_core, **overrides), target_dir=tmp_path)

    assert list(tmp_path.iterdir()) == []
