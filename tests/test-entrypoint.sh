#!/usr/bin/env bash
#
# Integration tests for rootfs/docker-entrypoint.sh — specifically the
# setup_webtrees_dist state machine that seeds /var/www/html on first run.
#
# Each test sets up controlled volume state inside an ephemeral docker
# volume, runs the entrypoint, and asserts on exit code + log output.
#
# Usage:
#   ./tests/test-entrypoint.sh                              # uses default image
#   TEST_IMAGE=ghcr.io/magicsunday/webtrees-php:8.5 ./tests/test-entrypoint.sh
#
# Exit codes:
#   0  all tests passed
#   1  at least one test failed

set -o errexit -o nounset -o pipefail

IMAGE="${TEST_IMAGE:-ghcr.io/magicsunday/webtrees-php:8.5}"

# Source-tree entrypoint, bind-mounted by the tests that check the entrypoint
# of this tree. The other tests run the entrypoint of the image as it is.
ENTRYPOINT_SRC="$(cd "$(dirname "$0")/.." && pwd)/rootfs/docker-entrypoint.sh"
FRONT_CONTROLLER_SRC="$(cd "$(dirname "$0")/.." && pwd)/setup/public/index.php"

# Env vars setup_php needs to find — keeps the test focused on the seed
# state machine rather than tripping over unrelated configuration paths.
PHP_ENV=(
    -e PHP_MAX_EXECUTION_TIME=30
    -e PHP_MAX_INPUT_VARS=1000
    -e PHP_MEMORY_LIMIT=128M
)

pass=0
fail=0
results=()

# Track every named volume we create so the EXIT trap can sweep stragglers
# even when a test fails before its explicit vol_rm.
TRACKED_VOLS=()

# Unique per run, so parallel runs do not replace each other's image. Set here,
# because build_stub_image runs in a command substitution and the EXIT trap
# would not see it.
STUB_IMAGE="webtrees-bootstrap-stub:run-$$-$RANDOM"

