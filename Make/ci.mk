# =============================================================================
# CI test aggregate
#
# `make ci-test` bundles the static-analysis and unit-test checks of the
# `ci-test` workflow, and it is the local way to run them before a commit
# lands. The yamllint job of the security workflow has no target here.
#
# Sub-targets stay individually invocable for fast iteration. New checks of the
# `ci-test` workflow land here (not as separate workflows).
#
# Heavy lifting runs in ephemeral docker containers (linters, type-checkers,
# language toolchains) — no Python / Node / PHP install needed on the host.
# A handful of targets and the bundled shell scripts still drive those
# containers with host-side tools; `ci-prereqs` is the
# canonical, verified list and docs/developing.md renders the same set as
# a user-facing table. Edit both surfaces together when adding a new tool.
# =============================================================================

#### CI & Lint

# ci-test runs its prerequisites serially. The python sub-targets (ci-pytest /
# ci-ruff / ci-mypy / ci-vulture) share the `webtrees-ci-pip-cache`
# volume and race on `pip install -e .` writes under `make -jN`.
# ci-repository-checks stays serial to keep the output of its checks apart.
.NOTPARALLEL: ci-test ci-repository-checks

.PHONY: ci-test ci-long-checks ci-repository-checks ci-prereqs ci-pytest ci-ruff ci-mypy ci-vulture ci-cpd ci-entrypoint ci-nginx-config ci-hadolint ci-shellcheck ci-alpine-lockstep ci-images-lockstep ci-readme-badge-lockstep ci-php-versions-lockstep ci-nginx-tag-derivation-lockstep ci-php-digests-lockstep ci-versions-latest-semver-max-lockstep ci-env-dist-pins-lockstep ci-compose-chains-lockstep ci-compose-files ci-stack-files ci-webtrees-script ci-install ci-remote-adds-lockstep ci-dockerfile-arg-defaults-lockstep ci-composer-patches-lockstep ci-patches-apply-lockstep ci-webtrees-patches ci-stage-dist ci-portainer-templates-lockstep ci-healthcheck-lockstep ci-port-default-lockstep ci-tls-verify-lockstep ci-diy-env-vars-lockstep ci-notify-needs-lockstep ci-cron-poll-perms-lockstep ci-cache-ignore-error-lockstep ci-lockstep-tests ci-shared-scripts-tests ci-launchers-tests ci-host-lan-ip-detect-tests

# Naming note: documentation and tracking issues call this aggregate
# `ci:test`. Makefile targets cannot contain `:` in their names, so the
# recipe is `ci-test`; both are interchangeable in conversation.
ci-test: ci-prereqs ci-pytest ci-ruff ci-mypy ci-vulture ci-cpd ci-hadolint ci-shellcheck ci-long-checks ## Runs the checks of the ci-test workflow, for example pytest, lint, lockstep, entrypoint and nginx-config tests.
	echo -e "${FGREEN}✓ All ci-test checks passed${FRESET}"

ci-long-checks: ## Runs the entrypoint tests at the same time as the checks and tests of the repository.
	# Keeps the run clear of the time limit of a local commit hook. Neither
	# group writes a file, container or volume that the other one uses.
	./tests/lib/run-parallel.sh "$(MAKE) ci-repository-checks" "$(MAKE) ci-entrypoint"

ci-repository-checks: ci-alpine-lockstep ci-images-lockstep ci-readme-badge-lockstep ci-php-versions-lockstep ci-nginx-tag-derivation-lockstep ci-php-digests-lockstep ci-versions-latest-semver-max-lockstep ci-env-dist-pins-lockstep ci-compose-chains-lockstep ci-compose-files ci-stack-files ci-webtrees-script ci-install ci-remote-adds-lockstep ci-dockerfile-arg-defaults-lockstep ci-composer-patches-lockstep ci-patches-apply-lockstep ci-webtrees-patches ci-stage-dist ci-portainer-templates-lockstep ci-healthcheck-lockstep ci-port-default-lockstep ci-tls-verify-lockstep ci-diy-env-vars-lockstep ci-notify-needs-lockstep ci-cron-poll-perms-lockstep ci-cache-ignore-error-lockstep ci-lockstep-tests ci-shared-scripts-tests ci-launchers-tests ci-host-lan-ip-detect-tests ci-nginx-config ## Runs the lockstep, patch, script, launcher and nginx checks one after the other.

