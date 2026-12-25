#!/usr/bin/env bash
# Behaviour tests for the root operator launchers (`install`, `upgrade`,
# `switch`) and the build-flow helper `scripts/configuration` /
# `scripts/build/composer-*.sh` (GH-114 audit-loop).
#
# Two styles:
#   * Source-and-call for the pure helpers (apply_config_value,
#     validate_environment) so the escaping / validation contract is
#     pinned directly.
#   * End-to-end-with-stubs for `upgrade` and `switch`: a throwaway work
#     dir holds the .env / compose.yaml fixtures, a PATH-shimmed stub dir
#     mocks docker/curl, and a local `./install` stub records the exact
#     flags the launcher hands it — the only way to prove the .env parser
#     and the upgrade safety / edition-persistence contracts. `install`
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

# Assert a literal substring is ABSENT from $out (rc must match too).
check_absent() {
    local name=$1 rc=$2 want_rc=$3 needle=$4
    if [ "$rc" != "$want_rc" ]; then
        ko "$name" "expected rc=$want_rc, got rc=$rc"
        return
    fi
    if grep -qF -- "$needle" <<<"$out"; then
        ko "$name" "unexpected substring present: $needle" "output:" "$(printf '%s\n' "$out" | tail -6)"
        return
    fi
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
# switch: env_value parsing + edition persistence (GH-114 E, F)
# ──────────────────────────────────────────────────────────────────────

# Build a standalone work dir whose ./install stub echoes its flags.
# `switch dev` (current=standalone) hands the dev install the snapshotted
# .env values, so the recorded flags reveal exactly what env_value parsed.
switch_dev_flags() {
    # switch_dev_flags <env-file-contents>  -> echoes the install flag line
    local env_contents=$1 wd
    wd=$(new_workdir)
    printf '%s' "$env_contents" > "$wd/.env"
    : > "$wd/compose.yaml"
    : > "$wd/Dockerfile"   # dev mode requires a webtrees-docker clone
    stub_into "$wd/stub" docker ':'
    # The launcher calls ./install by its relative path, the stub prints the flags.
    stub_into "$wd" install 'echo "$*"'
    (cd "$wd" && PATH="$wd/stub:$PATH" "$repo_root/switch" dev 2>&1)
}

# CRLF .env value: the CR must be stripped (old tr -d '"' left it in,
# diverging from the wizard's .strip()).
out=$(switch_dev_flags $'MARIADB_USER=myuser\r\nMARIADB_PASSWORD=secret\n') && rc=0 || rc=$?
check "switch: env_value strips a trailing CR from CRLF .env values" "$rc" 0 \
    "--mariadb-user myuser --mariadb-password secret"

# A surrounding quote pair is stripped; an inner slash is preserved
# (old tr -d '\"' would also have mangled nothing here but the new parser
# must keep the inner / intact).
out=$(switch_dev_flags $'MARIADB_PASSWORD="se/cret"\n') && rc=0 || rc=$?
check "switch: env_value strips wrapping quotes, keeps inner slash" "$rc" 0 \
    "--mariadb-password se/cret"

# `export KEY=` and spaced `KEY = value` forms must parse (old anchor
# `^KEY=` silently dropped both → wrong default).
out=$(switch_dev_flags $'export APP_PORT=39999\nMARIADB_USER = customuser\n') && rc=0 || rc=$?
check "switch: env_value tolerates export-prefix and spaced equals" "$rc" 0 \
    "--port 39999" "--mariadb-user customuser"

# Edition persistence (F): a standalone .env with EDITION=core must NOT be
# re-rendered onto full when switching to dev.
out=$(switch_dev_flags $'EDITION=core\n') && rc=0 || rc=$?
check "switch: dev install inherits the persisted edition (core)" "$rc" 0 \
    "--edition core"

# An empty persisted EDITION must fall back to the `full` default — never
# reach `./install --edition ""`, which argparse rejects AFTER teardown.
out=$(switch_dev_flags $'EDITION=\n') && rc=0 || rc=$?
check "switch: empty EDITION falls back to --edition full" "$rc" 0 "--edition full"

# A garbage (non-core/full) persisted token is coerced to full, not passed
# verbatim (which argparse would reject with exit 2 after `compose down`).
out=$(switch_dev_flags $'EDITION=nonsense\n') && rc=0 || rc=$?
check "switch: invalid EDITION token coerced to full" "$rc" 0 "--edition full"
check_absent "switch: invalid EDITION not passed verbatim" 0 0 "--edition nonsense"

# The headline regression: a CORE dev install switched back to standalone
# must restore core, not the hard-coded full.
wd=$(new_workdir)
printf 'ENVIRONMENT=development\nEDITION=core\nAPP_PORT=28080\n' > "$wd/.env"
: > "$wd/compose.yaml"
stub_into "$wd/stub" docker ':'
stub_into "$wd" install 'echo "$*"'
out=$(cd "$wd" && PATH="$wd/stub:$PATH" "$repo_root/switch" standalone 2>&1) && rc=0 || rc=$?
check "switch: dev(core)->standalone restores --edition core (not full)" "$rc" 0 \
    "--edition core"
check_absent "switch: dev(core)->standalone does not force --edition full" 0 0 "--edition full"

# A trailing-space ENVIRONMENT marker must still be read as dev mode, so a
# dev->standalone switch is not misread as a no-op.
wd=$(new_workdir)
printf 'ENVIRONMENT=development \nEDITION=full\n' > "$wd/.env"
: > "$wd/compose.yaml"
stub_into "$wd/stub" docker ':'
stub_into "$wd" install 'echo "switched=$*"'
out=$(cd "$wd" && PATH="$wd/stub:$PATH" "$repo_root/switch" standalone 2>&1) && rc=0 || rc=$?
check "switch: trailing-space ENVIRONMENT marker still detected as dev" "$rc" 0 "switched="
check_absent "switch: trailing-space marker not misread as already-standalone" 0 0 \
    "Already in standalone mode"

# ──────────────────────────────────────────────────────────────────────
# switch: a switch that does not finish
# ──────────────────────────────────────────────────────────────────────

# Create a work dir with the files of the mode given as value of ENVIRONMENT.
# The ./install stub replaces them like the installer and ends with the code
# in install-rc.
unfinished_switch_dir() {
    local environment=$1 wd
    wd=$(new_workdir)
    printf 'ENVIRONMENT=%s\nAPP_PORT=28080\n' "$environment" > "$wd/.env"
    echo "old compose" > "$wd/compose.yaml"
    echo "old makefile" > "$wd/Makefile"
    : > "$wd/Dockerfile"
    echo 4 > "$wd/install-rc"
    # shellcheck disable=SC2016  # expansions belong to the generated docker stub
    stub_into "$wd/stub" docker '[ "$2" = ps ] || echo "docker $* with $(head -n 1 compose.yaml)" >> docker.log'
    # shellcheck disable=SC2016  # expansions belong to the generated install stub
    stub_into "$wd" install '
        echo "install $*"
        case "$*" in
            *"--mode dev"*) echo "ENVIRONMENT=development" > .env ;;
            *) echo "APP_PORT=28080" > .env; echo "new compose" > compose.yaml; echo "new makefile" > Makefile ;;
        esac
        exit "$(cat install-rc)"'
    printf '%s\n' "$wd"
}

