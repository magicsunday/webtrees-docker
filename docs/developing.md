# webtrees-docker — Developer Guide

This guide is for maintainers of `webtrees-docker` itself: the wizard, the
Docker images, and the compose chain. Self-hosters should follow the
[README](../README.md) instead.

## Repo Layout

| Path | Purpose |
|---|---|
| `install` | Installs webtrees for users |
| `webtrees` | Backup, restore and update of an installation |
| `installer/` | Python wizard of the development setup (Jinja templates + pytest suite) |
| `rootfs/` | Files baked into the images at build time (nginx config, entrypoint scripts) |
| `app/` | webtrees source of the development setup |
| `setup/` | Composer manifests for the `core` and `full` editions, webtrees patches, `stage-dist.sh` (code tree of the image) and `setup.php` (setup of webtrees at the start) |
| `scripts/` | Helper scripts of the make targets, those under `scripts/dev/` run on the host |
| `Dockerfile` | Multi-stage build of the runtime images, the buildbox and the module tooling image (`grep '^FROM' Dockerfile` lists the stages); the wizard image is built separately from `installer/Dockerfile` |
| `compose.yaml` | Base service definitions (db, phpfpm, nginx) |
| `compose.*.yaml` | Overlays merged into the chain via `COMPOSE_FILE` (publish, traefik, development, pma, modules, external) |
| `Make/*.mk` | Make targets grouped by topic (application, build, docker, test, helpers) |
| `dev/versions.json` | Manifest of supported webtrees + PHP version pairs driving CI |
| `.github/workflows/` | `build.yml` (image build + smoke matrix) and the `check-*.yml` pollers |
| `tests/` | Host-side tests of the images, the launchers and the scripts, `make test` runs those of the entrypoint |

## Setup

### Host prerequisites

The local toolchain leans on docker for everything language-specific
(PHP, Python, linters all live in ephemeral containers) but a handful
of `make` targets drive those containers with host-side coreutils:

| Tool | Used by |
|---|---|
| `docker` | Every CI target and the dev stack itself. |
| Docker Compose plugin (`docker compose`) | `ci-compose-chains-lockstep` and the dev stack. |
| `bash`, `git` | `ci-shellcheck`, `ci-alpine-lockstep`, `ci-lockstep-tests`, the bundled scripts under `tests/` and `scripts/`. |
| `cat`, `grep`, `sed`, `find`, `xargs`, `sort`, `comm`, `head`, `tail`, `wc`, `tr`, `printf`, `cp`, `mkdir`, `mktemp`, `tar`, `column` | GNU coreutils as shipped on Linux/macOS/WSL — driven by the same Make recipes, `make help`'s own pipeline, and the bundled shell scripts. |
| `perl` | Lets the stages that run in parallel react to an aborted run. |
| `awk` | The lockstep checkers that parse workflow / markdown structure (`ci-notify-needs-lockstep`, `ci-cron-poll-perms-lockstep`, and others). POSIX awk; gawk / mawk both work. |
| `gh` (optional) | Auto-detected by the root Makefile to set `COMPOSER_AUTH`; without it, composer's anonymous rate limit applies. |
| `jq` (optional) | Not required. Every recipe runs it in the `ghcr.io/jqlang/jq` container pinned in `Make/images.mk`. Handy on the host for inspecting `dev/versions.json` by hand. |

`make ci-test` opens with a `ci-prereqs` step that scans for every
mandatory tool above and fails fast with an install hint if anything
is missing — run it once after cloning to confirm the host is
sufficiently equipped.

### Bootstrap