cleanup() {
    local v
    for v in "${TRACKED_VOLS[@]}"; do
        docker volume rm "$v" >/dev/null 2>&1 || true
    done
    docker image rm "$STUB_IMAGE" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Assign the created volume to the caller's variable. Keep the helper in
# the current shell so TRACKED_VOLS is visible to the EXIT trap.
mk_vol() {
    local output_var=$1 created_volume
    created_volume=$(docker volume create) || return 1
    [[ -n "$created_volume" ]] || return 1
    TRACKED_VOLS+=("$created_volume")
    printf -v "$output_var" '%s' "$created_volume"
}

# Record an mk_vol failure as a test failure and return non-zero so the
# caller can short-circuit. Used as `mk_vol vol || vol_create_failed "$name" || return`.
vol_create_failed() {
    results+=("FAIL  $1 — docker volume create returned non-zero or empty name")
    fail=$((fail + 1))
    return 1
}

# Run a shell command inside a fresh container with the volume bind-mounted
# at /v, bypassing the image entrypoint (so we can prepare state without
# triggering the entrypoint logic under test).
vol_prep() {
    local vol="$1" cmd="$2"
    docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" -c "$cmd" >/dev/null
}

vol_rm() {
    docker volume rm "$1" >/dev/null 2>&1 || true
}

# Run the entrypoint inside a container and capture exit + output.
# Args:
#   $1 — test name
#   $2 — extra args (space-separated string, e.g. "-v vol:/var/www -e WEBTREES_AUTO_SEED=true")
#   $3 — expected exit code
#   $4 — required output pattern (extended regex), or empty to skip output check
#   $5 — forbidden output pattern, or empty to skip
run_entrypoint_test() {
    local name="$1" extra="$2" want_exit="$3" want_pat="$4" forbid_pat="$5"
    local actual_exit actual_output

    set +e
    # shellcheck disable=SC2086  # intentional word-split on $extra
    actual_output=$(docker run --rm --entrypoint=/bin/bash $extra "${PHP_ENV[@]}" "$IMAGE" -c '/docker-entrypoint.sh true' 2>&1)
    actual_exit=$?
    set -e

    if [[ "$actual_exit" != "$want_exit" ]]; then
        results+=("FAIL  $name — exit $actual_exit, want $want_exit")
        results+=("      output:")
        while IFS= read -r line; do
            results+=("        $line")
        done <<<"$actual_output"
        fail=$((fail + 1))
        return
    fi

    if [[ -n "$want_pat" ]] && ! grep -qE "$want_pat" <<<"$actual_output"; then
        results+=("FAIL  $name — output missing /$want_pat/")
        results+=("      got: $(head -3 <<<"$actual_output" | tr '\n' '|')")
        fail=$((fail + 1))
        return
    fi

    if [[ -n "$forbid_pat" ]] && grep -qE "$forbid_pat" <<<"$actual_output"; then
        results+=("FAIL  $name — output unexpectedly contains /$forbid_pat/")
        fail=$((fail + 1))
        return
    fi

    results+=("PASS  $name")
    pass=$((pass + 1))
}

# Helper: read a path from a volume, echo its content.
vol_cat() {
    local vol="$1" path="$2"
    docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" -c "cat /v/$path 2>/dev/null || true"
}

# Build an ephemeral image with a php stub that records argv and exits 0,
# except for the admin lookup.
# Used by bootstrap-hook tests to exercise the entrypoint's decision logic
# without needing a real DB connection.
build_stub_image() {
    # Use a heredoc'd Dockerfile via `docker build -`. The image is identical
    # to $IMAGE except /usr/local/bin/php logs args to /var/www/html/.bootstrap-stub.log
    # (inside the volume mount point so tests can inspect via vol_cat) and
    # returns 0. When the volume holds .plant-marker-link, it also links the
    # bootstrap marker to planted-target, like a link that appears during the run.
    # The admin lookup exits with WT_TEST_USER_LOOKUP_RC, by default 3 for a
    # missing user.
    docker build -t "$STUB_IMAGE" --build-arg "BASE_IMAGE=$IMAGE" - >/dev/null <<'EOF'
ARG BASE_IMAGE
FROM ${BASE_IMAGE}
RUN if [ -f /usr/local/bin/php ]; then mv /usr/local/bin/php /usr/local/bin/php.real; fi && \
    printf '%s\n' \
        '#!/bin/sh' \
        'echo "PHP-STUB $*" >> /var/www/html/.bootstrap-stub.log 2>/dev/null || true' \
        '[ -e /var/www/html/.plant-marker-link ] && ln -s planted-target /var/www/html/.webtrees-bootstrapped 2>/dev/null && : > /var/www/html/.marker-link-planted' \
        'case "$*" in *findByUserName*) exit "${WT_TEST_USER_LOOKUP_RC:-3}";; esac' \
        'exit 0' \
        > /usr/local/bin/php && \
    chmod +x /usr/local/bin/php
EOF
    printf '%s' "$STUB_IMAGE"
}

#
# State 1: AUTO_SEED unset → skip
#
test_state_1_auto_seed_unset() {
    run_entrypoint_test \
        "state 1: AUTO_SEED unset → skip" \
        "--tmpfs /var/www:exec,uid=82,gid=82" \
        0 \
        "" \
        "Seeding|unmarked|differs"
}

#
# State 2: AUTO_SEED=true + WEBTREES_VERSION empty → fail fast
#
test_state_2_version_empty() {
    run_entrypoint_test \
        "state 2: AUTO_SEED=true + WEBTREES_VERSION empty → fail fast" \
        "--tmpfs /var/www:exec,uid=82,gid=82 -e WEBTREES_AUTO_SEED=true" \
        1 \
        "WEBTREES_VERSION is empty" \
        ""
}

#
# State 3: AUTO_SEED=true + WEBTREES_VERSION set + empty volume → seed
#
test_state_3_seed_fresh() {
    local vol; mk_vol vol || vol_create_failed "${FUNCNAME[0]}" || return
    run_entrypoint_test \
        "state 3: AUTO_SEED=true + empty volume → seed" \
        "-v $vol:/var/www/html -e WEBTREES_AUTO_SEED=true -e WEBTREES_VERSION=2.2.6" \
        0 \
        "Seeding /var/www/html" \
        ""

    local marker_content; marker_content=$(vol_cat "$vol" ".webtrees-bundled-version")
    if [[ "$marker_content" != "2.2.6" ]]; then
        results+=("FAIL  state 3 (marker check): want '2.2.6', got '$marker_content'")
        fail=$((fail + 1))
    fi

    # The marker is only meaningful if the seed actually populated the tree.
    # Bootstrap wrapper at /var/www/html/public/index.php is tiny so we only
    # require it to exist, not a minimum size.
    local index_size; index_size=$(vol_cat "$vol" "public/index.php" | wc -c)
    if [[ "$index_size" -lt 50 ]]; then
        results+=("FAIL  state 3 (tree check): /var/www/html/public/index.php is missing or empty ($index_size bytes)")
        fail=$((fail + 1))
    fi

    # Composer-installed webtrees must live under vendor/fisharebest/webtrees/.
    if ! docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" -c 'test -d /v/vendor/fisharebest/webtrees'; then
        results+=("FAIL  state 3 (vendor check): vendor/fisharebest/webtrees/ missing in seeded volume")
        fail=$((fail + 1))
    fi
    vol_rm "$vol"
}

#
# State 4: marker matches + tree intact → skip
#
test_state_4_marker_matches() {
    local vol; mk_vol vol || vol_create_failed "${FUNCNAME[0]}" || return
    vol_prep "$vol" 'mkdir -p /v/public && cp -a /opt/webtrees-dist/html/public/. /v/public/ && echo 2.2.6 > /v/.webtrees-bundled-version'
    run_entrypoint_test \
        "state 4: marker matches + tree intact → skip" \
        "-v $vol:/var/www/html -e WEBTREES_AUTO_SEED=true -e WEBTREES_VERSION=2.2.6" \
        0 \
        "" \
        "Seeding|unmarked|differs|missing"
    vol_rm "$vol"
}

#
# State 5: marker absent + tree present (unmarked install) → warn, no clobber
#
test_state_5_unmarked_tree() {
    local vol; mk_vol vol || vol_create_failed "${FUNCNAME[0]}" || return
    vol_prep "$vol" 'mkdir -p /v/public && echo USERDATA > /v/public/index.php'
    run_entrypoint_test \
        "state 5: marker absent + tree present → warn, no clobber" \
        "-v $vol:/var/www/html -e WEBTREES_AUTO_SEED=true -e WEBTREES_VERSION=2.2.6" \
        0 \
        "unmarked webtrees install" \
        "Seeding"

    local preserved; preserved=$(vol_cat "$vol" "public/index.php")
    if [[ "$preserved" != "USERDATA" ]]; then
        results+=("FAIL  state 5 (no-clobber): index.php content changed from USERDATA to '$preserved'")
        fail=$((fail + 1))
    fi
    vol_rm "$vol"
}

#
# State 6: marker mismatch + tree intact → warn, no overwrite, exit 0
#
test_state_6_version_mismatch() {
    local vol; mk_vol vol || vol_create_failed "${FUNCNAME[0]}" || return
    vol_prep "$vol" 'mkdir -p /v/public && cp -a /opt/webtrees-dist/html/public/. /v/public/ && echo 2.2.5 > /v/.webtrees-bundled-version'
    run_entrypoint_test \
        "state 6: marker mismatch + tree intact → warn, exit 0" \
        "-v $vol:/var/www/html -e WEBTREES_AUTO_SEED=true -e WEBTREES_VERSION=2.2.6" \
        0 \
        "differs from installed 2.2.5" \
        "Seeding"

    local preserved; preserved=$(vol_cat "$vol" ".webtrees-bundled-version")
    if [[ "$preserved" != "2.2.5" ]]; then
        results+=("FAIL  state 6 (no-overwrite): marker changed from 2.2.5 to '$preserved'")
        fail=$((fail + 1))
    fi
    vol_rm "$vol"
}

#
# State 7: marker present + tree corrupt (no index.php) → fail fast
#
test_state_7_marker_no_tree() {
    local vol; mk_vol vol || vol_create_failed "${FUNCNAME[0]}" || return
    vol_prep "$vol" 'echo 2.2.6 > /v/.webtrees-bundled-version'
    run_entrypoint_test \
        "state 7: marker present + index.php missing → fail fast" \
        "-v $vol:/var/www/html -e WEBTREES_AUTO_SEED=true -e WEBTREES_VERSION=2.2.6" \
        1 \
        "index.php is missing" \
        ""
    vol_rm "$vol"
}

#
# State 8: empty marker → fail fast
#
test_state_8_empty_marker() {
    local vol; mk_vol vol || vol_create_failed "${FUNCNAME[0]}" || return
    vol_prep "$vol" 'mkdir -p /v/public && cp -a /opt/webtrees-dist/html/public/. /v/public/ && : > /v/.webtrees-bundled-version'
    run_entrypoint_test \
        "state 8: empty marker → fail fast" \
        "-v $vol:/var/www/html -e WEBTREES_AUTO_SEED=true -e WEBTREES_VERSION=2.2.6" \
        1 \
        "Seed marker is empty" \
        ""
    vol_rm "$vol"
}

#
# Image content: upgrade-lock patch applied
#
test_image_upgrade_lock_patch() {
    local out
    out=$(docker run --rm --entrypoint=/bin/sh "$IMAGE" \
        -c 'grep -c "Upgrade-lock: bundled image is immutable" /opt/webtrees-dist/html/vendor/fisharebest/webtrees/app/Services/UpgradeService.php' 2>&1)

    if [[ "$out" == "1" ]]; then
        results+=("PASS  image: upgrade-lock patch applied in UpgradeService.php")
        pass=$((pass + 1))
    else
        results+=("FAIL  image upgrade-lock — grep count: $out (expected 1)")
        fail=$((fail + 1))
    fi
}

#
# Image content: VendorModuleService patch applied
#
test_image_vendor_module_service_patch() {
    local out exit_code
    set +e
    out=$(docker run --rm --entrypoint=/bin/sh "$IMAGE" \
        -c 'test -f /opt/webtrees-dist/html/vendor/fisharebest/webtrees/app/Services/Composer/VendorModuleService.php \
            && grep -q "vendorModules" /opt/webtrees-dist/html/vendor/fisharebest/webtrees/app/Services/ModuleService.php' 2>&1)
    exit_code=$?
    set -e

    if [[ "$exit_code" -eq 0 ]]; then
        results+=("PASS  image: VendorModuleService patch applied")
        pass=$((pass + 1))
    else
        results+=("FAIL  image vendor-module-service — exit=$exit_code, got: $out")
        fail=$((fail + 1))
    fi
}

#
# State 9: chown scope — media bind-mount must not be chowned (host UID preserved)
#
test_state_9_chown_scope() {
    # tmpfs media at uid 999:999, run seed, verify the bind-mounted media
    # path keeps its 999:999 owner while /var/www/html/public ends up www-data:82.
    local out
    out=$(docker run --rm --entrypoint=/bin/bash \
        --tmpfs /var/www/html:exec,uid=82,gid=82 \
        --tmpfs /var/www/html/data/media:exec,uid=999,gid=999 \
        -e WEBTREES_AUTO_SEED=true -e WEBTREES_VERSION=2.2.6 \
        "${PHP_ENV[@]}" "$IMAGE" \
        -c '/docker-entrypoint.sh true && stat -c "media=%u:%g public=$(stat -c %u:%g /var/www/html/public)" /var/www/html/data/media')

    if [[ "$out" != *"media=999:999"* ]]; then
        results+=("FAIL  state 9 (chown scope): media owner changed — got: $out")
        fail=$((fail + 1))
    elif [[ "$out" != *"public=82:82"* ]]; then
        results+=("FAIL  state 9 (chown scope): public owner not www-data — got: $out")
        fail=$((fail + 1))
    else
        results+=("PASS  state 9: chown of /var/www/html scoped, media bind-mount untouched")
        pass=$((pass + 1))
    fi
}

#
# Image content: DATA_DIR symlink redirects webtrees vendor → /var/www/html/data
#
test_image_data_symlink() {
    local out exit_code
    set +e
    out=$(docker run --rm --entrypoint=/bin/sh "$IMAGE" \
        -c 'test -L /opt/webtrees-dist/html/vendor/fisharebest/webtrees/data \
            && target=$(readlink /opt/webtrees-dist/html/vendor/fisharebest/webtrees/data) \
            && [ "$target" = "../../../data" ] \
            && test -f /opt/webtrees-dist/html/data/.htaccess' 2>&1)
    exit_code=$?
    set -e

    if [[ "$exit_code" -eq 0 ]]; then
        results+=("PASS  image: vendor/.../data → ../../../data symlink, html/data populated")
        pass=$((pass + 1))
    else
        results+=("FAIL  image data-symlink — exit=$exit_code, got: $out")
        fail=$((fail + 1))
    fi
}

#
# _FILE secret pattern: FOO_FILE=/path → expand to FOO=$(cat /path), unset FOO_FILE
#
test_file_secrets_resolve() {
    # Use a temp file passed in via tmpfs/copy.
    local out
    out=$(docker run --rm --entrypoint=/bin/bash \
        --tmpfs /var/www:exec,uid=82,gid=82 \
        "${PHP_ENV[@]}" "$IMAGE" \
        -c 'mkdir -p /run/secrets && echo "supersecret" > /run/secrets/db && export MARIADB_PASSWORD_FILE=/run/secrets/db && /docker-entrypoint.sh sh -c "echo MARIADB_PASSWORD=\$MARIADB_PASSWORD MARIADB_PASSWORD_FILE=\${MARIADB_PASSWORD_FILE:-unset}"' 2>&1)

    if [[ "$out" == *"MARIADB_PASSWORD=supersecret"* ]] && [[ "$out" == *"MARIADB_PASSWORD_FILE=unset"* ]]; then
        results+=("PASS  file-secrets: FOO_FILE expanded to FOO and FOO_FILE unset")
        pass=$((pass + 1))
    else
        results+=("FAIL  file-secrets — got: $out")
        fail=$((fail + 1))
    fi
}

#
# _FILE secret pattern: COMPOSE_FILE meta-var is skipped (regression guard)
#
test_file_secrets_skips_compose_file() {
    local out exit_code
    set +e
    out=$(docker run --rm --entrypoint=/bin/bash \
        --tmpfs /var/www:exec,uid=82,gid=82 \
        -e COMPOSE_FILE=compose.yaml:compose.publish.yaml \
        "${PHP_ENV[@]}" "$IMAGE" \
        -c '/docker-entrypoint.sh true' 2>&1)
    exit_code=$?
    set -e

    if [[ "$exit_code" -eq 0 ]] && ! grep -q "does not exist" <<<"$out"; then
        results+=("PASS  file-secrets: COMPOSE_FILE is not treated as a secret reference")
        pass=$((pass + 1))
    else
        results+=("FAIL  file-secrets COMPOSE_FILE skip — exit=$exit_code, got: $(head -3 <<<"$out" | tr '\n' '|')")
        fail=$((fail + 1))
    fi
}

#
# _FILE secret pattern: non-absolute values are skipped (defense-in-depth)
#
test_file_secrets_skips_relative_paths() {
    local out exit_code
    set +e
    out=$(docker run --rm --entrypoint=/bin/bash \
        --tmpfs /var/www:exec,uid=82,gid=82 \
        -e SOMETHING_FILE=relative/value \
        "${PHP_ENV[@]}" "$IMAGE" \
        -c '/docker-entrypoint.sh true' 2>&1)
    exit_code=$?
    set -e

    if [[ "$exit_code" -eq 0 ]] && ! grep -q "does not exist" <<<"$out"; then
        results+=("PASS  file-secrets: relative-path values are skipped")
        pass=$((pass + 1))
    else
        results+=("FAIL  file-secrets relative skip — exit=$exit_code, got: $(head -3 <<<"$out" | tr '\n' '|')")
        fail=$((fail + 1))
    fi
}

#
# _FILE secret pattern: missing file → fail fast
#
test_file_secrets_missing() {
    assert_invalid_secret_file /run/secrets/nonexistent missing "the file does not exist"
}

test_file_secrets_rejects_directory_or_read_failure() {
    assert_invalid_secret_file /run/secrets/not-a-file directory "is not a regular file"
    assert_invalid_secret_file /run/secrets/failing failed-read "Failed to read the file referenced by MARIADB_PASSWORD_FILE"
}

assert_invalid_secret_file() {
    local path="$1" fixture="$2" message="$3"
    local out exit_code
    set +e
    # shellcheck disable=SC2016  # fixture variables are evaluated by the container shell
    out=$(docker run --rm --entrypoint=/bin/bash \
        --tmpfs /var/www:exec,uid=82,gid=82 \
        -v "$ENTRYPOINT_SRC:/docker-entrypoint.sh:ro" \
        -e "MARIADB_PASSWORD_FILE=$path" \
        "${PHP_ENV[@]}" "$IMAGE" \
        -c 'set -e
            case "$1" in
                directory) mkdir -p /run/secrets/not-a-file ;;
                failed-read)
                    mkdir -p /run/secrets
                    printf "fixture\n" > /run/secrets/failing
                    cat() {
                        if [[ "${*: -1}" == /run/secrets/failing ]]; then
                            return 1
                        fi
                        command cat "$@"
                    }
                    export -f cat
                    ;;
            esac
            /docker-entrypoint.sh echo REACHED_COMMAND' test "$fixture" 2>&1)
    exit_code=$?
    set -e

    if [[ "$exit_code" -eq 1 ]] && grep -qF "$message" <<<"$out" && ! grep -qF REACHED_COMMAND <<<"$out"; then
        results+=("PASS  file-secrets: $path refused before starting command")
        pass=$((pass + 1))
    else
        results+=("FAIL  file-secrets $path — exit=$exit_code, got: $(head -3 <<<"$out" | tr '\n' '|')")
        fail=$((fail + 1))
    fi
}

