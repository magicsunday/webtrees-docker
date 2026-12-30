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

cleanup() {
    local v
    for v in "${TRACKED_VOLS[@]}"; do
        docker volume rm "$v" >/dev/null 2>&1 || true
    done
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
    test_front_controller_serves_2_1
    test_front_controller_serves_2_2

    for line in "${results[@]}"; do
        printf "%s\n" "$line"
    done

    printf "\n%d passed, %d failed\n" "$pass" "$fail"

    [[ "$fail" -eq 0 ]] || exit 1
}

main "$@"