ci-prereqs: .logo ## Verifies the host-side tools the ci-test pipeline, make help, and the bundled shell scripts shell out to.
	echo -e "${FBLUE}▶ host toolchain check${FRESET}"
	# Fail-fast diagnostic so a missing coreutil surfaces at the start of
	# ci-test with a clear pointer, not as a cryptic "command not found"
	# mid-pipeline. When a new ci-* recipe (or a script invoked from one)
	# starts shelling out to a tool not yet on this list, extend both the
	# loop below AND the table in docs/developing.md in lockstep.
	missing=""; \
		for tool in docker bash git cat grep sed awk find xargs sort comm head tail wc tr printf cp mkdir mktemp column perl; do \
			command -v "$$tool" >/dev/null 2>&1 || missing="$$missing $$tool"; \
		done; \
		if [ -n "$$missing" ]; then \
			echo "::error::missing required host tools:$$missing" >&2; \
			echo "::error::install via your distro package manager (Debian/Ubuntu: 'apt install coreutils bsdmainutils git perl'; macOS: 'brew install coreutils git')." >&2; \
			exit 1; \
		fi; \
		docker info >/dev/null 2>&1 || { \
			echo "::error::docker CLI is on PATH but the daemon is unreachable. Start dockerd (or fix DOCKER_HOST)." >&2; \
			exit 1; \
		}; \
		docker compose version >/dev/null 2>&1 || { \
			echo "::error::the Docker Compose plugin is missing. Install it from the Docker package source." >&2; \
			exit 1; \
		}

ci-pytest: .logo ## Runs the installer Python test suite in a throwaway Python container.
	echo -e "${FBLUE}▶ pytest (installer)${FRESET}"
	# `apt-get install make` brings GNU make into the throwaway
	# container so the Makefile-render tests
	# (test_render_makefile_parses_under_make_n +
	# test_render_makefile_switch_flips_env) actually exercise the
	# rendered Makefile instead of skipping. ~5MB extra image bytes,
	# transparent under the pip-cache volume reuse.
	#
	# The repo root is bind-mounted read-only at /repo so the
	# mariadb-pin lockstep test (test_mariadb_pin_lockstep) can
	# verify the shipped compose sites agree on `mariadb:X.Y`;
	# WT_REPO_ROOT carries the path so the test resolves it without
	# depending on relative pathlib walks from the installer/ cwd.
	$(CI_RUN_PYTHON_WITH_REPO) \
		-c "apt-get update -qq >/dev/null && apt-get install -y -qq --no-install-recommends make >/dev/null && pip install -q -e '.[test]' >/dev/null 2>&1 && pytest -q"

# The ci-{ruff,mypy,vulture} targets share the same install
# step against the installer's `.[static]` optional-deps. The targets
# are intentionally separate (rather than a single ci-static aggregate)
# so a developer iterating on one check can run it without paying for
# the others.
ci-ruff: .logo ## Lints the installer Python package with ruff.
	echo -e "${FBLUE}▶ ruff${FRESET}"
	$(CI_RUN_PYTHON) \
		-c "pip install -q -e '.[static]' >/dev/null 2>&1 && ruff check webtrees_installer"

ci-mypy: .logo ## Type-checks the installer Python package with mypy --strict.
	echo -e "${FBLUE}▶ mypy --strict${FRESET}"
	$(CI_RUN_PYTHON) \
		-c "pip install -q -e '.[static]' >/dev/null 2>&1 && mypy webtrees_installer"

