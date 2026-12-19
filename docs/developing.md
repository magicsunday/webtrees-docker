# webtrees-docker — Developer Guide

This guide is for maintainers of `webtrees-docker` itself: the wizard, the
Docker images, and the compose chain. Self-hosters should follow the
[README](../README.md) instead.

## Repo Layout

| Path | Purpose |
|---|---|
| `installer/` | Python wizard (Jinja templates + pytest suite) |
| `rootfs/` | Files baked into the images at build time (nginx config, entrypoint scripts) |
| `app/` | Bind-mounted webtrees source for `--mode dev` |
| `setup/` | Composer manifests for the `core` and `full` editions plus webtrees patches |
| `scripts/` | Buildbox helper scripts invoked by the make targets |
| `Dockerfile` | Multi-stage build (webtrees-build, webtrees-build-full, php-base, php-build, php-build-full, build-box, nginx-build); the wizard image is built separately from `installer/Dockerfile` |
| `compose.yaml` | Base service definitions (db, phpfpm, nginx) |
| `compose.*.yaml` | Overlays merged into the chain via `COMPOSE_FILE` (publish, traefik, development, pma, modules, external) |
| `Make/*.mk` | Make targets grouped by topic (application, build, docker, test, helpers) |
| `dev/versions.json` | Manifest of supported webtrees + PHP version pairs driving CI |
| `.github/workflows/` | `build.yml` (image build + smoke matrix) and `check-versions.yml` |
| `tests/` | Host-side entrypoint tests (`tests/test-entrypoint.sh`) |

## Setup

### Host prerequisites

The local toolchain leans on docker for everything language-specific
(PHP, Python, linters all live in ephemeral containers) but a handful
of `make` targets drive those containers with host-side coreutils:

| Tool | Used by |
|---|---|
| `docker` | Every CI target and the dev stack itself. |
| `bash`, `git` | `ci-shellcheck`, `ci-alpine-lockstep`, `ci-lockstep-tests`, the bundled scripts under `tests/` and `scripts/`. |
| `cat`, `grep`, `sed`, `find`, `xargs`, `sort`, `comm`, `head`, `tail`, `wc`, `tr`, `printf`, `cp`, `mkdir`, `mktemp`, `column` | GNU coreutils as shipped on Linux/macOS/WSL — driven by the same Make recipes, `make help`'s own pipeline, and the bundled shell scripts. |
| `awk` | The lockstep checkers that parse workflow / markdown structure (`ci-notify-needs-lockstep`, `ci-cron-poll-perms-lockstep`, and others). POSIX awk; gawk / mawk both work. |
| `gh` (optional) | Auto-detected by the root Makefile to set `COMPOSER_AUTH`; without it, composer's anonymous rate limit applies. |
| `jq` (optional) | Not required — every recipe runs it in a `ghcr.io/jqlang/jq:latest` container. Handy on the host for inspecting `dev/versions.json` by hand. |

`make ci-test` opens with a `ci-prereqs` step that scans for every
mandatory tool above and fails fast with an install hint if anything
is missing — run it once after cloning to confirm the host is
sufficiently equipped.

### Bootstrap

Clone the repo and run the wizard in dev mode through the bundled
launcher — it injects `--local-user-id $(id -u)` / `--local-user-name
$(id -un)` so the rendered `.env` carries the host UID (the wizard runs
as root inside its container and cannot detect it otherwise):

```bash
git clone https://github.com/magicsunday/webtrees-docker.git
cd webtrees-docker
./install --mode dev
```

The wizard writes `.env` with the dev compose chain — `compose.yaml +
compose.pma.yaml + compose.development.yaml`, plus
`compose.publish.yaml` in standalone proxy mode — and bind-mounts
`./app` into phpfpm. Bring the stack up with `make up`; webtrees lives
at `http://localhost:50010`, phpMyAdmin at `http://localhost:50011`.

Hostname customisation: pass `--dev-domain webtrees.local` (or any
Traefik-resolvable host) to land the stack on that domain instead of
`localhost:50010`. The wizard wires it through to `compose.traefik.yaml`
and stores it in `.env` as `DEV_DOMAIN`. Re-run the install flow at
any point with the same value to roll the change without touching the
DB.