# ============================================================================
# Bootstrap-Hook tests (setup_webtrees_bootstrap)
# ============================================================================

# Pre-seed a volume so the seed state machine passes and the bootstrap
# function reaches its decision branches.
bootstrap_prep_volume() {
    local vol="$1"
    # Pre-create the stub-log world-writable so the php stub can append
    # to it from `su www-data` (volume root is 755 owned by root).
    # A seeded data/ belongs to www-data, which writes the SQLite file into it.
    vol_prep "$vol" 'mkdir -p /v/public /v/data && chown www-data:www-data /v/data && \
        echo "2.2.6" > /v/.webtrees-bundled-version && \
        touch /v/public/index.php && \
        touch /v/data/.htaccess && \
        touch /v/.bootstrap-stub.log && \
        chmod 666 /v/.bootstrap-stub.log'
}

# Runs the headless bootstrap of the source-tree entrypoint against the php
# stub and returns its status. Extra arguments are passed to `docker run` and
# win over the defaults (for example `-e NAME=value`).
run_bootstrap_stub() {
    local vol="$1" stub="$2"
    shift 2

    docker run --rm \
        -v "$vol:/var/www/html" \
        -v "$ENTRYPOINT_SRC:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_ADMIN_USER=admin \
        -e WT_ADMIN_EMAIL=admin@example.org \
        -e WT_ADMIN_PASSWORD=test1234 \
        -e MARIADB_HOST=db \
        -e MARIADB_USER=webtrees \
        -e MARIADB_DATABASE=webtrees \
        -e MARIADB_PASSWORD=webtrees \
        "$@" \
        "${PHP_ENV[@]}" \
        --entrypoint=/docker-entrypoint.sh \
        "$stub" \
        true
}

# Runs the bootstrap like run_bootstrap_stub and prints the argv log of the stub.
bootstrap_stub_log() {
    run_bootstrap_stub "$@" >/dev/null 2>&1 || true
    vol_cat "$1" .bootstrap-stub.log
}