ci-vulture: .logo ## Scans the installer Python package for dead code (vulture).
	echo -e "${FBLUE}▶ vulture${FRESET}"
	# --min-confidence 80 trims trivial false positives (e.g. constants
	# referenced via reflection / template lookup) while still surfacing
	# unused functions/imports/variables that the codebase no longer needs.
	$(CI_RUN_PYTHON) \
		-c "pip install -q -e '.[static]' >/dev/null 2>&1 && vulture webtrees_installer --min-confidence 80"

ci-cpd: .logo ## Copy-paste detection with jscpd.
	echo -e "${FBLUE}▶ cpd (jscpd)${FRESET}"
	docker run --rm --user "$$(id -u):$$(id -g)" -e npm_config_cache=/tmp/.npm -v "$(CURDIR):/repo" -w /repo $(CI_IMAGE_NODE) sh -c "npm ci --no-audit --no-fund --ignore-scripts && npm run cpd"

# Resolves a rolling tag such as `latest` or `2.1` to the full image tag from
# the version manifest. Containerised so the aggregate honours the "docker only"
# contract of this file — no jq / python / yq host install required.
PHP_TAG_WITH = $$($(CI_RUN_JQ) \
	-r '.[] | select(.tags | index("$(1)")) | "\(.webtrees)-php\(.php)"' versions.json)
LATEST_PHP_TAG = $(call PHP_TAG_WITH,latest)

# Runs on the host: the script spawns ephemeral docker containers and
# volumes directly via the docker CLI. Wrapping it in buildbox would
# require docker-in-docker and add nothing.
#
# Also called by `ci-long-checks` and by `test-entrypoint` in Make/test.mk.
# Rename it there as well, because the catch-all rule of the Makefile lets a
# call of an unknown target succeed.
ci-entrypoint: .logo ## Runs the entrypoint and database health check tests.
	bash ./tests/test-seed-preservation.sh
	bash ./tests/test-seed-defaults.sh
	echo -e "${FBLUE}▶ entrypoint integration tests${FRESET}"
	# Pin TEST_IMAGE: the script's default `:8.5` tag does not exist in the
	# registry — we publish `2.2.6-php8.5` etc. Resolve the canonical tag
	# from dev/versions.json (the row carrying the rolling `latest` bundle).
	# Pre-pull so test-entrypoint.sh's "Image not found locally" guard does
	# not trip on a fresh runner that has never built/pulled the image.
	IMAGE="ghcr.io/magicsunday/webtrees-php:$(LATEST_PHP_TAG)"; \
		./scripts/lib/pull-or-fail.sh "$$IMAGE" && \
		TEST_IMAGE="$$IMAGE" ./tests/test-entrypoint.sh && \
		TEST_IMAGE="$$IMAGE" ./tests/test-code-replacement.sh && \
		TEST_IMAGE="$$IMAGE" ./tests/test-start-setup.sh && \
		TEST_IMAGE="$$IMAGE" ./tests/test-fpm-environment.sh && \
		TEST_IMAGE="$$IMAGE" ./tests/test-setup-php.sh && \
		TEST_IMAGE="$$IMAGE" ./tests/test-external-db-health.sh && \
		for test in test-seed-preservation test-seed-defaults; do \
			docker run --rm --network none -v "$(CURDIR)":/repo:ro --entrypoint bash \
				"$$IMAGE" "/repo/tests/$$test.sh" || exit 1; \
		done
	# The 2.1 line has other classes behind the same setup script.
	IMAGE="ghcr.io/magicsunday/webtrees-php:$(call PHP_TAG_WITH,2.1)"; \
		./scripts/lib/pull-or-fail.sh "$$IMAGE" && \
		TEST_IMAGE="$$IMAGE" ./tests/test-setup-php.sh