run_switch() {
    local wd=$1
    shift
    (cd "$wd" && PATH="$wd/stub:$PATH" COMPOSE_PROJECT_NAME=Family "$repo_root/switch" "$@" 2>&1)
}

check_docker_calls() {
    local name=$1 expected=$2
    out=$(cat "$wd/docker.log")
    if [ "$out" = "$expected" ]; then
        ok "$name"
    else
        ko "$name" "$out"
    fi
}

# The copies hold the passwords of .env.
check_no_copies() {
    out=$(ls -A "$2")
    check_absent "$1" 0 0 ".env.switch."
}

for modes in "production dev standalone" "development standalone dev"; do
    read -r environment target current <<<"$modes"
    new_files=("ENVIRONMENT=development" "old compose" "old makefile")
    if [ "$target" = standalone ]; then
        new_files=("APP_PORT=28080" "new compose" "new makefile")
    fi
    wd=$(unfinished_switch_dir "$environment")
    out=$(run_switch "$wd" "$target") && rc=0 || rc=$?
    check "switch $target: a failed installer names the way back and the way on" "$rc" 4 \
        "The switch to $target mode did not finish." \
        "    COMPOSE_PROJECT_NAME=family docker compose up -d" \
        "    COMPOSE_PROJECT_NAME=family ./switch $target"
    out=$(cat "$wd/.env" "$wd/compose.yaml" "$wd/Makefile")
    check "switch $target: a failed installer leaves the files of the $current mode" 0 0 \
        "ENVIRONMENT=$environment" "old compose" "old makefile"
    check_no_copies "switch $target: a failed switch leaves no copies" "$wd"

    echo 0 > "$wd/install-rc"
    : > "$wd/docker.log"
    out=$(run_switch "$wd" "$target") && rc=0 || rc=$?
    check "switch $target: a second call after a failed one runs the installer" "$rc" 0 "install --"
    check_absent "switch $target: a finished switch prints no way back" 0 0 "did not finish"
    out=$(cat "$wd/.env" "$wd/compose.yaml" "$wd/Makefile")
    check "switch $target: a finished switch keeps the new files" 0 0 "${new_files[@]}"
    check_docker_calls "switch $target: a finished switch only stops the old stack and keeps its volumes" \
        "docker compose down with old compose"
    check_no_copies "switch $target: a finished switch leaves no copies" "$wd"