Use `./switch standalone` to flip back to the self-host stack for
browser testing without losing your dev DB creds.

### Iterating on entrypoint or nginx config

The compose dev overlay bind-mounts `rootfs/etc/nginx/` and
`rootfs/docker-entrypoint.sh` from the source tree, so edits land live:

```bash
# nginx config tweak
docker compose restart nginx

# entrypoint script change
docker compose down phpfpm && docker compose up -d phpfpm
```

PHP application code under `app/` is live by default — restart phpfpm
only when composer autoloader caches need refreshing
(`docker compose restart phpfpm`). Frontend assets compile via the
buildbox; see `make help` for the asset targets in the corresponding
module's working tree.

## Wizard Development

The Python wizard lives in `installer/` and has its own pytest suite
(113 tests covering rendering, prompts, prerequisites, port probing,
secrets, demo-tree generation, dev flow).

```bash
cd installer
pip install -e .[test]
pytest -q
```

Build the wizard image locally:

```bash
docker build -f installer/Dockerfile -t webtrees-installer:dev .
```

Render-only smoke against a throwaway workdir:

```bash
mkdir -p /tmp/wizard-smoke
docker run --rm \
  -v /tmp/wizard-smoke:/work \
  webtrees-installer:dev \
  --non-interactive --no-up --no-admin \
  --edition full --proxy standalone --port 28080
ls /tmp/wizard-smoke
```

## Image Builds

CI publishes these image families on `ghcr.io/magicsunday/`:
`webtrees-php`, `webtrees-php-full`, `webtrees-nginx`, `webtrees-installer`, and
`webtrees-docker-module-base`, the tooling image for the Make targets of the modules
(tags `node<N>-php<X.Y>` and `node<N>`). It writes into the bind-mounted
module checkout, so run it as the calling user
(`docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$PWD":/app <image> make lang COMPOSE_RUN=`),
because a run as root leaves root-owned files behind. The empty `COMPOSE_RUN`
makes the recipes call the tools of the image directly, since the image
contains no Docker. The npm targets that install or build use the separate
variable `COMPOSE_RUN_USER`, which has to be passed empty as well. A recipe that
starts with `set -e` and calls `apk add` aborts as the calling user, because
`apk add` needs root, so such a recipe has to tolerate that call first. The build is
triggered either manually or by a tag push:

```bash
gh workflow run build.yml --ref main
# or
git tag v1.2.3 && git push origin v1.2.3
```

`dev/versions.json` is the manifest. The matrix expands to every entry
× `{php, php-full}` plus a single `nginx` and `installer` build. The
`module-base` image is built independently of that manifest, with the Node
major from the `Dockerfile` and the newest PHP minor from
`dev/php-versions.json`. A follow-up smoke job spins each
`{core, full, demo}` edition up against the freshly built images.

## Common Make Targets

Stack lifecycle:

| Target | Action |
|---|---|
| `make up` | Bring the compose chain up (`docker compose up -d`). |
| `make down` | Stop and remove containers; named volumes (database, media, app) survive. |
| `make down-volumes` | Stop containers AND remove named volumes — wipes the database. Irreversible. |
| `make restart` | Restart all services. |
| `make status` | `docker compose ps`. |
| `make logs` | Tail container logs. |
| `make config` | Print the merged compose configuration. |

Buildbox + application:

| Target | Action |
|---|---|
| `make bash` | Shell into the buildbox as the configured user. |
| `make bash-root` | Same, but as root. |
| `make build` | Rebuild the local images (dev mode only). |
| `make install` | Run the application install scripts inside the buildbox. |
| `make composer-install` | Composer install with the locked versions. |
| `make composer-update` | Composer update against `app/composer.json`. |
| `make update-languages` | Resync the webtrees language files. |
| `make apply-config` | Re-apply the webtrees configuration to an existing install. |
| `make cache-clear` | Clear the webtrees cache directory. |
| `make test` | Run the entrypoint state-machine tests on the host. |
| `make ci-test` | Run the checks of the `ci-test` workflow locally. Run it green before every commit. |

