# Maintenance procedures

Operator-facing procedures for routine maintenance work on the
webtrees-docker stack. Each section is keyed by the polling workflow
that surfaces the underlying tracking issue.

For day-to-day development workflows see `AGENTS.md`; for the
installer's user-facing wizard see `docs/installer-reference.md`.

## Polling workflow overview

Five daily workflows under [`.github/workflows/`](../.github/workflows/)
track upstream image tags or application releases:

  * `check-versions.yml` (12:00 UTC) — collects new webtrees releases
    into one PR updating `dev/versions.json` and the README badges.
    It dispatches the image build for each new version and opens a
    tracking issue per version. The tracker links back to the batch PR.
  * `check-mariadb.yml` (12:15 UTC) — opens a tracking issue for a
    newer MariaDB minor.
  * `check-php.yml` (12:30 UTC) — tracks newer PHP minors and opens
    a lockfile PR for changed digests of the supported base tags.
  * `check-alpine.yml` (12:45 UTC) — opens a tracking issue for a
    newer Alpine minor.
  * `check-nginx.yml` (13:00 UTC) — opens a tracking issue for a
    newer nginx minor.

See the individual procedures below to review and verify changes
that need a manual pin bump.

## Renovate stays out of the pins

Renovate proposes the updates of the GitHub Actions and of the npm
packages of this repository, nothing else. `renovate.json` enables only
those two managers on purpose. The image tags of the `Dockerfile` and the
compose files and their digest pins are tied to the rows of
`dev/versions.json`, to the lockstep checks and to the images that this
repository publishes. They move through the check workflows and the bump
scripts of this document, or by hand where none exists. The Python tool
pins in `installer/pyproject.toml` are bounded by hand on purpose. A
manager for Docker or Python would propose changes that break those ties.

## Trust model and recommended invocation

Two entry points exist for every bump:

  * **`./scripts/bump/bump-nginx.sh <new-minor>`** /
    **`./scripts/bump/bump-mariadb.sh <new-minor>`** — the recommended
    form. Argv lands on the Python implementation directly, never
    passing through Make's command-line parser. Robust against
    `$(shell …)` / `:=` / `::=` / `!=` / `CURDIR=` injection.
  * **`make bump-nginx VERSION=… [CONFIG_REVISION=…]`** /
    **`make bump-mariadb VERSION=…`** — a convenience wrapper for
    trusted-local invocations. Validates pure-shell metacharacters
    (backtick, semicolon, pipe, ampersand, redirect, quote, escape)
    at Make parse time and delegates to the script form. GNU Make
    4.4+ evaluates command-line `$(shell …)` / `:=` / `::=` / `!=`
    / `CURDIR=` assignments at parse time, before any directive in
    any Makefile can run — that class of injection is structurally
    impossible to block from inside any Makefile, so operators
    pasting a `make bump-…` invocation from chat, README, gist, or
    any untrusted source must use the script form instead.

The script form is also what `make bump-*` invokes internally, so
behaviour is identical when the inputs are well-formed; the
difference is solely in the threat surface of the entry point.

## Bumping the nginx pin

Triggered by a `nginx X.Y-alpine available` issue from `check-nginx.yml`.

### Stable-only policy

nginx publishes two parallel branches:

  * **Stable** — even-numbered minors (1.26, 1.28, 1.30, …). Production-
    suited. Only critical fixes land on the active stable line.
  * **Mainline** — odd-numbered minors (1.27, 1.29, 1.31, …). Carries
    new features and experimental changes; not production-suited.

This project pins the stable line. `check-nginx.yml` filters Docker Hub
results to even-numbered minors (`awk -F. '$2 % 2 == 0'`) so mainline
releases do not trigger spurious bump tickets. The filter is enforced
by the workflow's self-test: a pinned mainline minor would fail because
it could not survive the even-only filter.

### 1. Review release notes

  * Stable-branch changelog: `https://nginx.org/en/CHANGES-X.Y`
    (substitute the new minor, e.g. `https://nginx.org/en/CHANGES-1.32`).
    `nginx.org/en/CHANGES` carries the mainline changelog only and is
    not the right page for this project's pin track.
  * Focus on directive renames, removed/added modules, default-value
    changes, and any item flagged "Backward incompatibility".
  * Particularly relevant for this stack: `http_realip_module`,
    `gzip_static`, `proxy_*` directives, `set_real_ip_from` (used by
    `tests/test-trust-proxy-extra.sh`), and `start_period` semantics
    in the healthcheck.

### 2. Run the bumper

```bash
./scripts/bump/bump-nginx.sh <new-minor>
```

(`make bump-nginx VERSION=<new-minor>` is equivalent but exposes the
Make-injection surface described in the trust model above.)

The script invokes `scripts/bump/bump-nginx.py` inside a python:3.13-slim
container, which:

  * Updates `dev/nginx-version.json` — `nginx_base`, `config_revision`
    (reset to `1` on a minor bump), `.tag` = `<base>-r<revision>`.
  * sed-replaces the five mirror sites enforced by
    `installer/tests/test_nginx_tag_lockstep` — Make recipe, two test
    scripts, the Portainer compose template, and the README operator
    pull instruction.
  * Refuses to overwrite an identical pin and refuses patch-pinned
    minors (`X.Y.Z`) — both fail loudly rather than mutating partially.