On a host with a webtrees installation, read
[One folder, one mode](upgrade.md#one-folder-one-mode) first. Setups with
the same project name share their data.

Clone the repository, set the environment up and start it:

```bash
git clone https://github.com/magicsunday/webtrees-docker.git
cd webtrees-docker
make install
make up
```

`make install` asks nothing. It completes `.env`, builds the images, installs webtrees into `./app` and loads the language files. A setting that `.env` has already stays, so write own values there first, for example `APP_PORT`, `PMA_PORT` or `WEBTREES_VERSION`. Then open the address that `make up` prints and complete the setup wizard of webtrees. The database server is `db`, and name, user and password are in `.env` as `MARIADB_DATABASE`, `MARIADB_USER` and `MARIADB_PASSWORD`.

The address is the one of this computer in the home network with port 50010, or `localhost` when none is found. phpMyAdmin is at `http://localhost:50011` and listens on this computer only. `make browser` starts a browser for tests on `localhost:3000`, which has no password and therefore also listens on this computer only.

The development setup is not protected. phpMyAdmin logs in by itself, behind Traefik too, so never run this setup where others can reach it. For a server use the installation of the [README](../README.md).

The project is named after the folder. `make install` stops when Docker has containers or volumes of that name which belong to another folder.

For another setup write `COMPOSE_FILE` into `.env` before `make install`, the chains are listed in `.env.dist`. Behind Traefik write `DEV_DOMAIN=<your domain>` as well, phpMyAdmin is then reachable at `pma-<your domain>` and logs in by itself. With a database server of your own write `MARIADB_HOST` and `MARIADB_PASSWORD`.

To try the self-host stack, install it in a folder of its own. See [`upgrade.md`](upgrade.md#one-folder-one-mode).

### Iterating on entrypoint or nginx config

The development setup mounts the nginx configuration under `rootfs/etc/nginx/` into the running container, so a change there applies after a restart:

```bash
docker compose restart nginx
```

The entrypoint scripts are part of the images, so rebuild them after a change:

```bash
make build
make up
```

PHP application code under `app/` is live by default — restart phpfpm
only when composer autoloader caches need refreshing
(`docker compose restart phpfpm`). Frontend assets compile via the
buildbox; see `make help` for the asset targets in the corresponding
module's working tree.

## Wizard Development

The Python wizard lives in `installer/` and has its own pytest suite
(rendering, prompts, prerequisites, port probing, secrets, demo-tree
generation, dev flow).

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
`dev/php-versions.json`. A follow-up smoke job starts the
`core` and `full` edition with the freshly built image of each version pair. The
`dev` cells only render their files.

## Common Make Targets

Stack lifecycle:

| Target | Action |
|---|---|
| `make up` | Bring the compose chain up (`docker compose up -d`). |
| `make browser` | Start the browser for tests. |
| `make down` | Stop and remove containers; named volumes (database, media, app) survive. |
| `make down-volumes` | Stop containers AND remove named volumes (database, media and app, which holds `data/` and any SQLite database). Irreversible. |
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
| `make install` | Set up the development setup: `.env`, images, webtrees and language files. |
| `make composer-install` | Composer install with the locked versions. |
| `make composer-update` | Composer update against `app/composer.json`. |
| `make update-languages` | Resync the webtrees language files. |
| `make apply-config` | Re-apply the webtrees configuration to an existing install. |
| `make cache-clear` | Clear the webtrees cache directory. |
| `make test` | Run the entrypoint and database health check tests on the host. |
| `make ci-test` | Run the checks of the `ci-test` workflow locally. Run it green before every commit. |

Run `make help` for the full list.

`make install`, `make composer-install` and `make composer-update` apply the
webtrees patches that `app/composer.json` lists. They stop when a patch fails,
for example because a newer webtrees release already contains the change.
`make install` also stops when `app/composer.lock` holds a webtrees release that
the manifest no longer accepts. Follow
[Updating an older instance](#updating-an-older-instance) then.

`make install` replaces `app/composer.json` and `app/patches` with the files of
`setup/`. Run it for the first installation only. Once you have required a
module or added an entry of your own, use `make composer-install`, because
another `make install` drops them from the manifest.

### `make ci-test`

`make ci-test` is the local way to run the checks that the `ci-test`
workflow (`.github/workflows/ci-test.yml`) runs. That workflow runs the same
target and also calls the shared copy-paste detection. Run it green before a
commit.

The security workflow (`.github/workflows/security.yml`) has a yamllint job,
which lints the `.github/` directory and the compose files at the repository root
through its `paths` input. No `make` target runs that lint.

Its `composer-audit` job audits the packages that the images ship, for every row
of `dev/versions.json` in both editions. `scripts/workflow/audit-bundled-packages.sh`
builds the webtrees stage of the `Dockerfile` with the exact webtrees release and
the pinned PHP image, then it runs `composer audit` on the lock file in that
stage. This is a fresh resolution, so it does not tell what an image that was
published earlier contains. The job runs on the default branch, on its schedule
and by hand, but not on a pull request. Run one cell locally with:

```bash
./scripts/workflow/audit-bundled-packages.sh core <webtrees version> <PHP version>
```

Each manifest of `setup/` ignores the advisories of the packages that webtrees
pins, by id with a reason under `config.policy.advisories.ignore-id`. The job
fails when a new advisory appears.

Today's bundle:

- `make ci-pytest` — installer Python test suite (137+ cases).
- `make ci-cpd` runs copy-paste detection on the Python and Bash sources in the
  paths of `.jscpd.json`, with the jscpd version pinned in `package.json` and
  locked in `package-lock.json`. CI also runs it as its own `cpd` job through
  the shared workflow of the account's `.github` repository. A scan that
  analyzes no files fails.
- `make ci-hadolint` lints `Dockerfile` and `installer/Dockerfile` at the
  `warning` failure threshold, so a warning or an error fails the target.
- `make ci-*-lockstep` — drift checks across canonical pin sources
  (image pins, port defaults, JSON catalog ↔ `.env.dist`, nginx tag
  derivation, etc.). See `dev/README.md` for the invariant table and
  `scripts/lockstep/` for the individual checks.
  `ci-compose-chains-lockstep` runs `docker compose config` on every
  `COMPOSE_FILE` chain that `.env.dist` documents, also with each overlay
  that an `Add :` note above the chain names.
  `ci-remote-adds-lockstep` rejects a Dockerfile that adds a remote file
  without a SHA-256 checksum.
- `make ci-lockstep-tests` — failure-path tests that inject each
  invariant violation into a throwaway checkout and assert the
  matching lockstep check fails loud. The case files in
  `tests/lockstep/` run at the same time, and each one can be started
  alone, for example `./tests/lockstep/php-versions.sh`.
- `make ci-long-checks` runs `ci-entrypoint` at the same time as
  `ci-repository-checks`, which holds the lockstep, patch, script, launcher and
  nginx checks. It prints the output of `ci-repository-checks` first and then that
  of `ci-entrypoint`, each in one piece.
- `make ci-webtrees-patches` tests the code that the webtrees patches change,
  for every webtrees version in `dev/versions.json`. The patches that the
  manifest of the version references are applied first.
- `make ci-entrypoint` runs the entrypoint state-machine integration tests
  and the health check of an external database, against the canonical
  published php image (tag resolved from `dev/versions.json`).

Every check of the aggregate has its own sub-target for fast iteration.
Add new checks of the `ci-test` workflow to this aggregate (not as a
separate workflow). A linter belongs to `ci-test` itself, any other check to
`ci-repository-checks`.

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

### Requiring a module with Composer

An instance that was set up with an older checkout has to follow
[Updating an older instance](#updating-an-older-instance) first.

Composer replaces the webtrees package in
`app/vendor/fisharebest/webtrees` when its version or its list of patches
changes, and sometimes without either. These files lie inside the package:

- `data/` with `config.ini.php` and, for SQLite, the database. A
  `composer require` that installs at once can delete it. The make target
  below puts it aside while Composer runs.
- The language files. Without them webtrees answers a request in any
  language other than American English with an error.
  `make update-languages` downloads them again.
- Modules that you copied to `modules_v4` by hand. Nothing brings them
  back, so keep a copy outside of `app/vendor/`.

Let Composer only resolve the module. Open a shell in the buildbox with
`make bash`, run this command there and leave the shell again:

```bash
composer require --working-dir app --no-install --no-plugins <vendor/module>
```

Then install the module with the make target on the host:

```bash
make composer-install
make update-languages
docker compose restart phpfpm nginx
```

webtrees 2.2 loads the module from `app/vendor/`. For webtrees 2.1 an
installer plugin, which the module has to require, moves it to
`modules_v4`. For that line also note:

- webtrees does not see the module while `compose.modules.yaml` is part of
  `COMPOSE_FILE`, because that overlay puts `modules/` in the place of
  `modules_v4`. Remove the overlay from `.env`, run `make up` and copy the
  modules that you still need from `modules/` to `modules_v4`.
- The module can be missing after a run that replaced webtrees. Run
  `make composer-install` again to bring it back.

If the module needs newer versions of packages that are already
installed, add `--with-all-dependencies` to the `composer require`
command. This option can update webtrees itself within its line.

webtrees requires some packages in a version with a security advisory, and
Composer refuses such a package unless `app/composer.json` lists the
advisory under `policy`. The manifests in `setup/` carry this list.
`composer audit` reports the packages as ignored, and they stay affected
until a webtrees release requires a fixed version. If Composer refuses a
package that webtrees does not hold back, update that package and add no
exception.

#### Updating an older instance

These steps replace `app/composer.json` and `app/patches` with the current
files of `setup/`. Repeat them when a patch fails, when `make install` refuses
`app/composer.lock` or when Composer refuses a package that webtrees requires,
because `setup/` can have changed since.

1. Update your checkout. If your `.env` sets `WEBTREES_VERSION`, set it to the
   release of your webtrees line in `dev/versions.json`. If `COMPOSE_FILE` in
   your `.env` names neither `compose.external.yaml` nor `compose.mariadb.yaml`,
   add `compose.mariadb.yaml` after `compose.yaml`. Then run `make build`.
2. Move everything except `README.md` from
   `app/vendor/fisharebest/webtrees/modules_v4` to a directory outside of
   `app/vendor/`.
3. Keep a copy of `app/composer.json`, and of your own files in
   `app/patches`.
4. Copy `setup/composer-core-<major.minor>.json` of your webtrees line to
   `app/composer.json`. Delete `app/patches` if it exists and copy `setup/patches`
   to `app/patches`.
5. Add your own entries from the copy again, for example `repositories` or a
   patch of your own. Leave out everything that came from an older
   `setup/`.
6. Run `make composer-update` and then `make composer-install`. Both runs are
   needed, because the patches can be missing after the first one. The
   update can also raise webtrees within its line.
7. Require your modules again as described above.
8. Move the modules that you do not require with Composer back to
   `modules_v4`.
9. Run `make update-languages`, `make up` and
   `docker compose restart phpfpm nginx`.

## Where to Make Changes

Specifications live under `docs/superpowers/specs/`, executable plans
under `docs/superpowers/plans/`. Update both when the contract or the
work order shifts. Memory files under `~/.claude/projects/.../memory/`
hold long-lived conventions and gotchas; promote anything broadly
applicable there once it has stuck.

## License

MIT — see [LICENSE](../LICENSE).