ci-nginx-config: .logo ## Runs the nginx config syntax + trust-gate regression tests.
	echo -e "${FBLUE}▶ nginx config tests${FRESET}"
	# Asserts rootfs/etc/nginx/ parses cleanly under the project's own
	# nginx image, plus regression guards on the X-Forwarded-Proto trust
	# gate (default.conf reads $$xfp_https, trust-proxy-map.conf carries
	# the expected CIDR set with LAN ranges out of default trust).
	NGINX_IMAGE="ghcr.io/magicsunday/webtrees-nginx:1.30-r1"; \
		./scripts/lib/pull-or-fail.sh "$$NGINX_IMAGE" && \
		TEST_NGINX_IMAGE="$$NGINX_IMAGE" ./tests/test-nginx-config.sh && \
		echo -e "${FBLUE}▶ trust-proxy-extra entrypoint tests${FRESET}" && \
		TEST_NGINX_IMAGE="$$NGINX_IMAGE" ./tests/test-trust-proxy-extra.sh

# $(call lockstep,<label>,<script>) — the recipe every ci-*-lockstep
# target shares: a blue banner line then the checker invocation against
# the repo root. Defined once here (its only call site) so a banner-style
# change is a one-line edit instead of touching every target, and a new
# lockstep is a single $(call) line. Each target keeps its own name, help
# text and .logo dependency; only the label and script name vary.
define lockstep
echo -e "${FBLUE}▶ $(1)${FRESET}"
./scripts/lockstep/$(2) "$(CURDIR)"
endef

ci-alpine-lockstep: .logo ## Asserts every `alpine:` reference matches the central pin.
	$(call lockstep,alpine lockstep,check-alpine-pin.sh)

ci-images-lockstep: .logo ## Asserts Make/images.mk and scripts/lib/images.env carry the same CI_IMAGE_* pins, with a release tag and a digest except for Python and Node.
	$(call lockstep,ci-image-pin lockstep,check-ci-images.sh)

ci-shellcheck: .logo ## Lints every tracked shell script.
	echo -e "${FBLUE}▶ shellcheck${FRESET}"
	# File set is derived from a shebang scan of every tracked file:
	# anything with a `#!/…sh|bash|dash|ksh` shebang (incl. env-prefixed
	# variants) gets linted — the four shells shellcheck actually supports.
	# Self-extending: a new launcher added anywhere is picked up
	# automatically, no Makefile edit needed.
	#
	# `xargs -d '\n' docker run …` feeds the file list as newline-
	# delimited args, so paths with spaces survive the hand-off.
	#
	# -x follows `source …` directives so common helpers
	# (scripts/configuration) get analysed in the context of every caller
	# that sources them.
	files=$$(git ls-files -z | xargs -0 grep -lE '^#!.*\b(bash|sh|dash|ksh)\b' 2>/dev/null | sort); \
		[ -n "$$files" ] || { echo "::error::ci-shellcheck found no shell scripts to lint" >&2; exit 1; }; \
		printf '%s\n' "$$files" | xargs -d '\n' $(CI_RUN_SHELLCHK) -x

ci-readme-badge-lockstep: .logo ## Asserts README webtrees/PHP badge values cover every unique entry in dev/versions.json.
	$(call lockstep,README badge lockstep,check-readme-badges.sh)

ci-php-versions-lockstep: .logo ## Asserts dev/versions.json has exactly one row per supported PHP minor per webtrees minor.
	$(call lockstep,PHP versions lockstep,check-php-versions.sh)

ci-nginx-tag-derivation-lockstep: .logo ## Asserts dev/nginx-version.json .tag equals `<nginx_base>-r<config_revision>`.
	$(call lockstep,nginx tag derivation lockstep,check-nginx-tag-derivation.sh)

ci-php-digests-lockstep: .logo ## Asserts dev/php_digests.lock key set matches dev/php-versions.json .supported.
	$(call lockstep,php digests lockstep,check-php-digests-lockstep.sh)

ci-versions-latest-semver-max-lockstep: .logo ## Asserts dev/versions.json 'latest' tag sits on the semver-max webtrees row.
	$(call lockstep,versions 'latest' semver-max lockstep,check-versions-latest-semver-max.sh)

