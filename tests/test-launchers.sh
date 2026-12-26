#!/usr/bin/env bash
# Behaviour tests for the root operator launchers (`install`, `upgrade`)
# and the build-flow helper `scripts/configuration` /
# `scripts/build/composer-*.sh` (GH-114 audit-loop).
#
# Two styles:
#   * Source-and-call for the pure helpers (apply_config_value,
#     validate_environment) so the escaping / validation contract is
#     pinned directly.
#   * End-to-end-with-stubs for `upgrade`: a throwaway work dir holds the
#     .env / compose.yaml fixtures and a PATH-shimmed stub dir mocks
#     docker/curl, which proves that the launcher touches neither. `install`
#     runs the same way inside a container with the bash of macOS.

set -o errexit -o nounset -o pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=scripts/lib/images.env
source "$repo_root/scripts/lib/images.env"

pass=0
fail=0

work_root=$(mktemp -d /tmp/wt-launchers.XXXXXX)
trap 'rm -rf "$work_root"' EXIT

# assert_rc <name> <actual_rc> <expected_rc>  (used with assert_contains)
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
ko() {
    echo "FAIL  $1"
    shift
    printf '      %s\n' "$@"
    fail=$((fail + 1))
}

# Assert rc matches AND each remaining arg is a literal substring of $out.
# $out is set by the caller before invoking.
check() {
    local name=$1 rc=$2 want_rc=$3
    shift 3
    if [ "$rc" != "$want_rc" ]; then
        ko "$name" "expected rc=$want_rc, got rc=$rc" "output:" "$(printf '%s\n' "$out" | tail -4)"
        return
    fi
    local needle
    for needle in "$@"; do
        if ! grep -qF -- "$needle" <<<"$out"; then
            ko "$name" "missing substring: $needle" "output:" "$(printf '%s\n' "$out" | tail -6)"
            return
        fi
    done
    ok "$name"
}

# ──────────────────────────────────────────────────────────────────────
# scripts/configuration: apply_config_value sed-escaping (GH-114 A)
# ──────────────────────────────────────────────────────────────────────