test_bootstrap_noop_without_admin_user() {
    local name="bootstrap: no-op when WT_ADMIN_USER unset"
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"

    local out exit_code
    set +e
    out=$(docker run --rm \
        -v "$vol:/var/www/html" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        "${PHP_ENV[@]}" \
        --entrypoint=/docker-entrypoint.sh \
        "$stub" \
        php-fpm -t 2>&1)
    exit_code=$?
    set -e

    # The php-fpm -t invocation will exit 0 once the entrypoint completes.
    # If the bootstrap-hook had run, the stub would have logged something.
    local stub_calls
    stub_calls=$(docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" \
        -c 'cat /v/.bootstrap-stub.log 2>/dev/null | wc -l')

    if [[ "$stub_calls" -eq 0 ]] && ! grep -qi "bootstrap" <<<"$out"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — stub_calls=$stub_calls, output had 'bootstrap': $(echo "$out" | grep -ci bootstrap)")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_fails_without_password() {
    local name="bootstrap: fails when WT_ADMIN_USER set but password missing"
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"

    local out exit_code
    set +e
    out=$(docker run --rm \
        -v "$vol:/var/www/html" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_ADMIN_USER=admin \
        "${PHP_ENV[@]}" \
        --entrypoint=/docker-entrypoint.sh \
        "$stub" \
        php-fpm -t 2>&1)
    exit_code=$?
    set -e

    if [[ "$exit_code" -ne 0 ]] && grep -q "WT_ADMIN_PASSWORD is empty" <<<"$out"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — expected non-zero exit + 'WT_ADMIN_PASSWORD is empty', got exit=$exit_code, output=$(echo "$out" | tail -5)")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_sets_marker_on_success() {
    local name="bootstrap: marker file of root present after successful run"
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"

    run_bootstrap_stub "$vol" "$stub" >/dev/null 2>&1 || true

    local marker_owner
    marker_owner=$(docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" \
        -c '[ -f /v/.webtrees-bootstrapped ] && stat -c %u /v/.webtrees-bootstrapped || echo none')

    if [[ "$marker_owner" == "0" ]]; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — expected a marker of uid 0, got: $marker_owner")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_single_quote_in_password_is_safe() {
    local name="bootstrap: literal apostrophe in password reaches php verbatim"
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"

    # A value pasted into a single-quoted command body would end that body at
    # the apostrophe and let the rest run as shell code.
    local pw="ab'cd1234"
    # grep -F keeps the apostrophe out of any regex interpretation.
    local got
    got=$(bootstrap_stub_log "$vol" "$stub" \
        -e WT_ADMIN_PASSWORD="$pw" -e MARIADB_PASSWORD="$pw")

    if grep -qF -- "--password=$pw" <<<"$got" \
        && grep -qF -- "--dbpass=$pw" <<<"$got"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — apostrophe-bearing password not seen verbatim in php argv")
        results+=("      log tail:")
        printf '%s\n' "$got" | tail -10 | sed 's/^/        /' \
            | while IFS= read -r line; do results+=("$line"); done
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_respects_marker_on_second_run() {
    local name="bootstrap: skips when marker already exists"
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"
    # Pre-set the marker so the hook should skip everything
    vol_prep "$vol" 'echo > /v/.webtrees-bootstrapped'

    run_bootstrap_stub "$vol" "$stub" >/dev/null 2>&1 || true

    local stub_calls
    stub_calls=$(docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" \
        -c 'cat /v/.bootstrap-stub.log 2>/dev/null | wc -l')

    if [[ "$stub_calls" -eq 0 ]]; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — bootstrap stubbed-php was called $stub_calls times despite marker")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_refuses_linked_marker() {
    local name="bootstrap: a symlinked marker stops the start"
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"
    vol_prep "$vol" 'ln -s planted-target /v/.webtrees-bootstrapped'

    local status=0 output
    output=$(run_bootstrap_stub "$vol" "$stub" 2>&1) || status=$?

    local got
    got=$(docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" \
        -c '[ -e /v/planted-target ] && echo created; wc -l < /v/.bootstrap-stub.log')

    if [[ "$status" -ne 0 && "$got" == 0 && "$output" == *"is a symlink"* ]]; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name, exit $status, target and stub calls: ${got//$'\n'/ }")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_replaces_marker_linked_during_run() {
    local name="bootstrap: a marker linked while the bootstrap runs is replaced, not followed"
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"
    # The stub php runs as www-data between the check and the marker write,
    # so the volume root has to be writable for it.
    vol_prep "$vol" 'chmod 777 /v && touch /v/.plant-marker-link && mkfifo /v/planted-target'

    # A write through the link to the FIFO would block, so the run is bounded.
    local status=0
    timeout -k 10 120 docker run --rm --name "wt-linked-marker-$$" \
        -v "$vol:/var/www/html" \
        -v "$ENTRYPOINT_SRC:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_ADMIN_USER=admin \
        -e WT_ADMIN_PASSWORD=test1234 \
        -e MARIADB_HOST=db \
        -e MARIADB_USER=webtrees \
        -e MARIADB_DATABASE=webtrees \
        -e MARIADB_PASSWORD=webtrees \
        "${PHP_ENV[@]}" \
        --entrypoint=/docker-entrypoint.sh \
        "$stub" \
        true >/dev/null 2>&1 || status=$?
    # A killed client leaves its container behind.
    docker rm -f "wt-linked-marker-$$" >/dev/null 2>&1 || true

    local got
    got=$(docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" \
        -c '[ -e /v/.marker-link-planted ] && [ -f /v/.webtrees-bootstrapped ] && [ ! -L /v/.webtrees-bootstrapped ] && echo replaced') || true

    if [[ "$status" -eq 0 && "$got" == replaced ]]; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name, exit $status, ${got:-no planted link or no regular marker}")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_fails_without_marker() {
    local name="bootstrap: a failed marker write stops the start"
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"
    vol_prep "$vol" 'mkdir /v/.webtrees-bootstrapped'

    local status=0 output
    output=$(run_bootstrap_stub "$vol" "$stub" 2>&1) || status=$?

    local left
    left=$(docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" \
        -c 'find /v -name ".webtrees-bootstrapped*" ! -type d')

    if [[ "$status" -ne 0 && -z "$left" && "$output" == *"Cannot create marker"* ]]; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name, exit $status, files left: ${left:-none}")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

# Runs the bootstrap with the given `docker run` arguments and compares the
# rewrite flags in the argv log of the stub with the expected one, or with none.
assert_bootstrap_rewrite_flag() {
    local name="$1" expected="$2"
    shift 2
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"

    local log flags
    log=$(bootstrap_stub_log "$vol" "$stub" "$@")
    flags=$(tr ' ' '\n' <<<"$log" | grep -xE -- '--(no-)?rewrite-urls') || true

    if grep -q 'config-ini' <<<"$log" && [[ "$flags" == "$expected" ]]; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name, flags: ${flags:-none}, log=$(head -3 <<<"$log")")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_pretty_urls_flag_propagates() {
    assert_bootstrap_rewrite_flag \
        "bootstrap: WEBTREES_REWRITE_URLS=1 forwards --rewrite-urls" \
        --rewrite-urls -e WEBTREES_REWRITE_URLS=1
}

test_bootstrap_pretty_urls_off_passes_no_rewrite_urls() {
    assert_bootstrap_rewrite_flag \
        "bootstrap: WEBTREES_REWRITE_URLS=0 forwards --no-rewrite-urls" \
        --no-rewrite-urls -e WEBTREES_REWRITE_URLS=0
}

test_bootstrap_pretty_urls_accepts_lowercase_true_alias() {
    assert_bootstrap_rewrite_flag \
        "bootstrap: WEBTREES_REWRITE_URLS=true forwards --rewrite-urls" \
        --rewrite-urls -e WEBTREES_REWRITE_URLS=true
}

test_bootstrap_pretty_urls_unknown_value_falls_through() {
    assert_bootstrap_rewrite_flag \
        "bootstrap: WEBTREES_REWRITE_URLS=yes (unknown) falls through with no flag" \
        "" -e WEBTREES_REWRITE_URLS=yes
}

test_bootstrap_pretty_urls_unset_omits_flag() {
    assert_bootstrap_rewrite_flag \
        "bootstrap: WEBTREES_REWRITE_URLS unset keeps config-ini default" ""
}

test_bootstrap_base_url_forwards_flag() {
    local name="bootstrap: WEBTREES_BASE_URL forwards --base-url to config-ini"
    local vol stub log
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"

    log=$(bootstrap_stub_log "$vol" "$stub" -e WEBTREES_BASE_URL=https://wt.example.com)

    if grep -q 'config-ini' <<<"$log" \
        && grep -qE -- '(^| )--base-url=https://wt\.example\.com( |$)' <<<"$log"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — --base-url not in config-ini argv, log=$(head -3 <<<"$log")")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_base_url_forwards_flag_sqlite() {
    local name="bootstrap: WEBTREES_BASE_URL forwards --base-url on the SQLite branch"
    local vol stub log
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"

    log=$(bootstrap_stub_log "$vol" "$stub" \
        -e SQLITE_DBNAME=webtrees \
        -e WEBTREES_BASE_URL=https://wt.example.com)

    if grep -qE -- '(^| )--dbtype=sqlite( |$)' <<<"$log" \
        && grep -qE -- '(^| )--base-url=https://wt\.example\.com( |$)' <<<"$log"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — --base-url not in the sqlite config-ini argv, log=$(head -3 <<<"$log")")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_base_url_unset_omits_flag() {
    local name="bootstrap: WEBTREES_BASE_URL unset keeps config-ini default"
    local vol stub log
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"

    log=$(bootstrap_stub_log "$vol" "$stub")

    if grep -q 'config-ini' <<<"$log" \
        && ! grep -qE -- '--base-url' <<<"$log"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — base-url flag leaked despite WEBTREES_BASE_URL unset, log=$(head -3 <<<"$log")")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_base_url_without_scheme_is_rejected() {
    local name="bootstrap: WEBTREES_BASE_URL without http(s) scheme stops before config-ini"
    local vol stub log
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"

    log=$(bootstrap_stub_log "$vol" "$stub" -e WEBTREES_BASE_URL=wt.example.com)

    if ! grep -q 'config-ini' <<<"$log"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — config-ini ran despite a malformed WEBTREES_BASE_URL, log=$(head -3 <<<"$log")")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

# SMTP tests (#43). The happy-path that writes into site_setting needs
# a running database + a seeded /var/www/html — those land in the smoke
# matrix (build.yml), not in this fast suite. Here we cover the cheap
# no-DB-required paths: no-op-when-unset and pre-DB-call input
# validation.

test_smtp_prefs_noop_when_unset() {
    local name="smtp: WT_SMTP_HOST unset → setup_smtp_prefs is a no-op"
    # Bind-mount the source entrypoint so we exercise setup_smtp_prefs
    # (not the previously-baked setup_mail/msmtp path). Once the next
    # tagged image carries setup_smtp_prefs the overlay can drop.
    local out
    out=$(docker run --rm \
        --tmpfs /var/www:exec,uid=82,gid=82 \
        -v "${ENTRYPOINT_SRC}:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$IMAGE" \
        -c '/docker-entrypoint.sh true 2>&1 | grep -i "Configuring webtrees SMTP" || true' 2>&1)

    if [[ -z "$out" ]]; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — entrypoint logged SMTP activity despite WT_SMTP_HOST unset")
        results+=("      output: $(head -3 <<<"$out")")
        fail=$((fail + 1))
    fi
}

test_smtp_prefs_rejects_newline_injection() {
    local name="smtp: newline in WT_SMTP_HOST refuses to write site_setting"

    set +e
    local out
    out=$(docker run --rm \
        --tmpfs /var/www:exec,uid=82,gid=82 \
        -v "${ENTRYPOINT_SRC}:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_SMTP_HOST=$'evil.tld\nSMTP_HOST attacker.example.org' \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$IMAGE" \
        -c '/docker-entrypoint.sh true 2>&1; echo "exit=$?"' 2>&1)
    set -e

    # Container must exit non-zero AND log the control-char refusal.
    if grep -q '^exit=1$' <<<"$out" && grep -q 'control characters' <<<"$out"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — control-char gate did not refuse the value")
        results+=("      output: $(head -10 <<<"$out")")
        fail=$((fail + 1))
    fi
}

test_smtp_prefs_rejects_malformed_port() {
    assert_smtp_port smtp "not numeric"
    assert_smtp_port 0 "must be between 1 and 65535"
    assert_smtp_port 65536 "must be between 1 and 65535"
    assert_smtp_port 18446744073709551617 "must be between 1 and 65535"
}

# The container holds no webtrees, so a port that passes the validation ends at
# the check for the launcher.
test_smtp_prefs_accepts_highest_port() {
    assert_smtp_port 00065535 "launcher missing"
}

assert_smtp_port() {
    local port="$1" message="$2"
    local name="smtp: WT_SMTP_PORT=$port ends with '$message'"

    set +e
    local out
    out=$(docker run --rm \
        --tmpfs /var/www:exec,uid=82,gid=82 \
        -v "${ENTRYPOINT_SRC}:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_SMTP_HOST=relay.example.org \
        -e "WT_SMTP_PORT=$port" \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$IMAGE" \
        -c '/docker-entrypoint.sh true 2>&1; echo "exit=$?"' 2>&1)
    set -e

    if grep -q '^exit=1$' <<<"$out" && grep -qF "$message" <<<"$out"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name")
        results+=("      output: $(head -10 <<<"$out")")
        fail=$((fail + 1))
    fi
}

test_smtp_prefs_rejects_whitespace_only_host() {
    local name="smtp: whitespace-only WT_SMTP_HOST refuses to write site_setting"

    set +e
    local out
    out=$(docker run --rm \
        --tmpfs /var/www:exec,uid=82,gid=82 \
        -v "${ENTRYPOINT_SRC}:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_SMTP_HOST=$'\t  ' \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$IMAGE" \
        -c '/docker-entrypoint.sh true 2>&1; echo "exit=$?"' 2>&1)
    set -e

    if grep -q '^exit=1$' <<<"$out" && grep -q 'whitespace-only\|control characters' <<<"$out"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — whitespace-only host should refuse")
        results+=("      output: $(head -10 <<<"$out")")
        fail=$((fail + 1))
    fi
}

test_smtp_prefs_rejects_auth_user_without_password() {
    local name="smtp: WT_SMTP_AUTH_USER set + AUTH_PASSWORD empty refuses (half-configured auth)"

    # Use a stubbed CLI so an attempted write is detectable without a database.
    local vol stub calls
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"
    vol_prep "$vol" 'touch /v/data/config.ini.php'

    set +e
    local out
    out=$(docker run --rm \
        -v "$vol:/var/www/html" \
        -v "${ENTRYPOINT_SRC}:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_SMTP_HOST=relay.example.org \
        -e WT_SMTP_AUTH_USER=alice \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$stub" \
        -c '/docker-entrypoint.sh true 2>&1; echo "exit=$?"' 2>&1)
    set -e

    calls=$(vol_cat "$vol" ".bootstrap-stub.log")
    if grep -q '^exit=1$' <<<"$out" \
        && grep -q 'half-configured SMTP auth' <<<"$out" \
        && ! grep -q 'site-setting' <<<"$calls"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — AUTH_USER+no-password should refuse loud")
        results+=("      output: $(head -10 <<<"$out")")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_smtp_prefs_skips_when_db_not_initialised() {
    local name="smtp: WT_SMTP_HOST set + config.ini.php absent → warn + skip (browser-setup install)"

    # The validation block all passes; launcher exists (we tmpfs /var/www
    # and the launcher won't exist there either, so we have to fake it).
    # Mount a fake /var/www with the launcher present but config.ini.php
    # absent — this is the browser-setup case the new presence check
    # protects against.
    local vol
    mk_vol vol || vol_create_failed "$name" || return
    docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" \
        -c 'mkdir -p /v/public && touch /v/public/index.php' >/dev/null

    set +e
    local out
    out=$(docker run --rm \
        -v "$vol:/var/www/html" \
        -v "${ENTRYPOINT_SRC}:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_SMTP_HOST=relay.example.org \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$IMAGE" \
        -c '/docker-entrypoint.sh true 2>&1; echo "exit=$?"' 2>&1)
    set -e

    # Expect exit 0 + the "DB not initialised yet" warning so the
    # container still boots and the operator can finish setup via the
    # browser wizard.
    if grep -q '^exit=0$' <<<"$out" && grep -q 'DB not initialised yet' <<<"$out"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — should warn + skip rather than crash boot")
        results+=("      output: $(head -10 <<<"$out")")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_smtp_prefs_rejects_invalid_ssl_mode() {
    local name="smtp: WT_SMTP_SSL invalid value refuses to write site_setting"

    set +e
    local out
    out=$(docker run --rm \
        --tmpfs /var/www:exec,uid=82,gid=82 \
        -v "${ENTRYPOINT_SRC}:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_SMTP_HOST=relay.example.org \
        -e WT_SMTP_SSL=garbage \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$IMAGE" \
        -c '/docker-entrypoint.sh true 2>&1; echo "exit=$?"' 2>&1)
    set -e

    if grep -q '^exit=1$' <<<"$out" && grep -q "WT_SMTP_SSL" <<<"$out"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — SSL-mode validator did not refuse 'garbage'")
        results+=("      output: $(head -10 <<<"$out")")
        fail=$((fail + 1))
    fi
}


# updateSchema returns a bool, so the seed is a later statement in the same
# php -r process, and the stub log must show that order on one invocation.
test_bootstrap_schema_migration_seeds_default_rows() {
    local name="bootstrap: schema php -r calls seedDatabase after updateSchema"
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"

    local log
    log=$(bootstrap_stub_log "$vol" "$stub")

    # The stub logs each php invocation as a PHP-STUB line followed by the
    # lines of its arguments, and the -r script spans several lines. Both calls
    # have to sit in the same -r invocation, because a second process would not
    # share the bootstrapped container and connection.
    if awk '
        /^PHP-STUB/ { inside = ($0 ~ / -r( |$)/); seen = 0 }
        inside && /->updateSchema\(/ { seen = 1 }
        inside && seen && /->seedDatabase\(\);/ { found = 1 }
        END { exit !found }
    ' <<<"$log"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — seedDatabase did not follow updateSchema in the same php invocation")
        results+=("      log: $(head -3 <<<"$log" | tr '\n' '|')")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

# webtrees 2.1 has no command line, so the headless bootstrap and the SMTP
# setup cannot work on that line. The seed marker names the installed line and
# wins over WEBTREES_VERSION, which only names the line of the image.
assert_bootstrap_refuses_2_1() {
    local name="$1" prep="$2"
    shift 2
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"
    vol_prep "$vol" "$prep"

    local out
    set +e
    out=$(docker run --rm \
        -v "$vol:/var/www/html" \
        -v "$ENTRYPOINT_SRC:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_ADMIN_USER=admin \
        -e WT_ADMIN_PASSWORD=test1234 \
        -e MARIADB_PASSWORD=webtrees \
        "$@" \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$stub" \
        -c '/docker-entrypoint.sh true 2>&1; echo "exit=$?"' 2>&1)
    set -e

    local state
    state=$(docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" \
        -c 'cat /v/.bootstrap-stub.log; ls -a /v')

    if grep -q '^exit=1$' <<<"$out" \
        && grep -q 'headless bootstrap needs webtrees 2.2' <<<"$out" \
        && ! grep -q 'PHP-STUB' <<<"$state" \
        && ! grep -qx '.webtrees-bootstrapped' <<<"$state"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — expected a refusal before any php call, output=$(tail -3 <<<"$out" | tr '\n' '|')")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_refuses_installed_2_1_tree() {
    assert_bootstrap_refuses_2_1 \
        "bootstrap: refuses a volume seeded with webtrees 2.1" \
        'echo "2.1.27" > /v/.webtrees-bundled-version' \
        -e WEBTREES_VERSION=2.2.6
}

test_bootstrap_refuses_unmarked_2_1_image() {
    assert_bootstrap_refuses_2_1 \
        "bootstrap: refuses a 2.1 image on an unmarked volume" \
        'rm /v/.webtrees-bundled-version' \
        -e WEBTREES_VERSION=2.1.27
}

test_smtp_prefs_refuses_2_1() {
    local name="smtp: WT_SMTP_HOST on webtrees 2.1 is refused"
    local vol
    mk_vol vol || vol_create_failed "$name" || return
    # No config.ini.php, as before the setup wizard has run: the refusal must
    # not wait for the setup to be finished.
    vol_prep "$vol" 'mkdir -p /v/public && touch /v/public/index.php && echo "2.1.27" > /v/.webtrees-bundled-version'

    local out
    set +e
    out=$(docker run --rm \
        -v "$vol:/var/www/html" \
        -v "${ENTRYPOINT_SRC}:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_SMTP_HOST=relay.example.org \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$IMAGE" \
        -c '/docker-entrypoint.sh true 2>&1; echo "exit=$?"' 2>&1)
    set -e

    if grep -q '^exit=1$' <<<"$out" && grep -q 'WT_SMTP_HOST needs webtrees 2.2' <<<"$out"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — expected a refusal, output=$(tail -3 <<<"$out" | tr '\n' '|')")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

# A 2.1 container that asks for neither is set up in the browser and has to boot.
test_plain_2_1_tree_boots() {
    local name="boot: a webtrees 2.1 volume starts when nothing needs the command line"
    local vol
    mk_vol vol || vol_create_failed "$name" || return
    # The front controller fails every command line call, as the 2.1 one does,
    # so the start has to get past the SMTP cleanup that still makes one.
    vol_prep "$vol" 'mkdir -p /v/public /v/data && echo "<?php exit(1);" > /v/public/index.php && touch /v/data/config.ini.php && echo "2.1.27" > /v/.webtrees-bundled-version'

    local out
    set +e
    out=$(docker run --rm \
        -v "$vol:/var/www/html" \
        -v "${ENTRYPOINT_SRC}:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$IMAGE" \
        -c '/docker-entrypoint.sh true 2>&1; echo "exit=$?"' 2>&1)
    set -e

    if grep -q '^exit=0$' <<<"$out" && ! grep -q 'needs webtrees 2.2' <<<"$out"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — expected a clean start, output=$(tail -3 <<<"$out" | tr '\n' '|')")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

# Runs the image's front controller against a stand-in for each webtrees line,
# once through the web server SAPI and once on the command line.
assert_front_controller() {
    local name="$1" line="$2" expected_web="$3" expected_cli="$4" expected_error="$5"
    local vol
    mk_vol vol || vol_create_failed "$name" || return
    docker run --rm -i --entrypoint=/bin/sh -v "$vol:/t" -e LINE="$line" "$IMAGE" -c '
        mkdir -p /t/public /t/vendor
        cat > /t/public/index.php
        {
            echo "<?php namespace Fisharebest\\Webtrees; final class Webtrees {"
            if [ "$LINE" = 2.1 ]; then
                echo "public const VERSION = \"2.1.27\";"
                echo "private bool \$booted = false;"
                echo "public function bootstrap(): self { \$this->booted = true; return \$this; }"
                echo "public function httpRequest(): void { echo \$this->booted ? \"web-2.1\" : \"unbooted\"; }"
                echo "public function cliRequest(): void {}"
            else
                echo "public const VERSION = \"2.2.6\";"
                echo "public static function new(): self { return new self(); }"
                echo "public function run(string \$sapi): int { echo \$sapi === \"cli\" ? \"cli-2.2\" : \"web-2.2\"; return 0; }"
            fi
            echo "}"
        } > /t/vendor/autoload.php
    ' < "$FRONT_CONTROLLER_SRC" >/dev/null

    local out
    set +e
    out=$(docker run --rm --entrypoint=/bin/sh -v "$vol:/t:ro" "$IMAGE" -c '
        php -S 127.0.0.1:8099 -t /t/public >/dev/null 2>&1 &
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            web=$(wget -qO- http://127.0.0.1:8099/ 2>/dev/null) && break
            sleep 1
        done
        echo "web=$web"
        cli=$(php /t/public/index.php 2>/tmp/cli-errors)
        echo "cli=$cli rc=$?"
        echo "err=$(cat /tmp/cli-errors)"
    ' 2>&1)
    set -e

    if grep -qx "web=$expected_web" <<<"$out" \
        && grep -qx "cli=$expected_cli" <<<"$out" \
        && grep -qx "err=$expected_error" <<<"$out"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name — got $(tr '\n' '|' <<<"$out")")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_front_controller_serves_2_1() {
    assert_front_controller "front controller: serves webtrees 2.1 and fails its command line" \
        2.1 "web-2.1" " rc=1" "webtrees 2.1 has no command line"
}

test_front_controller_serves_2_2() {
    assert_front_controller "front controller: dispatches webtrees 2.2 through run()" \
        2.2 "web-2.2" "cli-2.2 rc=0" ""
}

# A bootstrap that cannot work stops the container before the given php call and
# writes no marker. Extra arguments are passed to `docker run`.
assert_bootstrap_refused() {
    local name="$1" dbname="$2" prep="$3" message="$4" forbidden="$5"
    shift 5
    local vol stub
    mk_vol vol || vol_create_failed "$name" || return
    stub=$(build_stub_image)
    bootstrap_prep_volume "$vol"
    vol_prep "$vol" "$prep"

    local out
    set +e
    out=$(docker run --rm \
        -v "$vol:/var/www/html" \
        -v "$ENTRYPOINT_SRC:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=false \
        -e ENVIRONMENT=production \
        -e WT_ADMIN_USER=admin \
        -e WT_ADMIN_PASSWORD=test1234 \
        -e SQLITE_DBNAME="$dbname" \
        "$@" \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/sh \
        "$stub" \
        -c '/docker-entrypoint.sh true 2>&1; echo "exit=$?"
            [ -e /var/www/html/.webtrees-bootstrapped ] && echo "marker written"' 2>&1)
    set -e

    local log
    log=$(docker run --rm --entrypoint=/bin/sh -v "$vol:/v" "$IMAGE" \
        -c 'cat /v/.bootstrap-stub.log 2>/dev/null || true')

    if grep -q '^exit=1$' <<<"$out" \
        && grep -q "$message" <<<"$out" \
        && ! grep -q 'marker written' <<<"$out" \
        && ! grep -qE "$forbidden" <<<"$log"; then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name, output=$(tail -3 <<<"$out" | tr '\n' '|')")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

test_bootstrap_sqlite_file_not_creatable() {
    assert_bootstrap_refused \
        "bootstrap: stops when the SQLite file cannot be created" \
        webtrees 'chown root:root /v/data' 'Cannot create the SQLite database file' config-ini
}

test_bootstrap_sqlite_name_with_path() {
    assert_bootstrap_refused \
        "bootstrap: refuses a SQLITE_DBNAME that is a path" \
        ../public/webtrees true 'must be a file name' config-ini
}

test_bootstrap_user_lookup_failure_is_not_a_missing_user() {
    assert_bootstrap_refused \
        "bootstrap: failed admin lookup stops the start and creates no user" \
        webtrees true 'Could not check the existing webtrees admin (exit 2)' 'user --create|user-setting' \
        -e WT_TEST_USER_LOOKUP_RC=2
}

# The bootstrap against the webtrees in the image, on SQLite, so it needs no
# database server. The stand-in of the other bootstrap tests accepts calls that
# webtrees itself refuses. The script runs after the first start with the admin
# "admin". It has wt (webtrees command), accounts (all stored account data, the
# password hash included) and unchanged (compares it with $before).
assert_real_bootstrap() {
    local name="$1" script="$2"
    local vol out
    mk_vol vol || vol_create_failed "$name" || return

    # shellcheck disable=SC2016  # expanded by the shell in the container
    if out=$(docker run --rm \
        -v "$vol:/var/www/html" \
        -v "$ENTRYPOINT_SRC:/docker-entrypoint.sh:ro" \
        -e WEBTREES_AUTO_SEED=true \
        -e WEBTREES_VERSION=2.2.6 \
        -e ENVIRONMENT=production \
        -e SQLITE_DBNAME=webtrees \
        -e WT_ADMIN_USER=admin \
        -e WT_ADMIN_PASSWORD=test-password \
        "${PHP_ENV[@]}" \
        --entrypoint=/bin/bash \
        "$IMAGE" \
        -ec 'marker=/var/www/html/.webtrees-bootstrapped
            wt() { su www-data -s /bin/sh -c "php /var/www/html/public/index.php $*"; }
            accounts() {
                php -r "
                    \$db = new PDO(\"sqlite:/var/www/html/data/webtrees.sqlite\");
                    foreach ([\"wt_user ORDER BY user_id\", \"wt_user_setting ORDER BY user_id, setting_name\"] as \$rows) {
                        foreach (\$db->query(\"SELECT * FROM \" . \$rows, PDO::FETCH_NUM) as \$row) {
                            echo implode(\" \", \$row), PHP_EOL;
                        }
                    }
                "
            }
            unchanged() { diff <(echo "$before") <(accounts); }
            # Leaves the admin as a start does that ends right after the account is stored.
            break_off() {
                for setting in canadmin verified verified_by_admin contactmethod visibleonline; do
                    wt user-setting --delete admin "$setting"
                done
                rm "$marker"
            }
            /docker-entrypoint.sh true
            '"$script" 2>&1); then
        results+=("PASS  $name")
        pass=$((pass + 1))
    else
        results+=("FAIL  $name, output=$(tail -6 <<<"$out" | tr '\n' '|')")
        fail=$((fail + 1))
    fi

    vol_rm "$vol"
}

# The missing settings are the role and those that user --create writes after the
# account and that have no default in webtrees.
test_bootstrap_retry_completes_the_admin() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "bootstrap: a retry completes the admin of a broken start" '
            test "$(stat -c %U /var/www/html/data/webtrees.sqlite)" = www-data
            wt user-list --format=csv | grep -E "^\"1\",\"admin\",\"[^\"]*\",\"[^\"]*\",\"yes\",\"yes\",\"yes\","
            before=$(accounts)
            grep -xF "1 contactmethod messaging2" <<<"$before"
            break_off
            /docker-entrypoint.sh true
            test -f "$marker"
            unchanged'
}

test_bootstrap_retry_can_break_off_too() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "bootstrap: a retry that breaks off is completed by the next start" '
            before=$(accounts)
            break_off
            mv /usr/local/bin/php /usr/local/bin/php.kept
            printf "%s\n" "#!/bin/sh" \
                "case \"\$*\" in *\"user-setting admin contactmethod\"*) exit 1;; esac" \
                "exec /usr/local/bin/php.kept \"\$@\"" >/usr/local/bin/php
            chmod 755 /usr/local/bin/php
            rc=0
            /docker-entrypoint.sh true || rc=$?
            mv -f /usr/local/bin/php.kept /usr/local/bin/php
            test "$rc" -eq 1
            test ! -e "$marker"
            /docker-entrypoint.sh true
            unchanged'
}

# The withdrawn approval shows that the start does not touch the account.
test_bootstrap_keeps_an_existing_admin() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "bootstrap: an existing admin with another password stays unchanged" '
            wt user admin --password=changed-password
            wt user-setting admin verified_by_admin 0
            before=$(accounts)
            rm "$marker"
            /docker-entrypoint.sh true
            test -f "$marker"
            unchanged'
}

# DEFAULT_USER is an internal account that webtrees seeds. "member" has another password.
# The others have the bootstrap password and differ from the account of a broken start
# in one trace of use each. The user page of webtrees stores a cleared box as an empty
# value, which the command line cannot write.
test_bootstrap_refuses_the_name_of_another_account() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "bootstrap: the account of another person does not become admin" '
            for name in member former registered demoted disabled editor; do
                wt user --create "$name" --real-name="$name" --email="$name@example.org" --password=test-password
            done
            wt user member --password=member-password
            wt user-setting former sessiontime 1700000000
            wt user-setting registered reg_timestamp 1700000000
            wt user-setting demoted canadmin 1
            php -r "
                \$db = new PDO(\"sqlite:/var/www/html/data/webtrees.sqlite\");
                \$id = \"(SELECT user_id FROM wt_user WHERE user_name = ?)\";
                \$clear = \$db->prepare(\"UPDATE wt_user_setting SET setting_value = \x27\x27 WHERE user_id = \$id AND setting_name = ?\");
                \$clear->execute([\"demoted\", \"canadmin\"]);
                \$clear->execute([\"disabled\", \"verified_by_admin\"]);
                \$db->prepare(\"INSERT INTO wt_user_gedcom_setting VALUES (\$id, -1, \x27canedit\x27, \x27edit\x27)\")->execute([\"editor\"]);
                echo \$db->query(\"SELECT count(*) FROM wt_user_gedcom_setting\")->fetchColumn(), PHP_EOL;
            " | grep -x 1
            test "$(accounts | grep -cE "^[0-9]+ (canadmin|verified_by_admin) $")" -eq 2
            before=$(accounts)
            rm "$marker"
            for taken in member former registered demoted disabled editor DEFAULT_USER; do
                rc=0
                out=$(WT_ADMIN_USER="$taken" /docker-entrypoint.sh true 2>&1) || rc=$?
                echo "$out"
                test "$rc" -eq 1
                grep -qF "The name '\''$taken'\'' belongs to an account that is no admin" <<<"$out"
                test ! -e "$marker"
                unchanged
            done'
}

# webtrees prints a failed insert together with the password hash.
test_bootstrap_failed_create_keeps_its_output_out_of_the_log() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "bootstrap: a failed user --create does not print the password hash" '
            rm "$marker"
            php -r "(new PDO(\"sqlite:/var/www/html/data/webtrees.sqlite\"))->exec(\"
                CREATE TRIGGER refuse BEFORE INSERT ON wt_user BEGIN SELECT RAISE(ABORT, \x27refused\x27); END\");"
            rc=0
            out=$(WT_ADMIN_USER=second WT_ADMIN_EMAIL=second@example.org /docker-entrypoint.sh true 2>&1) || rc=$?
            test "$rc" -eq 1
            grep -F "user --create failed" <<<"$out"
            if grep -F "\$2y\$" <<<"$out"; then echo "the hash is in the log"; exit 1; fi
            test ! -e "$marker"'
}

test_bootstrap_further_admin_needs_its_own_email() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "bootstrap: a further admin needs an email that no account uses" '
            before=$(accounts)
            rm "$marker"
            rc=0
            out=$(WT_ADMIN_USER=second /docker-entrypoint.sh true 2>&1) || rc=$?
            test "$rc" -eq 1
            grep -F "Set WT_ADMIN_EMAIL to an address that no account uses" <<<"$out"
            test ! -e "$marker"
            unchanged
            WT_ADMIN_USER=second WT_ADMIN_EMAIL=second@example.org /docker-entrypoint.sh true
            test -f "$marker"
            wt user-list --format=csv | grep -E "^\"[0-9]+\",\"second\",\"[^\"]*\",\"second@example.org\",\"yes\",\"yes\",\"yes\","'
}

# Has sql (runs statements), rules (default privacy rules per tree) and drop_defaults,
# which leaves the database and the marker as an image without the seed call did.
# shellcheck disable=SC2016  # expanded by the shell in the container
default_rows_fixture='
            sql() { php -r "\$db = new PDO(\"sqlite:/var/www/html/data/webtrees.sqlite\"); \$db->exec(\$argv[1]);" -- "$1"; }
            rules() {
                php -r "
                    \$db = new PDO(\"sqlite:/var/www/html/data/webtrees.sqlite\");
                    foreach (\$db->query(\"SELECT gedcom_id, count(*) FROM wt_default_resn GROUP BY gedcom_id ORDER BY gedcom_id\", PDO::FETCH_NUM) as \$row) {
                        echo implode(\":\", \$row), \" \";
                    }
                "
            }
            drop_defaults() {
                sql "DELETE FROM wt_default_resn; DELETE FROM wt_gedcom WHERE gedcom_id = -1; DELETE FROM wt_user WHERE user_id = -1"
                : > "$marker"
            }
            '

# The start needs no WT_ADMIN_USER, because the installation is set up already. A tree
# copies the default rules when it is created, so "before" keeps only its own rules.
# Neither of them protects SSN in the whole tree.
test_missing_default_rows_are_added_once() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "default rows: an installation without them gets them once" "$default_rows_fixture"'
            before=$(accounts)
            drop_defaults
            wt tree before --create --title=before
            for rule in "NULL, '\''BIRT'\''" "'\''I1'\'', '\''SSN'\''"; do
                sql "INSERT INTO wt_default_resn (gedcom_id, xref, tag_type, resn) SELECT gedcom_id, $rule, '\''privacy'\'' FROM wt_gedcom WHERE gedcom_name = '\''before'\''"
            done
            rules | grep -E "^[1-9][0-9]*:2 $"
            out=$(env -u WT_ADMIN_USER /docker-entrypoint.sh true 2>&1)
            grep -F "check the privacy page of each tree" <<<"$out"
            unchanged
            rules | grep -E "^-1:5 [0-9]+:2 $"
            wt tree after --create --title=after
            rules | grep -E "^-1:5 [0-9]+:2 [0-9]+:5 $"
            sql "DELETE FROM wt_default_resn"
            out=$(/docker-entrypoint.sh true 2>&1)
            test -z "$(rules)"
            if grep -F "default" <<<"$out"; then exit 1; fi'
}

test_present_default_rows_give_no_warning() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "default rows: a complete installation gets no privacy warning" "$default_rows_fixture"'
            before=$(accounts)
            wt tree complete --create --title=complete
            : > "$marker"
            out=$(/docker-entrypoint.sh true 2>&1)
            if grep -F "privacy page" <<<"$out"; then exit 1; fi
            test -s "$marker"
            rules | grep -E "^-1:5 [0-9]+:5 $"
            unchanged'
}

# An image that seeds can have left an empty marker too, and a seed can break off
# after the first rows. The trees from before still have no rules then.
test_unprotected_tree_is_reported_with_present_default_rows() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "default rows: a tree without rules is reported although the rows exist" "$default_rows_fixture"'
            wt tree before --create --title=before
            sql "DELETE FROM wt_default_resn WHERE gedcom_id > 0"
            test "$(rules)" = "-1:5 "
            wt tree complete --create --title=complete
            : > "$marker"
            out=$(/docker-entrypoint.sh true 2>&1)
            grep -F "check the privacy page of each tree" <<<"$out"
            rules | grep -E "^-1:5 [0-9]+:5 $"'
}

# The browser wizard leaves no marker. With one, a later WT_ADMIN_USER has no effect.
test_default_rows_need_a_marker() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "default rows: an installation without a marker gets none" '
            rm "$marker"
            env -u WT_ADMIN_USER /docker-entrypoint.sh true
            test ! -e "$marker"
            WT_ADMIN_USER=second WT_ADMIN_EMAIL=second@example.org /docker-entrypoint.sh true
            wt user-list --format=csv | grep -E "^\"[0-9]+\",\"second\","'
}

# www-data can write to the autoloader, so the start must never load it as root.
test_default_rows_are_added_as_www_data() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "default rows: the installed code runs as www-data" '
            sed -i "1a file_put_contents(\"/tmp/uid\", posix_geteuid() . PHP_EOL, FILE_APPEND);" /var/www/html/vendor/autoload.php
            : > "$marker"
            env -u WT_ADMIN_USER /docker-entrypoint.sh true
            test "$(sort -u /tmp/uid)" = "$(id -u www-data)"'
}

test_unwritable_marker_does_not_stop_the_start() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "default rows: a marker that cannot be written keeps the start" '
            : > "$marker"
            printf "%s\n" "#!/bin/sh" "case \"\$*\" in *webtrees-bootstrapped*) exit 1 ;; esac" "exec /bin/mv \"\$@\"" > /usr/local/bin/mv
            chmod +x /usr/local/bin/mv
            out=$(/docker-entrypoint.sh true 2>&1)
            grep -F "Cannot write marker" <<<"$out"
            test ! -s "$marker"'
}

test_failed_default_rows_do_not_stop_the_start() {
    # shellcheck disable=SC2016  # expanded by the shell in the container
    assert_real_bootstrap "default rows: a failure keeps the start and the next one retries" "$default_rows_fixture"'
            drop_defaults
            sql "CREATE TRIGGER refuse BEFORE INSERT ON wt_default_resn BEGIN SELECT RAISE(ABORT, '\''refused'\''); END"
            out=$(/docker-entrypoint.sh true 2>&1)
            grep -F "Could not add the default rows" <<<"$out"
            test -f "$marker"
            test ! -s "$marker"
            sql "DROP TRIGGER refuse"
            /docker-entrypoint.sh true
            test -s "$marker"
            test "$(rules)" = "-1:5 "'
}

main() {
    if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
        printf "Image %s not found locally — build it first (make build).\n" "$IMAGE" >&2
        exit 2
    fi

    printf "Running entrypoint state-machine tests against %s\n\n" "$IMAGE"

    test_state_1_auto_seed_unset
    test_state_2_version_empty
    test_state_3_seed_fresh
    test_state_4_marker_matches
    test_state_5_unmarked_tree
    test_state_6_version_mismatch
    test_state_7_marker_no_tree
    test_state_8_empty_marker
    test_state_9_chown_scope
    test_image_data_symlink
    test_image_upgrade_lock_patch
    test_image_vendor_module_service_patch
    test_file_secrets_resolve
    test_file_secrets_skips_compose_file
    test_file_secrets_skips_relative_paths
    test_file_secrets_missing
    test_file_secrets_rejects_directory_or_read_failure
    test_bootstrap_noop_without_admin_user
    test_bootstrap_fails_without_password
    test_bootstrap_sets_marker_on_success
    test_bootstrap_single_quote_in_password_is_safe
    test_bootstrap_respects_marker_on_second_run
    test_bootstrap_refuses_linked_marker
    test_bootstrap_replaces_marker_linked_during_run
    test_bootstrap_fails_without_marker
    test_bootstrap_pretty_urls_flag_propagates
    test_bootstrap_pretty_urls_off_passes_no_rewrite_urls
    test_bootstrap_pretty_urls_unset_omits_flag
    test_bootstrap_pretty_urls_accepts_lowercase_true_alias
    test_bootstrap_pretty_urls_unknown_value_falls_through
    test_bootstrap_schema_migration_seeds_default_rows
    test_bootstrap_base_url_forwards_flag
    test_bootstrap_base_url_forwards_flag_sqlite
    test_bootstrap_base_url_unset_omits_flag
    test_bootstrap_base_url_without_scheme_is_rejected
    test_bootstrap_sqlite_file_not_creatable
    test_bootstrap_sqlite_name_with_path
    test_bootstrap_user_lookup_failure_is_not_a_missing_user
    test_bootstrap_retry_completes_the_admin
    test_bootstrap_retry_can_break_off_too
    test_bootstrap_keeps_an_existing_admin
    test_bootstrap_refuses_the_name_of_another_account
    test_bootstrap_failed_create_keeps_its_output_out_of_the_log
    test_bootstrap_further_admin_needs_its_own_email
    test_missing_default_rows_are_added_once
    test_present_default_rows_give_no_warning
    test_unprotected_tree_is_reported_with_present_default_rows
    test_default_rows_need_a_marker
    test_default_rows_are_added_as_www_data
    test_unwritable_marker_does_not_stop_the_start
    test_failed_default_rows_do_not_stop_the_start
    test_smtp_prefs_noop_when_unset
    test_smtp_prefs_rejects_newline_injection
    test_smtp_prefs_rejects_malformed_port
    test_smtp_prefs_accepts_highest_port
    test_smtp_prefs_rejects_whitespace_only_host
    test_smtp_prefs_rejects_auth_user_without_password
    test_smtp_prefs_skips_when_db_not_initialised
    test_smtp_prefs_rejects_invalid_ssl_mode
    test_bootstrap_refuses_installed_2_1_tree
    test_bootstrap_refuses_unmarked_2_1_image
    test_smtp_prefs_refuses_2_1
    test_plain_2_1_tree_boots
    test_front_controller_serves_2_1
    test_front_controller_serves_2_2

    for line in "${results[@]}"; do
        printf "%s\n" "$line"
    done

    printf "\n%d passed, %d failed\n" "$pass" "$fail"

    [[ "$fail" -eq 0 ]] || exit 1
}

main "$@"