ci-env-dist-pins-lockstep: .logo ## Asserts .env.dist WEBTREES_VERSION / WEBTREES_NGINX_VERSION / NGINX_CONFIG_REVISION / PHP_VERSION mirror dev/.
	$(call lockstep,.env.dist pins lockstep,check-env-dist-pins.sh)

ci-compose-chains-lockstep: .logo ## Asserts Docker Compose accepts every COMPOSE_FILE chain that .env.dist documents.
	$(call lockstep,documented Compose chains,check-compose-chains.sh)

ci-compose-files: .logo ## Tests what Docker Compose makes of the compose files of an installation and of the development setup.
	echo -e "${FBLUE}▶ compose file tests${FRESET}"
	./tests/test-compose-files.sh

ci-stack-files: .logo ## Tests which files the image brings along for an installation.
	echo -e "${FBLUE}▶ stack file tests${FRESET}"
	./tests/test-stack-files.sh

ci-remote-adds-lockstep: .logo ## Asserts every remote file that a Dockerfile adds carries a SHA-256 checksum.
	$(call lockstep,remote Dockerfile downloads,check-remote-adds.sh)

ci-dockerfile-arg-defaults-lockstep: .logo ## Asserts every `ARG <key>=<default>` in Dockerfile matches .env.dist's mirror of dev/.
	$(call lockstep,Dockerfile ARG defaults lockstep,check-dockerfile-arg-defaults.sh)

ci-composer-patches-lockstep: .logo ## Asserts setup/composer-core-<major.minor>.json and composer-full-<major.minor>.json carry identical patches and plugin settings.
	$(call lockstep,composer patches lockstep,check-composer-patches-lockstep.sh)

ci-patches-apply-lockstep: .logo ## Asserts setup/patches/*.patch applies cleanly to every webtrees version in dev/versions.json.
	$(call lockstep,patches apply lockstep,check-patches-apply.sh)

ci-webtrees-patches: .logo ## Tests the code that the webtrees patches change, for every webtrees version in dev/versions.json.
	echo -e "${FBLUE}▶ webtrees patch tests${FRESET}"
	tags=$$($(CI_RUN_JQ) \
		-r 'group_by(.webtrees)[] | .[0] | "\(.webtrees)-php\(.php)"' versions.json) && \
	for tag in $$tags; do \
		./scripts/lib/pull-or-fail.sh "ghcr.io/magicsunday/webtrees-php:$$tag" || exit 1; \
	done && \
	./tests/test-webtrees-patches.sh $$tags

ci-stage-dist: .logo ## Tests the script that builds the code tree of the image.
	echo -e "${FBLUE}▶ stage-dist tests${FRESET}"
	./scripts/lib/pull-or-fail.sh composer:2
	./tests/test-stage-dist.sh

ci-portainer-templates-lockstep: .logo ## Asserts templates/portainer/{compose.yaml,.env.example} mirror a fresh render of the installer Jinja sources.
	$(call lockstep,portainer templates lockstep,check-portainer-templates.sh)

ci-port-default-lockstep: .logo ## Asserts _DEFAULT_PORT / _FALLBACK_PORT mirrors agree across every documented site.
	$(call lockstep,port-default lockstep,check-port-defaults.sh)

ci-healthcheck-lockstep: .logo ## Asserts the nginx start_period of the Portainer template mirrors the installer templates.
	$(call lockstep,healthcheck lockstep,check-healthcheck-start-period.sh)

ci-tls-verify-lockstep: .logo ## Asserts no TLS-verify bypass flags appear in executable repo files; deny-list and rationale in scripts/lockstep/check-tls-verify.sh.
	$(call lockstep,TLS-verify lockstep,check-tls-verify.sh)

ci-diy-env-vars-lockstep: .logo ## Asserts every env var named in docs/diy.md also appears in docs/env-vars.md.
	$(call lockstep,DIY env-vars lockstep,check-diy-env-vars.sh)