# A password carrying every sed-hostile byte (`/`, `&`, `\`) must be
# written literally, exit 0 — the old raw interpolation aborted sed with
# `unknown option to 's'` (non-zero under errexit) and half-seeded the
# config.
out=$(HOSTILE='p/a&s\s' bash -c '
    source "'"$repo_root"'/scripts/configuration"
    f=$(mktemp)
    printf "dbpass=\"OLD\";\n" > "$f"
    apply_config_value dbpass "$HOSTILE" "$f"
    cat "$f"
    rm -f "$f"
' 2>&1) && rc=0 || rc=$?
check "configuration: apply_config_value escapes / & \\ literally" "$rc" 0 \
    'dbpass="p/a&s\s";'

# The anchored LHS must not over-match a different line that merely shares
# the key as a suffix/substring: rewriting `dbname` must leave `mydbname`
# untouched.
out=$(bash -c '
    source "'"$repo_root"'/scripts/configuration"
    f=$(mktemp)
    printf "mydbname=\"KEEP\";\ndbname=\"OLD\";\n" > "$f"
    apply_config_value dbname NEW "$f"
    cat "$f"
    rm -f "$f"
' 2>&1) && rc=0 || rc=$?
check "configuration: apply_config_value anchors the key (no suffix collision)" "$rc" 0 \
    'mydbname="KEEP";' 'dbname="NEW";'

# An ampersand-only value must not expand to the whole match.
out=$(HOSTILE='a&b' bash -c '
    source "'"$repo_root"'/scripts/configuration"
    f=$(mktemp)
    printf "dbuser=\"OLD\";\n" > "$f"
    apply_config_value dbuser "$HOSTILE" "$f"
    cat "$f"
    rm -f "$f"
' 2>&1) && rc=0 || rc=$?
check "configuration: apply_config_value does not expand & to the match" "$rc" 0 \
    'dbuser="a&b";'

# ──────────────────────────────────────────────────────────────────────
# scripts/configuration: validate_environment required vars (GH-114 B)
# ──────────────────────────────────────────────────────────────────────

# WEBTREES_TABLE_PREFIX / WEBTREES_REWRITE_URLS are consumed under
# nounset; with one unset, validate must emit the clean log_error + exit 1
# instead of a raw "unbound variable" abort later.
out=$(bash -c '
    source "'"$repo_root"'/scripts/configuration"
    APP_DIR=x MARIADB_HOST=x MARIADB_PORT=3306 MARIADB_USER=x \
    MARIADB_PASSWORD=x MARIADB_DATABASE=x DEV_DOMAIN=x ENFORCE_HTTPS=FALSE \
    WEBTREES_REWRITE_URLS=1 \
    validate_environment
' 2>&1) && rc=0 || rc=$?
check "configuration: validate_environment flags missing WEBTREES_TABLE_PREFIX" "$rc" 1 \
    "Required environment variable WEBTREES_TABLE_PREFIX is not set"

# ──────────────────────────────────────────────────────────────────────
# scripts/build/composer-{install,update}.sh: APP_DIR guard (GH-114 D)
# ──────────────────────────────────────────────────────────────────────

# With APP_DIR unset the guard must fail with the actionable message, not
# the raw `APP_DIR: unbound variable` the bare nounset reference produced.
for script in composer-install.sh composer-update.sh; do
    out=$(unset APP_DIR; "$repo_root/scripts/build/$script" 2>&1) && rc=0 || rc=$?
    check "build/$script: APP_DIR guard fails with a clear message" "$rc" 1 \
        "APP_DIR must be set by the build environment"
done

# ──────────────────────────────────────────────────────────────────────
# upgrade: refuse before touching an existing installation (GH-300)
# ──────────────────────────────────────────────────────────────────────

# Helper: build a throwaway work dir with a stub dir on PATH. Echoes the
# work dir path.
new_workdir() {
    local d
    d=$(mktemp -d "$work_root/wd.XXXXXX")
    mkdir -p "$d/stub"
    echo "$d"
}

stub_into() {
    # stub_into <dir> <name> <body>
    local dir=$1 name=$2 body=$3
    cat > "$dir/$name" <<EOF
#!/usr/bin/env bash
$body
EOF
    chmod +x "$dir/$name"
}

# Both supported launch styles must refuse before calling Docker or
# downloading an installer, even with an explicit project name and --force.
wd=$(new_workdir)
printf 'name: preserved-project\n' > "$wd/compose.yaml"
printf 'COMPOSE_PROJECT_NAME=preserved-project\n' > "$wd/.env"
: > "$wd/calls.log"
export LAUNCHER_TEST_CALLS="$wd/calls.log"
# shellcheck disable=SC2016  # expansions belong to the generated Docker stub
stub_into "$wd/stub" docker 'printf "docker %s\\n" "$*" >> "$LAUNCHER_TEST_CALLS"'
# Report a successful download without ever accessing the network.
# shellcheck disable=SC2016
stub_into "$wd/stub" curl '
    printf "curl %s\\n" "$*" >> "$LAUNCHER_TEST_CALLS"
    while [ "$#" -gt 0 ]; do
        if [ "$1" = "-o" ]; then
            printf "%s\\n" "exit 0" > "$2"
            exit 0
        fi
        shift
    done
    exit 22
'

out=$(cd "$wd" && PATH="$wd/stub:$PATH" "$repo_root/upgrade" 2>&1) && rc=0 || rc=$?
check "upgrade: direct invocation refuses with a data-preservation warning" "$rc" 1 \
    "Upgrades are temporarily disabled" "SQLite" "issues/300"

out=$(cd "$wd" && PATH="$wd/stub:$PATH" COMPOSE_PROJECT_NAME=custom-project \
    bash -s -- --force --port 8443 < "$repo_root/upgrade" 2>&1) && rc=0 || rc=$?
check "upgrade: piped invocation cannot override the safety stop" "$rc" 1 \
    "Upgrades are temporarily disabled"

if [[ -s "$wd/calls.log" ]]; then
    ko "upgrade: no Docker or installer fetch calls" "$(cat "$wd/calls.log")"
else
    ok "upgrade: no Docker or installer fetch calls"
fi
unset LAUNCHER_TEST_CALLS

# ──────────────────────────────────────────────────────────────────────
# install: runs under the bash version of macOS
# ──────────────────────────────────────────────────────────────────────

# Under nounset this version ends the script at a plain expansion of an
# empty array. A piped launcher has no terminal, so its flags stay empty.
wd=$(new_workdir)
stub_into "$wd/stub" docker 'echo "docker $*"'
macos_bash=(
    docker run --rm --network none
    -v "$wd/stub:/stub:ro"
    -v "$repo_root/install:/launcher:ro"
    -w /webtrees
)

out=$("${macos_bash[@]}" -i "$CI_IMAGE_BASH_MACOS" \
    bash -c 'PATH=/stub:$PATH exec bash' < "$repo_root/install" 2>&1) && rc=0 || rc=$?
check "install: piped into the bash of macOS reaches the installer" "$rc" 0 \
    "docker run --rm --pull=always -e WORK_DIR=/webtrees"

out=$("${macos_bash[@]}" -t "$CI_IMAGE_BASH_MACOS" \
    bash -c 'PATH=/stub:$PATH exec bash /launcher' 2>&1) && rc=0 || rc=$?
check "install: started in a terminal passes the terminal flags on" "$rc" 0 \
    "docker run --rm --pull=always -it -e WORK_DIR=/webtrees"

# ──────────────────────────────────────────────────────────────────────
# Summary
# ──────────────────────────────────────────────────────────────────────

echo
echo "${pass} passed, ${fail} failed"
[ "$fail" -eq 0 ]