done

# Without a file beforehand there is none to put back, and an .env of the dev
# mode that stays would make the next call end with "nothing to do".
wd=$(unfinished_switch_dir production)
rm "$wd/.env"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch: a failed installer without an .env beforehand" "$rc" 4 "did not finish"
out=$(ls -A "$wd")
check_absent "switch: a failed installer leaves no new .env" 0 0 ".env"

# A name that nobody set is left out, because the compose.yaml of the dev mode
# can name another project than the folder does.
wd=$(unfinished_switch_dir production)
out=$(cd "$wd" && unset COMPOSE_PROJECT_NAME && PATH="$wd/stub:$PATH" "$repo_root/switch" dev 2>&1) && rc=0 || rc=$?
check "switch: a failed switch without a project name" "$rc" 4 "    docker compose up -d" "    ./switch dev"
check_absent "switch: a derived project name is not printed as a command" 0 0 "COMPOSE_PROJECT_NAME="

# Without copies there is no way back, so the old stack keeps running.
wd=$(unfinished_switch_dir production)
stub_into "$wd/stub" mktemp 'echo "mktemp failed" >&2; exit 1'
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch: a folder that cannot be written" "$rc" 1 "mktemp failed"
out=$(ls -A "$wd")
check_absent "switch: a folder that cannot be written keeps the old stack" 0 0 "docker.log"

wd=$(unfinished_switch_dir production)
# shellcheck disable=SC2016  # expansions belong to the generated cp stub
stub_into "$wd/stub" cp 'if [ "$2" = compose.yaml ]; then echo "cp failed"; exit 1; fi; exec /bin/cp "$@"'
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch: a file that cannot be copied" "$rc" 1 "cp failed"
out=$(ls -A "$wd")
check "switch: a file that cannot be copied stays" 0 0 "compose.yaml"
check_absent "switch: a file that cannot be copied keeps the old stack" 0 0 "docker.log"
check_no_copies "switch: a file that cannot be copied leaves no copies" "$wd"

# A stack that cannot be stopped ends the switch before the installer.
wd=$(unfinished_switch_dir production)
stub_into "$wd/stub" docker 'exit 1'
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch: a stack that does not stop" "$rc" 1 "did not finish" "The containers could not be stopped"
check_absent "switch: no installer run while the old stack may run" 0 0 "install --"

# The installer can have started containers before it failed. They stop with
# the files that describe them, and the volumes stay.
wd=$(unfinished_switch_dir development)
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check_docker_calls "switch: a failed installer leaves no containers of the new mode" \
    $'docker compose down with old compose\ndocker compose down --remove-orphans --timeout 120 with new compose'

# The container of the installer can outlive ./install and would write the new
# files again, so it stops first.
wd=$(unfinished_switch_dir development)
# shellcheck disable=SC2016  # expansions belong to the generated install stub
stub_into "$wd" install 'echo "new compose" > compose.yaml; echo 4711 > "$INSTALLER_CIDFILE"; exit 1'
# The kill fails when the container has already ended.
# shellcheck disable=SC2016  # expansions belong to the generated docker stub
stub_into "$wd/stub" docker '[ "$2" = ps ] || echo "docker $* with $(head -n 1 compose.yaml)" >> docker.log; [ "$1" != kill ]'
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check_docker_calls "switch: a failed switch stops the installer before the containers" \
    $'docker compose down with old compose\ndocker kill 4711 with new compose\ndocker compose down --remove-orphans --timeout 120 with new compose'

# A container that fills its volume for the first time finishes that before it
# is stopped.
wd=$(unfinished_switch_dir development)
# shellcheck disable=SC2016  # expansions belong to the generated docker stub
stub_into "$wd/stub" docker '
    echo "docker $2" >> docker.log
    if [ "$2" = ps ]; then
        if [ "$(grep -c ps docker.log)" -lt 3 ]; then printf "healthy\nstarting\n"; else printf "healthy\nunhealthy\n"; fi
    fi'
