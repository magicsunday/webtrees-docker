<!-- GENERATED:agent-rules -->
# AGENTS.md

This file orients AI coding agents working on `webtrees-docker`. Humans should
read [`README.md`](README.md) (self-hosters) or [`docs/developing.md`](docs/developing.md)
(maintainers) instead. Project standards (design-principle order, repo
conventions, audit-loop discipline) live in
[`CONTRIBUTING.md`](CONTRIBUTING.md) and apply to humans and agents alike.

## Project

| | |
|---|---|
| Purpose | Docker images + installer for self-hosting [webtrees](https://www.webtrees.net/) |
| Stacks | Python wizard of the development setup (`installer/`, ≥3.12), multi-stage `Dockerfile` (PHP-FPM + nginx), `install` for a new installation, `upgrade`, which refuses an installation of the former layout, `webtrees` for backup, restore and update of an installation |
| Distribution | Container images on `ghcr.io/magicsunday/webtrees-{php,php-full,nginx,installer}` and `ghcr.io/magicsunday/webtrees-docker-module-base`; matrix lives in `dev/versions.json` |
| Entry point for end-users | `curl … /install \| bash` |

## Repo layout

| Path | Purpose |
|---|---|
| `installer/webtrees_installer/` | Python wizard package: CLI, flow orchestrators, render, prompts |
| `installer/webtrees_installer/templates/*.j2` | Jinja2 sources for the rendered `compose.yaml` / `.env` |
| `installer/tests/` | pytest suite |
| `installer/Dockerfile` | Wizard image — separate build, shipped as `installer:<tag>` |
| `Dockerfile` | Multi-stage build for `php` / `php-full` / `nginx` / `module-base` (stages: `php-extension-installer`, `stack-files`, `php-source`, `php-release`, `webtrees-build`, `webtrees-build-full`, `php-base`, `php-build`, `php-build-full`, `node-source`, `build-box`, `module-base`, `nginx-build`). `module-base` is the tooling image for the Make targets of the webtrees modules (Node, gettext, make, git, Composer, PHP CLI), it carries no webtrees |
| `rootfs/` | Files baked into the runtime images at build time |
| `compose.yaml` + `compose.*.yaml` | Base + overlays. `install` picks the ones that fit the settings, the wizard those of the development setup |
| `setup/` | Composer manifests (version-scoped `composer-core-<major.minor>.json` / `composer-full-<major.minor>.json`, selected by `WEBTREES_VERSION`), patch files, `stage-dist.sh` (builds the code tree of the image) and `setup.php` (sets webtrees up at the start) |
| `dev/versions.json` | PHP × webtrees matrix the build workflow expands |
| `dev/php-versions.json` | Single source of truth for supported PHP minors; `.supported` is enforced against `versions.json` rows by `ci-php-versions-lockstep` |
| `dev/nginx-version.json` | Canonical nginx pin (`nginx_base`, `config_revision`, `tag`); enforced across 5 mirror sites by `installer/tests/test_nginx_tag_lockstep.py` |
| `renovate.json` | Renovate config: extends the shared preset of the account and enables only the managers for GitHub Actions and npm. Image tags and digest pins move through the check workflows, the bump scripts or by hand, and the Python tool pins are bounded by hand, see `docs/maintenance.md` |
| `.github/workflows/build.yml` | Image build + smoke matrix (manual / tag-triggered) |
| `.github/workflows/check-versions.yml` | Daily cron polling upstream webtrees releases. For a new release it changes the files that the lockstep checks tie to it on a branch, builds and publishes the images from there and then opens a PR with auto-merge |
| `.github/workflows/check-alpine.yml` | Daily cron polling Docker Hub for new Alpine minors |
| `.github/workflows/check-php.yml` | Daily cron polling Docker Hub for new PHP minors and for changed digests of the pinned PHP images (opens a PR that updates `dev/php_digests.lock`) |
| `.github/workflows/check-nginx.yml` | Daily cron polling Docker Hub for new nginx minors |
| `.github/workflows/check-mariadb.yml` | Daily cron polling Docker Hub for new MariaDB 11.x minors |
| `docs/developing.md` | Module-maintainer guide |
| `docs/customizing.md` | Self-hoster customising + backup |
| `docs/env-vars.md` | Env-var inventory + collision audit (every name → consumer + default) |
| `docs/portainer.md` | Portainer one-click stack walkthrough |
| `docs/maintenance.md` | Operator procedures for image and tool bumps (nginx / MariaDB / Alpine / PHP / extension installer / Node). Pairs with `make bump-{nginx,mariadb}` |
| `templates/portainer/` | Release-time pre-rendered `compose.yaml` + `.env.example` for Portainer's Web-URL import path |
| `scripts/render-portainer-templates.sh` | Maintainer helper that re-renders `templates/portainer/` from the installer's Jinja sources; invoke via `make portainer-templates` at release time |

## Build & test

| Command | Effect |
|---|---|
| `docker run --rm -v $(pwd)/installer:/work -w /work python:3.14-alpine sh -c "pip install -q -e .[test] && pytest -q"` | Run wizard tests in a throwaway Python container |
| `docker build -f installer/Dockerfile -t webtrees-installer:dev .` | Build wizard image locally |
| `gh workflow run build.yml --ref main` | Trigger full image-matrix + smoke build on CI |
| `gh workflow run check-versions.yml --ref main` | Run the upstream-release poller |
| `gh workflow run check-{alpine,php,nginx,mariadb}.yml --ref main` | Run a base-image-drift poller on demand |
| `docker run --rm -v $(pwd):/repo -w /repo rhysd/actionlint:latest <workflow>` | Lint a workflow file |

Multi-platform image builds (linux/amd64 + linux/arm64) are slow under
qemu emulation; rely on CI for the full matrix.

## Working with the installer

| Task | Path |
|---|---|
| Change the installation | `install` + `tests/test-install.sh` (`make ci-install`) |
| Change backup, restore or update | `webtrees` + `tests/test-webtrees-script.sh` (`make ci-webtrees-script`) |

## Working with the wizard

| Task | Path |
|---|---|
| Add a CLI flag | `installer/webtrees_installer/cli.py` + a test in `installer/tests/test_cli.py` |
| Change rendered compose / env | edit the Jinja template in `installer/webtrees_installer/templates/` + extend `installer/tests/test_render.py` |
| Touch the dev flow | `installer/webtrees_installer/dev_flow.py` + `installer/tests/test_dev_flow.py` |
| Touch the standalone flow | `installer/webtrees_installer/flow.py` (order of the steps), `_byod_validate.py` (checks of the options for the database, the bind paths and reused volumes), `_volumes.py` (Docker volumes) + `installer/tests/test_flow.py` |
| Update version matrix | `dev/versions.json` |

## Recent traps to avoid

- **Compose v2 `$var` interpolation in YAML command strings** — escape as
  `$$var` so the in-container shell sees a literal. See
  `installer/webtrees_installer/templates/compose.standalone.j2` init
  service.
- **composer:2 image PHP version drifts** — the `Dockerfile` sets
  `platform.php` before `composer install`, otherwise the
  `vendor/composer/platform_check.php` refuses to load on the runtime PHP.
  The value is the full release of the runtime image, which the stage
  `php-release` reads. With `<minor>.0` Composer silently skips every package
  release that needs a later patch release of PHP.
- **buildkit ≥0.18 mounts `/etc/hosts` read-only inside `RUN`** — use the
  `add-hosts:` input on `docker/build-push-action` instead of
  `echo … >> /etc/hosts`.
- **`actionlint` rejects `queue` under `concurrency` in `build.yml`.** The key is
  valid, see the
  [GitHub documentation](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency).
  Keep it and put `-ignore 'unexpected key "queue"'` before the workflow path of
  the lint command. Drop this entry once the command without the option no longer
  reports the key.
- **`grep -q` SIGPIPE inside a pipefail pipeline** — see the
  **Shell** convention block in
  [`CONTRIBUTING.md`](CONTRIBUTING.md).

## Out of scope for this file

Self-host install instructions → [`README.md`](README.md).
Module-developer onboarding → [`docs/developing.md`](docs/developing.md).
Customising / backup → [`docs/customizing.md`](docs/customizing.md).
Project standards (design-principle order, code conventions,
audit-loop discipline) → [`CONTRIBUTING.md`](CONTRIBUTING.md).
Architecture rationale lives with the maintainer's notes outside the repo;
ask the maintainer if you need it.
<!-- /GENERATED:agent-rules -->