ci-notify-needs-lockstep: .logo ## Asserts build.yml's notify-on-failure needs: covers every other top-level job.
	$(call lockstep,notify needs lockstep,check-notify-needs.sh)

ci-cron-poll-perms-lockstep: .logo ## Asserts every cron-docker-hub-poll.yml caller grants the top-level permissions its jobs require.
	$(call lockstep,cron-poll caller perms lockstep,check-cron-poll-caller-perms.sh)

ci-cache-ignore-error-lockstep: .logo ## Asserts every build.yml `cache-to: type=gha` entry carries ignore-error=true (a cache-export 5xx must not fail the build — GH-187).
	$(call lockstep,cache ignore-error lockstep,check-cache-ignore-error.sh)

ci-host-lan-ip-detect-tests: .logo ## Tests how install finds the address of this computer.
	echo -e "${FBLUE}▶ host-lan-ip-detect tests${FRESET}"
	./tests/test-host-lan-ip-detect.sh

ci-lockstep-tests: .logo ## Failure-path tests for the ci-*-lockstep drift checks.
	echo -e "${FBLUE}▶ lockstep failure-path tests${FRESET}"
	# Each ci-*-lockstep target only proves itself on the happy path; if a
	# future edit weakens the regex / predicate (e.g. fattens the alpine
	# shape check, drops the row-0 invariant), the lockstep silently passes.
	# This harness mutates throwaway checkouts to inject the violation
	# the lockstep is supposed to catch and asserts the recipe still fails
	# with the documented error annotation.
	./tests/test-lockstep.sh

ci-shared-scripts-tests: .logo ## Failure-path tests for the scripts under scripts/ and the parallel runner.
	echo -e "${FBLUE}▶ shared-script failure-path tests${FRESET}"
	# The four workflow-extracted scripts (check-docker-hub-minor.sh,
	# file-bump-issue.sh, probe-php-digests.sh,
	# batch-bump-webtrees-versions.sh) carry defensive branches that only
	# fire under specific Docker Hub / gh-CLI / docker-buildx failure
	# modes. This harness mocks curl/gh/docker/git via a PATH-shimmed stub
	# directory and asserts each branch emits the documented annotation
	# and exit code. Without it, a future refactor removing `|| true`
	# after grep, the `// empty` jq guard, a `[ -n ... ] || exit 1`
	# self-test, or the ALLOW_MISSING_PIN downgrade would ship green.
	./tests/test-shared-scripts.sh

ci-launchers-tests: .logo ## Behaviour tests for upgrade and scripts/configuration.
	echo -e "${FBLUE}▶ operator-launcher tests${FRESET}"
	# Pins the fixes of the operator launchers: scripts/configuration's sed-escaping +
	# required-var validation, the composer-* APP_DIR guard and the
	# upgrade launcher's refusal to touch Docker or fetch an installer. A
	# regression in any of these, such as dropping the escape or letting
	# the upgrade launcher reach Docker, fails a test here instead of
	# silently mis-serving operators.
	./tests/test-launchers.sh

ci-webtrees-script: .logo ## Tests backup, restore and update with a stand-in for docker.
	echo -e "${FBLUE}▶ webtrees script tests${FRESET}"
	./tests/test-webtrees-script.sh

ci-install: .logo ## Tests the installer with a stand-in for docker.
	echo -e "${FBLUE}▶ installer tests${FRESET}"
	./tests/test-install.sh

ci-hadolint: .logo ## Lints the Dockerfiles.
	echo -e "${FBLUE}▶ hadolint (Dockerfile)${FRESET}"
	# Failure threshold: warning. Any new DL/SC finding above info level
	# fails CI. Existing exemptions live as inline `# hadolint ignore=…`
	# directives with a rationale comment above each one.
	$(CI_RUN_HADOLINT) hadolint --failure-threshold warning - < Dockerfile
	echo -e "${FBLUE}▶ hadolint (installer/Dockerfile)${FRESET}"
	$(CI_RUN_HADOLINT) hadolint --failure-threshold warning - < installer/Dockerfile
