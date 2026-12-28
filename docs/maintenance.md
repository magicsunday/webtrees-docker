# Maintenance procedures

Operator-facing procedures for routine maintenance work on the
webtrees-docker stack. Where a polling workflow surfaces a new release,
the section names it.

For day-to-day development workflows see `AGENTS.md`, for the
installation see `README.md`.

## Polling workflow overview

These workflows under [`.github/workflows/`](../.github/workflows/) run
once a day and look for new upstream releases:

  * `check-versions.yml` polls the releases of fisharebest/webtrees. When
    there is a release that is newer than the highest version in
    `dev/versions.json`, the workflow replaces the release of this line
    on a new branch. It changes `dev/versions.json`, `.env.dist`, the
    `Dockerfile`, the README badges and the Portainer templates. Then it
    builds the images from the branch, waits for the build, opens a PR
    with auto-merge and files a tracking issue. The examples in `docs/`
    keep the release that they name, raise it by hand.

    The build publishes the images and moves the rolling tags, for
    example `latest`, before the PR is merged. The CI of the PR needs
    these images. Do not start `build.yml` for another branch or push a
    release tag while the PR is open, because a build without the new
    release moves the tags back. If it happened, run
    `gh workflow run build.yml --ref main` after the merge. Run it as
    well when you close the PR without a merge, because the tags name the
    new release then.

    When the build fails, the PR is open without auto-merge. Fix the
    cause on its branch, start `gh workflow run build.yml --ref <branch>`,
    wait for it, run the failed checks of the PR again and merge it.

    A new release of an older line, for example 2.1.x, is not reported.
    Watch that line yourself and open the PR by hand:

    1. In `dev/versions.json` put the new version into the rows of the
       line and keep their `tags`.
    2. Run `python3 scripts/rewrite-readme-badges.py`.
    3. Push the branch and start the image build with
       `gh workflow run build.yml --ref <branch>`. It publishes all
       images of `dev/versions.json` again and moves the tags of the
       line. The CI of the PR pulls the new image, so it can pass only
       after this build. Publishing starts no CI, so run the checks that
       failed before again by hand.
    4. After the merge run `gh workflow run build.yml --ref main` here
       as well.

    The first release of a new line, for example 2.3.0, stops the
    workflow with an error, and newer releases of the current line
    wait as well. A new line needs its entry in
    `dev/php-versions.json`, its manifests in `setup/`, their selection
    in the `Dockerfile` and a decision about the rolling tags, so plan
    it as a change of its own.
  * `check-mariadb.yml` opens a tracking issue for a newer MariaDB 11.x
    minor.
  * `check-php.yml` opens a PR when the digest of a tracked PHP image
    changes, and a tracking issue for a newer PHP minor. This workflow and
    `check-versions.yml` open no PR while the PR of the other one is open,
    and the next daily run continues. See
    [Bumping a PHP minor](#bumping-a-php-minor).
  * `check-alpine.yml` opens a tracking issue for a newer Alpine minor.
  * `check-nginx.yml` opens a tracking issue for a newer stable nginx
    minor.

A tracking issue for a base image changes nothing in the repository.
The sections below describe how to bump the pin, review the change and
verify it.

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
  * After `build.yml` has published the images, an installation gets the new
    nginx with `./webtrees update`, because the compose files with the new
    tag come out of the image of webtrees.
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
`image: mariadb:X.Y` line in the shipped compose sites enforced
by `installer/tests/test_mariadb_pin_lockstep`: the standalone +
traefik installer templates, `compose.mariadb.yaml`,
`compose.external-db.yaml`, and the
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
by `make ci-alpine-lockstep`. The `find` call in
`scripts/lockstep/check-alpine-pin.sh` names the places that it reads. Search
for a reference in any other place by hand. The list is too large for a
single sed sweep, so the procedure is manual with the lockstep recipe as
guide.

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

This lists the `alpine:X.Y` versions in those places that differ from the pin.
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

  * **Patch bump**: the workflow opens a PR when the digest of a tracked
    `php:X.Y-fpm-alpine` tag has changed. The PR updates
    `dev/php_digests.lock`. The workflow starts the image build for the
    branch of the PR and enables auto-merge. If the build cannot be
    started, auto-merge stays off and the PR waits for you.

    The merge does not wait for the build to finish, so check the result
    of the build as well. When it fails after the merge, start it again
    with `gh workflow run build.yml --ref main`. The next poll does not
    do that, because it finds no changed digest.

  * **New minor**: the workflow opens a tracking issue only. Read the PHP
    release notes for ABI changes and check that the extensions are
    available. Then change these files in one PR:

    1. [`dev/php-versions.json`](../dev/php-versions.json): add the minor
       to each webtrees line that supports it. The lockstep check compares
       this list with the rows of `dev/versions.json`. The newest minor of
       the list is also the PHP version of the `module-base` image, see
       below.
    2. [`dev/versions.json`](../dev/versions.json): add a row with the
       minor and `"tags": []` for each webtrees version of these lines.
       Put it below the existing rows of that version. `make ci-test`
       pulls the image of the first row of each version and of the row
       with `latest`, and the image of the new minor does not exist yet.
    3. [`dev/php_digests.lock`](../dev/php_digests.lock): add the line
       `<minor>=<digest>`. This command prints the digest:

       ```bash
       docker buildx imagetools inspect php:<minor>-fpm-alpine \
           --format '{{ .Manifest.Digest }}'
       ```

    4. `README.md` and [`upgrade.md`](upgrade.md): run
       `python3 scripts/rewrite-readme-badges.py` for the badges and add
       the minor to the table of the webtrees lines by hand.

    Run `make ci-test` and build the images with the new minor on your
    machine:

    ```bash
    docker build --target php-build-full \
        --build-arg PHP_VERSION=<minor> \
        --build-arg PHP_DIGEST_REF=@<digest> \
        --build-arg WEBTREES_VERSION=<release> .
    docker build --target module-base \
        --build-arg PHP_VERSION=<minor> .
    ```

    Do not start `build.yml` for the branch as a test, because every run
    publishes its images. After the merge, start it with
    `gh workflow run build.yml --ref main`. The merge itself starts no
    build. This run also moves the rolling `node<N>` tag of
    `webtrees-docker-module-base` to the new minor. A webtrees module
    that uses the tag without a digest gets the new PHP at once.

    The rolling tags, for example `latest`, stay on the rows that hold
    them in `tags`. To move them to the new minor, open a second PR once
    the images are published:

    1. Change `tags` in `dev/versions.json`. Each tag may stand in one
       row only.
    2. Run `make portainer-templates`, because the templates name the
       image of the row with `latest`.
    3. After the merge, start `build.yml` again with the command above.
       The merge alone does not move the published tags.

There is no `make bump-php` target. Patch bumps are workflow-driven,
and minor bumps need a structural review that does not fit a one-shot
sed sweep.

## Bumping the PHP extension installer

The `php-extension-installer` stage of the `Dockerfile` downloads one
tagged release of `install-php-extensions` and checks it against a SHA-256
digest. No workflow polls for a new release, so the bump is a manual PR:

1. Read the `digest` of the `install-php-extensions` asset from the GitHub
   API of the
   [release](https://github.com/mlocati/docker-php-extension-installer/releases),
   download the asset and compare its SHA-256 with that digest.
2. Change the release in the URL and the digest together.
3. Build the `php-base` and the `module-base` stage. The build stops when
   the download does not match the digest.

## Bumping the Node major

`webtrees-docker-module-base`, the buildbox and the copy-paste check of this
repository use the same Node major. No check compares the `Dockerfile` with
the pin of the copy-paste check. No workflow polls for a new major, so the
bump is a manual PR:

1. Change `ARG NODE_VERSION` at the top of the `Dockerfile`, and
   `CI_IMAGE_NODE` in `Make/images.mk` and `scripts/lib/images.env`.
2. Build the image on your machine with
   `docker build --pull --target module-base --build-arg PHP_VERSION=<minor> -t module-base:test .`,
   where `<minor>` is the newest one in `dev/php-versions.json`. Build the
   buildbox with `make build`, which needs `compose.development.yaml` in the
   `COMPOSE_FILE` of your `.env`.
3. Run the bundle build and the language pipeline in a fresh clone of each
   module that uses the image. `npm ci` also builds the bundle. `.git` is
   read-only, because a git command on the host runs programs that the
   configuration in it names:

   ```bash
   docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp \
       -v "$PWD":/app -v "$PWD/.git":/app/.git:ro module-base:test sh -ec '
           npm ci
           make lang COMPOSE_RUN= COMPOSE_RUN_USER=' &&
       git status
   ```

   `git status` only runs when the pipeline succeeded. No bundle may
   change, and in the catalogs no more than the source references.
4. After the merge, start `gh workflow run build.yml --ref main`. It
   publishes all images, among them the tags of the new Node major. The
   tags of the previous major stay on their last build.
5. Wait for the build to finish and repeat step 3 with the published image,
   because it can hold newer packages than your build. Put
   `ghcr.io/magicsunday/webtrees-docker-module-base:node<N>` in the place of
   `module-base:test` and add `--pull=always` to `docker run`.
6. Move the modules to the new tag and its digest, and the default of
   `node-image` in the shared workflows of `magicsunday/.github` as well.
   A module can also pass a plain Node image as `node-image`. Raise its
   major too.

## Related

- [`upgrade.md`](upgrade.md), operator-facing upgrade / mode / line
  procedures (this doc covers maintainer-side pin bumping).