Run `make help` for the full list.

### `make ci-test`

`make ci-test` is the local way to run the checks that the `ci-test`
workflow (`.github/workflows/ci-test.yml`) runs. That workflow runs the same
target and also calls the shared copy-paste detection. Run it green before a
commit.

The security workflow (`.github/workflows/security.yml`) has a yamllint job,
which lints the `.github/` directory, the compose files at the repository root
and the portainer compose template through its `paths` input. No `make` target
runs that lint.

Its `composer-audit` job audits the Composer manifests of `setup/`. The build
copies one of them to `composer.json`, so the repository root has none, and the
job calls the shared audit once per file through a matrix. A manifest added to
`setup/` needs a matrix entry, which `make ci-pytest` enforces through
`installer/tests/test_composer_audit_lockstep.py`. The advisories that the
pinned webtrees releases carry are ignored by id with a reason in each manifest
under `config.policy.advisories.ignore-id`, so the job fails when a new advisory
appears. The build copies the manifest, so it carries the same ignore entries.

Today's bundle:

- `make ci-pytest` — installer Python test suite (137+ cases).
- `make ci-cpd` runs copy-paste detection on the Python sources with the
  jscpd version pinned in `package.json` and locked in `package-lock.json`.
  CI also runs it as its own `cpd` job through the shared workflow of the
  account's `.github` repository. A scan that analyzes no files fails.
- `make ci-hadolint` lints `Dockerfile` and `installer/Dockerfile` at the
  `warning` failure threshold, so a warning or an error fails the target.
- `make ci-*-lockstep` — drift checks across canonical pin sources
  (image pins, port defaults, JSON catalog ↔ `.env.dist`, nginx tag
  derivation, etc.). See `dev/README.md` for the invariant table and
  `scripts/lockstep/` for the individual checks.
- `make ci-lockstep-tests` — failure-path tests that inject each
  invariant violation into a throwaway worktree and assert the
  matching lockstep check fails loud.
- `make ci-entrypoint` — entrypoint state-machine integration tests
  against the canonical published php image (tag resolved from
  `dev/versions.json`).

Every check of the aggregate has its own sub-target for fast iteration.
Add new checks of the `ci-test` workflow to this aggregate (not as a
separate workflow).

## Module Developer Workflow

To hack on a webtrees module against this stack, clone the module
alongside `webtrees-docker` and either install it via composer from a
local path repository or drop it into `./modules/` and add
`compose.modules.yaml` to the `COMPOSE_FILE` chain in `.env`. Edits on
the host are picked up live thanks to the `./app` bind-mount; restart
phpfpm after composer changes:

```bash
docker compose restart phpfpm nginx
```

Modules that ship shared PHP via `magicsunday/webtrees-module-base` use
their own `make link-base` target (defined in the module repo) to swap
the vendored copy for a sibling working tree. That workflow is
documented in the respective module repository.

### When Composer blocks a dependency pinned by webtrees

A module can otherwise be compatible with webtrees and still fail to
install: the installed webtrees version can pin a dependency that
Composer's advisory policy rejects. For example, webtrees 2.2.6 pins
Symfony components to 7.4.8; see [issue #200][composer-advisories].

Check the installed webtrees release and the package named in Composer's
error before retrying. If webtrees pins the blocked version, a wider
module constraint or `--with-all-dependencies` cannot replace that exact
pin. Keep advisory blocking enabled and do not add a blanket exception.
Use a release with compatible dependency pins once available, and test
the install against that exact image on a separate stack before changing
your production installation. If no such release is available, postpone
that Composer install rather than forcing dependency resolution.

[composer-advisories]: https://github.com/magicsunday/webtrees-docker/issues/200

## Where to Make Changes

Specifications live under `docs/superpowers/specs/`, executable plans
under `docs/superpowers/plans/`. Update both when the contract or the
work order shifts. Memory files under `~/.claude/projects/.../memory/`
hold long-lived conventions and gotchas; promote anything broadly
applicable there once it has stuck.

## License

MIT — see [LICENSE](../LICENSE).
