# =============================================================================
# Centralised CI tooling image pins.
# =============================================================================
#
# Single source of truth for every container image used by ci-* recipes and
# scripts/ helpers. Bump an image here and `scripts/lib/images.env` in
# lockstep — `ci-images-lockstep` enforces the two stay byte-identical, so
# a future tag change in either file fails CI until both are updated.
#
# Pin jq and the linters to release tags and multi-platform image digests.
# Python intentionally floats on one minor for OS and Python patch updates.

# Python toolchain (pytest, ruff, mypy, vulture, pylint). 3.13-slim is the
# debian-slim base; a bump of the minor version also updates the FROM
# pin of the installer Dockerfile by hand. No check compares the two.
CI_IMAGE_PYTHON   := python:3.13-slim

# jq CLI for the versions-manifest queries in ci-* targets and the
# scripts/check-*.sh lockstep helpers. ghcr.io/jqlang/jq is the
# official jq image, pinned to a release and manifest digest.
CI_IMAGE_JQ       := ghcr.io/jqlang/jq:1.8.1@sha256:4f34c6d23f4b1372ac789752cc955dc67c2ae177eb1b5860b75cdc5091ce6f91

# Hadolint (Dockerfile lint). Pinned to a release, because a new release
# can add rules that fail ci-hadolint on an unchanged Dockerfile. Raise
# the pin by hand and clear the new findings in the same change.
CI_IMAGE_HADOLINT := hadolint/hadolint:v2.16.1@sha256:e34c5043282e5d76212d5aff8e0cf002fb9348d6ccf19bd487b4a4675a16ff6d

# Shellcheck (shell-script lint). Pinned to a release for the same reason
# as hadolint. CI runs it against every tracked shell script via a
# shebang-scan in ci-shellcheck.
CI_IMAGE_SHELLCHK := koalaman/shellcheck:v0.12.0@sha256:58f379f5dc85dd049c9795f66706745f7cf9c8638f5149f4a5b87c0d42de4149

# =============================================================================
# CI run wrappers — full `docker run` invocations consumers expand verbatim.
# =============================================================================
#
# Mirrors the top-level Makefile's COMPOSE_BUILD_BASE pattern: one
# private base, many public variants derive from it. Recipes spell
# out the tool-specific command; everything before is a single
# variable expansion. Adding a future wrapper for a new tool reuses
# the same shape so a docker-run flag change (e.g. --user, --network)
# is one edit.

_CI_RUN_BASE := docker run --rm

# Shared Python skeleton: installer/ mounted at /app, pip-cache
# volume, --entrypoint sh. The two public variants append extra
# flags + the trailing image pin.
_CI_RUN_PYTHON_BASE := $(_CI_RUN_BASE) \
	-v "$(CURDIR)/installer:/app" \
	-v webtrees-ci-pip-cache:/root/.cache/pip \
	-w /app \
	--entrypoint sh

# ci-{ruff,mypy,vulture}: installer-only.
CI_RUN_PYTHON := $(_CI_RUN_PYTHON_BASE) $(CI_IMAGE_PYTHON)

# ci-pytest: adds repo-root :ro + WT_REPO_ROOT so lockstep tests can
# walk the actual repo from /repo/ instead of pathlib jumps out of
# installer/.
CI_RUN_PYTHON_WITH_REPO := $(_CI_RUN_PYTHON_BASE) \
	-v "$(CURDIR):/repo:ro" \
	-e WT_REPO_ROOT=/repo \
	$(CI_IMAGE_PYTHON)

# jq against dev/versions.json + dev/php-versions.json.
CI_RUN_JQ := $(_CI_RUN_BASE) \
	-v "$(CURDIR)/dev:/d:ro" \
	-w /d \
	$(CI_IMAGE_JQ)

# Hadolint reads the Dockerfile from stdin (`-i`).
CI_RUN_HADOLINT := $(_CI_RUN_BASE) -i $(CI_IMAGE_HADOLINT)

# Shellcheck: invoked as `xargs … $(CI_RUN_SHELLCHK) -x` with the
# file list piped in, so repo is bind-mounted at /work.
CI_RUN_SHELLCHK := $(_CI_RUN_BASE) \
	-v "$(CURDIR):/work" \
	-w /work \
	$(CI_IMAGE_SHELLCHK)
