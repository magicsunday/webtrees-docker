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
| Stacks | multi-stage `Dockerfile` (PHP-FPM + nginx), `install` for a new installation, `webtrees` for start, stop, logs, backup, restore and update of an installation, Python bump tools with their tests |
| Distribution | Container images on `ghcr.io/magicsunday/webtrees-{php,php-full,nginx}` and `ghcr.io/magicsunday/webtrees-docker-module-base`; matrix lives in `dev/versions.json` |
| Entry point for end-users | `curl … /install \| bash` |

## Repo layout

| Path | Purpose |
|---|---|
| `Dockerfile` | Multi-stage build for `php` / `php-full` / `nginx` / `module-base` (stages: `php-extension-installer`, `stack-files`, `php-source`, `php-release`, `webtrees-build`, `webtrees-build-full`, `php-base`, `php-build`, `php-build-full`, `node-source`, `build-box`, `module-base`, `nginx-build`). `module-base` is the tooling image for the Make targets of the webtrees modules (Node, gettext, make, git, Composer, PHP CLI), it carries no webtrees |
| `rootfs/` | Files baked into the runtime images at build time |
| `compose.yaml` + `compose.*.yaml` | Base + overlays. `install` picks the ones that fit the settings, `make install` those of the development setup |
| `setup/` | Composer manifests (version-scoped `composer-core-<major.minor>.json` / `composer-full-<major.minor>.json`, selected by `WEBTREES_VERSION`), patch files, `stage-dist.sh` (builds the code tree of the image) and `setup.php` (sets webtrees up at the start) |
| `dev/versions.json` | PHP × webtrees matrix the build workflow expands |
| `dev/php-versions.json` | Single source of truth for supported PHP minors; `.supported` is enforced against `versions.json` rows by `ci-php-versions-lockstep` |
| `dev/nginx-version.json` | Canonical nginx pin (`nginx_base`, `config_revision`, `tag`), enforced across its mirror sites by `tests/python/test_nginx_tag_lockstep.py` |
| `renovate.json` | Renovate config: extends the shared preset of the account and enables only the managers for GitHub Actions and npm. Image tags and digest pins move through the check workflows, the bump scripts or by hand, and the Python tool pins are bounded by hand, see `docs/maintenance.md` |
| `.github/workflows/build.yml` | Image build + smoke matrix (manual / tag-triggered) |
| `.github/workflows/check-versions.yml` | Daily cron polling upstream webtrees releases. For a new release it changes the files that the lockstep checks tie to it on a branch, builds and publishes the images from there and then opens a PR with auto-merge |
| `.github/workflows/check-php.yml` | Daily cron polling Docker Hub for new PHP minors and for changed digests of the pinned PHP and nginx images (builds and publishes the images of a moved digest from a branch and then opens a PR that updates the lock file of each moved digest, `dev/php_digests.lock` or `dev/nginx_digests.lock`) |
| `.github/workflows/check-nginx.yml` | Daily cron polling Docker Hub for new nginx minors |
| `.github/workflows/check-mariadb.yml` | Daily cron polling Docker Hub for new MariaDB 11.x minors |
| `docs/developing.md` | Module-maintainer guide |
| `docs/customizing.md` | Self-hoster customising + backup |
| `docs/env-vars.md` | Settings of an installation (name, default, purpose) |
| `docs/portainer.md` | Portainer stack from this Git repository |
| `docs/maintenance.md` | Operator procedures for image and tool bumps (nginx / MariaDB / PHP / extension installer / Node). Pairs with `make bump-{nginx,mariadb}` |

## Build & test

| Command | Effect |
|---|---|
| `make ci-pytest` | Run the Python tests of `tests/python` in a throwaway container |
| `gh workflow run build.yml --ref main` | Trigger full image-matrix + smoke build on CI |
| `gh workflow run check-versions.yml --ref main` | Run the upstream-release poller |
| `gh workflow run check-{php,nginx,mariadb}.yml --ref main` | Run a base-image-drift poller on demand |
| `docker run --rm -v $(pwd):/repo -w /repo rhysd/actionlint:latest <workflow>` | Lint a workflow file |

Multi-platform image builds (linux/amd64 + linux/arm64) are slow under
qemu emulation; rely on CI for the full matrix.

## Working with the installer

| Task | Path |
|---|---|
| Change the installation | `install` + `tests/test-install.sh` (`make ci-install`) |
| Change start, stop, logs, backup, restore or update | `webtrees` + `tests/test-webtrees-script.sh` (`make ci-webtrees-script`) |

## Working with the development setup

| Task | Path |
|---|---|
| Change what `make install` writes into `.env` | `scripts/dev/write-env.sh` + `tests/test-dev-env.sh` (`make ci-install`) |
| Change the other steps of `make install` | `Make/application.mk`, `scripts/dev/check-project.sh` |
| Update the version matrix | `dev/versions.json` |
| Use the Playwright MCP server of `.mcp.json` | start the browser of the development setup with `make browser` first |

## Recent traps to avoid

- **composer:2 image PHP version drifts** — the `Dockerfile` sets
  `platform.php` before `composer install`, otherwise the
  `vendor/composer/platform_check.php` refuses to load on the runtime PHP.
  The value is the full release of the runtime image, which the stage
  `php-release` reads. With `<minor>.0` Composer silently skips every package
  release that needs a later patch release of PHP.
- **buildkit ≥0.18 mounts `/etc/hosts` read-only inside `RUN`** — use the
  `add-hosts:` input on `docker/build-push-action` instead of
  `echo … >> /etc/hosts`.
- **`actionlint` does not know all syntax the workflows use.** The messages for the self-repository references (`uses: $/…`) and for `queue` under `concurrency`, both valid on GitHub ([`queue` documentation](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)), are ignored in `.github/actionlint.yaml`. Remove an entry there once actionlint accepts the syntax.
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