# shellcheck disable=SC2016  # expansions belong to the generated sleep stub
stub_into "$wd/stub" sleep 'echo "sleep $*" >> docker.log'
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check_docker_calls "switch: containers finish their first start before they stop" \
    $'docker down\ndocker ps\nsleep 2\ndocker ps\nsleep 2\ndocker ps\ndocker down'

# A container that never becomes ready must not hold the clean-up.
wd=$(unfinished_switch_dir development)
# shellcheck disable=SC2016  # expansions belong to the generated docker stub
stub_into "$wd/stub" docker 'if [ "$2" = ps ]; then echo starting; else echo "docker $2" >> docker.log; fi'
stub_into "$wd/stub" sleep ':'
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check_docker_calls "switch: a container that stays in its start is stopped" $'docker down\ndocker down'

# The reader ends while the installer runs, as tee does at Ctrl+C.
wd=$(unfinished_switch_dir development)
stub_into "$wd" install 'echo "new compose" > compose.yaml; echo installer; sleep 1; exit 4'
# shellcheck disable=SC2016  # expansions belong to the generated docker stub
stub_into "$wd/stub" docker 'if grep -q new compose.yaml; then echo stopping >&2; echo stopping; fi; [ "$2" = ps ] || echo "$*" >> docker.log'
run_switch "$wd" standalone | sed -n '/^installer$/q' || true
check_docker_calls "switch: a closed pipe does not keep containers of the new mode" $'compose down\ncompose down --remove-orphans --timeout 120'
out=$(cat "$wd/.env" "$wd/compose.yaml")
check "switch: a closed pipe leaves the old files" 0 0 "ENVIRONMENT=development" "old compose"
check_no_copies "switch: a closed pipe leaves no copies" "$wd"

# When only the launcher gets a signal, the exit code of the installer decides
# which files are right.
for signal in HUP INT TERM; do
    wd=$(unfinished_switch_dir production)
    stub_into "$wd" install "echo ENVIRONMENT=development > .env; kill -$signal \"\$PPID\"; sleep 1; exit 4"
    out=$(run_switch "$wd" dev) && rc=0 || rc=$?
    check "switch: $signal and a failed installer" "$rc" 4 "did not finish"
    out=$(cat "$wd/.env")
    check "switch: $signal and a failed installer leave the old .env" 0 0 "ENVIRONMENT=production"

    wd=$(unfinished_switch_dir production)
    stub_into "$wd" install "echo ENVIRONMENT=development > .env; kill -$signal \"\$PPID\"; sleep 1"
    out=$(run_switch "$wd" dev) && rc=0 || rc=$?
    check_absent "switch: $signal and a finished installer" "$rc" 0 "did not finish"
    out=$(cat "$wd/.env")
    check "switch: $signal and a finished installer keep the new .env" 0 0 "ENVIRONMENT=development"
done

# Ctrl+C also ends the installer. A second one must not stop the clean-up.
wd=$(unfinished_switch_dir production)
# shellcheck disable=SC2016  # expansions belong to the generated install stub
stub_into "$wd" install 'echo ENVIRONMENT=development > .env; kill -INT $$; exit 0'
# shellcheck disable=SC2016  # expansions belong to the generated docker stub
stub_into "$wd/stub" docker 'if grep -q development .env; then kill -INT "$PPID" "$$"; fi'
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch: Ctrl+C during the installer and the clean-up" "$rc" 130 "did not finish"
out=$(cat "$wd/.env")
check "switch: Ctrl+C leaves the old .env" 0 0 "ENVIRONMENT=production"
check_no_copies "switch: Ctrl+C leaves no copies" "$wd"

# A copy that cannot be put back is the only one of its kind.
wd=$(unfinished_switch_dir production)
stub_into "$wd/stub" mv 'exit 1'
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch: files that cannot be put back" "$rc" 4 "The missing ones are in ./.env.switch."
out=$(cat "$wd"/.env.switch.*/.env)
check "switch: a copy that cannot be put back stays" 0 0 "ENVIRONMENT=production"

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

out=$("${macos_bash[@]}" -e INSTALLER_CIDFILE=/ids/installer "$CI_IMAGE_BASH_MACOS" \
    bash -c 'PATH=/stub:$PATH exec bash /launcher' 2>&1) && rc=0 || rc=$?
check "install: writes the ID of its container into the given file" "$rc" 0 \
    "docker run --rm --pull=always --cidfile /ids/installer -e WORK_DIR=/webtrees"

# ──────────────────────────────────────────────────────────────────────
# Summary
# ──────────────────────────────────────────────────────────────────────

echo
echo "${pass} passed, ${fail} failed"
[ "$fail" -eq 0 ]