For a config-only revision (nginx.conf change without a minor bump):

```bash
./scripts/bump/bump-nginx.sh --config-revision 2 <current-minor>
```

### 3. Verify locally

```bash
make ci-pytest ci-lockstep-tests ci-nginx-config
```

`ci-nginx-config` exercises the rendered nginx.conf against the bumped
image. A directive-level regression surfaces here.

### 4. Ship

  * Open a PR. `build.yml` builds the images when a `v*` release tag is pushed
    or when the workflow is started by hand. A push to a branch does not
    rebuild the nginx image stage.
  * After the image is built, pull it on the live host:
    `docker pull ghcr.io/magicsunday/webtrees-nginx:<new-tag>`.
  * Close the tracking issue with a comment linking the merge commit.

## Bumping the MariaDB pin

Triggered by a `MariaDB X.Y available` issue from `check-mariadb.yml`.

### 1. Review release notes

  * https://mariadb.com/kb/en/release-notes/
  * Focus on schema-migration notes, config-format changes, removed
    SQL modes, and any item flagged for `mariadb-upgrade`. Major-minor
    moves (e.g. 11.4 → 11.8) often require `mariadb-upgrade` against
    existing data volumes.

### 2. Run the bumper

```bash
./scripts/bump/bump-mariadb.sh <new-minor>
```

(`make bump-mariadb VERSION=<new-minor>` is equivalent but exposes
the Make-injection surface described in the trust model above.)

The script invokes `scripts/bump/bump-mariadb.py` inside a python:3.13-slim
container, which sed-replaces every
`image: mariadb:X.Y` line in the four shipped compose sites enforced
by `installer/tests/test_mariadb_pin_lockstep`: the standalone +
traefik installer templates, the dev-mode `compose.yaml`, and the
Portainer compose template. A trailing YAML comment on the image line
is preserved.

### 3. Test the upgrade path

  * Spin up a snapshot of an existing data volume against the new pin
    in a throwaway compose stack.
  * Confirm clean startup; if the logs request `mariadb-upgrade`,
    document the upgrade command in the PR description so operators
    running stable installs know what to expect.

### 4. Verify locally + ship

```bash
make ci-pytest ci-lockstep-tests
```

Open a PR, close the tracking issue on merge.

## Bumping the Alpine pin

Triggered by an `alpine X.Y available` issue from `check-alpine.yml`.

The canonical pin is the Python constant `ALPINE_BASE_IMAGE` in
`installer/webtrees_installer/_alpine.py`. Mirror sites are scanned
by `make ci-alpine-lockstep` — Dockerfile, compose.\*.yaml, docs,
Make/scripts. The list is too large for a single sed sweep, so the
procedure is manual with the lockstep recipe as guide.

### 1. Review release notes

  * https://alpinelinux.org/releases/ — the release announcement.
  * Focus on busybox version (affects shell behaviour in entrypoint
    scripts), musl version (libc-level ABI shifts), apk index format,
    and Python / PHP package availability.

### 2. Update the canonical pin

```bash
sed -i 's/ALPINE_BASE_IMAGE = "alpine:[0-9.]\+"/ALPINE_BASE_IMAGE = "alpine:<new-minor>"/' \
    installer/webtrees_installer/_alpine.py
```

(Or edit the file directly — the constant is a single line.)

### 3. Sync the mirrors via the lockstep

```bash
make ci-alpine-lockstep
```

This lists every literal `alpine:X.Y` reference still on the old pin.
Sed-replace each one. Excluded by policy: `docs/superpowers/` (frozen
historical specs) and Dockerfile variant tags (`php:8.5-fpm-alpine`,
`nginx:1.30-alpine` — they follow their parent image's cadence).

### 4. Verify locally + ship

```bash
make ci-test
```

`ci-test` runs the checks of the `ci-test` workflow, among them pytest, lint,
lockstep and entrypoint checks. Open a PR.

## Bumping a PHP minor

`check-php.yml` distinguishes two cases:

  * **Patch bump**: when a supported `php:X.Y-fpm-alpine` digest
    changes, the workflow opens a PR updating `dev/php_digests.lock`,
    dispatches the image rebuild and enables auto-merge. The PR merge
    and image publication are separate results; check both. A later
    poll that finds no digest change does not retry a failed build.

  * **New minor**: the workflow opens a tracking issue only. Review
    the PHP release notes and extension availability. Update the
    supported-minor map for each affected webtrees line in
    [`dev/php-versions.json`](../dev/php-versions.json) and update
    the matching rows in [`dev/versions.json`](../dev/versions.json).
    Run `make ci-php-versions-lockstep` and verify the image builds
    before enabling that minor. The release-bump workflow reads the
    support map; do not edit a separate fan-out list.

There is no `make bump-php` target. Patch bumps are workflow-driven,
and minor bumps need a structural review that does not fit a one-shot
sed sweep.

## Related

- [`upgrade.md`](upgrade.md) — operator-facing upgrade / switch / line
  procedures (this doc covers maintainer-side pin bumping).
