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
        # grep would take the lines of a needle as alternatives.
        if [[ "$out" != *"$needle"* ]]; then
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
    if [[ "$out" == *"$needle"* ]]; then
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
# .env values, so the recorded flags and passwords reveal exactly what
# env_value parsed.
switch_dev_flags() {
    # switch_dev_flags <env-file-contents>  -> echoes the install flags and the passwords
    local env_contents=$1 wd
    wd=$(new_workdir)
    printf '%s' "$env_contents" > "$wd/.env"
    : > "$wd/compose.yaml"
    : > "$wd/Dockerfile"   # dev mode requires a webtrees-docker clone
    cp "$repo_root/compose.development.yaml" "$wd/"
    stub_into "$wd/stub" docker ':'
    # The launcher calls ./install by its relative path, the stub prints the flags
    # and the passwords.
    # shellcheck disable=SC2016  # expansions belong to the generated install stub
    stub_into "$wd" install 'echo "$*"; echo "passwords: $DEV_DB_ROOT_PASSWORD $DEV_DB_PASSWORD"'
    (cd "$wd" && PATH="$wd/stub:$PATH" "$repo_root/switch" dev 2>&1)
}

# CRLF .env value: the CR must be stripped (old tr -d '"' left it in,
# diverging from the wizard's .strip()).
out=$(switch_dev_flags $'MARIADB_USER=myuser\r\nMARIADB_PASSWORD=secret\n') && rc=0 || rc=$?
check "switch: env_value strips a trailing CR from CRLF .env values" "$rc" 0 \
    "--mariadb-user myuser" "passwords: rootpw secret"
check_absent "switch: no password in the arguments of the installer" "$rc" 0 "-password"

# A surrounding quote pair is stripped; an inner slash is preserved
# (old tr -d '\"' would also have mangled nothing here but the new parser
# must keep the inner / intact).
out=$(switch_dev_flags $'MARIADB_PASSWORD="se/cret"\n') && rc=0 || rc=$?
check "switch: env_value strips wrapping quotes, keeps inner slash" "$rc" 0 \
    "passwords: rootpw se/cret"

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
cp "$repo_root/compose.development.yaml" "$wd/"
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
cp "$repo_root/compose.development.yaml" "$wd/"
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
    if [ "$environment" = production ]; then
        echo "    init:" >> "$wd/compose.yaml"
        echo "# Generated by the installer (v1)" >> "$wd/Makefile"
    fi
    : > "$wd/Dockerfile"
    cp "$repo_root/compose.development.yaml" "$wd/"
    echo 4 > "$wd/install-rc"
    # shellcheck disable=SC2016  # expansions belong to the generated git stub
    stub_into "$wd/stub" git '[ "$1" = show ] && echo "committed ${2#HEAD:./}"'
    # shellcheck disable=SC2016  # expansions belong to the generated docker stub
    stub_into "$wd/stub" docker '[[ "$2" =~ ^(ps|config|ls)$ ]] || echo "docker $* with $(head -n 1 compose.yaml)" >> docker.log'
    # shellcheck disable=SC2016  # expansions belong to the generated install stub
    stub_into "$wd" install '
        echo "install $*"
        echo "passwords: ${DEV_DB_ROOT_PASSWORD:-} ${DEV_DB_PASSWORD:-}"
        echo "project: ${COMPOSE_PROJECT_NAME:-}"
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

check_no_docker_calls() {
    out=$(ls -A "$wd")
    check_absent "$1" 0 0 "docker.log"
}

# The copies hold the passwords of .env.
check_no_copies() {
    out=$(ls -A "$2")
    check_absent "$1" 0 0 ".env.switch."
}

for modes in "production dev standalone" "development standalone dev"; do
    read -r environment target current <<<"$modes"
    new_files=("ENVIRONMENT=development" "committed compose.yaml" "committed Makefile")
    if [ "$target" = standalone ]; then
        new_files=("APP_PORT=28080" "new compose" "new makefile")
    fi
    wd=$(unfinished_switch_dir "$environment")
    chmod 600 "$wd/.env"
    out=$(run_switch "$wd" "$target") && rc=0 || rc=$?
    check "switch $target: a failed installer names the way back and the way on" "$rc" 4 \
        "The switch to $target mode did not finish." \
        "    COMPOSE_PROJECT_NAME=family docker compose up -d" \
        "    COMPOSE_PROJECT_NAME=family ./switch $target"
    out=$(stat -c "mode %a" "$wd/.env"; cat "$wd/.env" "$wd/compose.yaml" "$wd/Makefile")
    check "switch $target: a failed installer leaves the files of the $current mode" 0 0 \
        "mode 600" "ENVIRONMENT=$environment" "old compose" "old makefile"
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

# Without the committed files the switch ends before it touches the stack.
wd=$(unfinished_switch_dir production)
stub_into "$wd/stub" git 'echo "fatal: not a git repository" >&2; exit 128'
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: a folder that is no clone" "$rc" 1 \
    "Dev mode needs the compose.yaml of webtrees-docker, but git cannot read it here."
check_no_docker_calls "switch dev: a folder that is no clone keeps the old stack"
check_no_copies "switch dev: a folder that is no clone gets no copies" "$wd"

# The dev mode of an older clone names its volumes like the standalone mode.
wd=$(unfinished_switch_dir production)
sed -i 's/\.dev_/_/' "$wd/compose.development.yaml"
stub_into "$wd/stub" docker 'echo "docker $*" >> docker.log'
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: an older clone" "$rc" 1 "    mkdir written && mv compose.yaml Makefile written/" \
    "    git checkout HEAD -- compose.yaml Makefile" "    git pull" \
    "    mv -f written/* . && rmdir written" "    COMPOSE_PROJECT_NAME=family ./switch dev"
check_absent "switch dev: no installer run in an older clone" 0 0 "install --"
check_no_docker_calls "switch dev: an older clone gets no docker call"
printf '%s\n' "committed compose.yaml" | tee "$wd/Makefile" > "$wd/compose.yaml"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: an older clone with the committed files" "$rc" 1 "    git pull"
check_absent "switch dev: an older clone keeps no committed files aside" 0 0 "written"
echo "    init:" >> "$wd/compose.yaml"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: an older clone with one file of the installer" "$rc" 1 \
    $'    mkdir written && mv compose.yaml written/\n    git checkout HEAD -- compose.yaml\n    git pull'

# After a failed switch the dev stack would start on the volumes that the
# standalone installer has just created.
wd=$(unfinished_switch_dir development)
sed -i 's/\.dev_/_/' "$wd/compose.development.yaml"
stub_into "$wd/stub" docker 'echo "docker $*" >> docker.log'
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check "switch standalone: an older clone" "$rc" 1 "    git pull" "    COMPOSE_PROJECT_NAME=family ./switch standalone"
check_absent "switch standalone: no installer run in an older clone" 0 0 "install --"
check_no_docker_calls "switch standalone: an older clone gets no docker call"

# A former switch to the dev mode left the files of the standalone installer,
# and git pull can refuse to overwrite them.
echo "    init:" >> "$wd/compose.yaml"
echo "# Generated by the installer (v1)" >> "$wd/Makefile"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check "switch standalone: an older clone with the files of the installer" "$rc" 1 \
    $'    git checkout HEAD -- compose.yaml Makefile\n    git pull\n    COMPOSE_PROJECT_NAME=family ./switch standalone'
check_absent "switch standalone: an older clone does not keep the files of the installer" 0 0 "written"

wd=$(unfinished_switch_dir production)
rm "$wd/Dockerfile"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: a folder without a Dockerfile" "$rc" 1 "directory has no Dockerfile"
check_no_docker_calls "switch dev: a folder without a Dockerfile keeps the stack"

# The standalone installer writes its files anew, so nobody needs git.
wd=$(unfinished_switch_dir development)
echo "    init:" >> "$wd/compose.yaml"
echo 0 > "$wd/install-rc"
stub_into "$wd/stub" git 'exit 128'
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check "switch standalone: files of the installer need no git" "$rc" 0 "install --"

wd=$(unfinished_switch_dir production)
echo 0 > "$wd/install-rc"
echo "own compose" > "$wd/compose.yaml"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
out=$(cat "$wd/compose.yaml" "$wd/Makefile")
check "switch dev: only a rendered file is replaced" "$rc" 0 "own compose" "committed Makefile"

# A dev setup with the files of the standalone mode, in which the installer
# refuses to run and names ./switch dev.
wd=$(unfinished_switch_dir production)
echo "ENVIRONMENT=development" > "$wd/.env"
mkdir -p "$wd/app/vendor"
: > "$wd/app/vendor/autoload.php"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: a dev setup with rendered files" "$rc" 0 \
    "    COMPOSE_PROJECT_NAME=family docker compose up -d"
check_absent "switch dev: a dev setup with rendered files keeps its settings" 0 0 "install --"
check_docker_calls "switch dev: a dev setup with rendered files stops with the committed ones" \
    "docker compose down --remove-orphans with committed compose.yaml"
out=$(cat "$wd/.env" "$wd/compose.yaml" "$wd/Makefile")
check "switch dev: a dev setup gets the committed files" 0 0 \
    "ENVIRONMENT=development" "committed compose.yaml" "committed Makefile"
check_no_copies "switch dev: a dev setup with rendered files gets no copies" "$wd"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: a dev setup with the committed files" "$rc" 0 "Already in dev mode"

# A standalone installation has written files and no ./app.
wd=$(unfinished_switch_dir production)
# shellcheck disable=SC2016  # expansions belong to the generated docker stub
stub_into "$wd/stub" docker 'echo "docker $*" >> docker.log'
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check "switch standalone: an installation in standalone mode" "$rc" 0 "Already in standalone mode"
out=$(ls -A "$wd"; cat "$wd/compose.yaml")
check "switch standalone: an installation in standalone mode keeps its files" 0 0 "old compose"
check_absent "switch standalone: an installation in standalone mode gets no docker call" 0 0 "docker.log"

# A failed installation can leave the dev mode without the application, with the
# files of either mode.
for files in rendered committed; do
    wd=$(unfinished_switch_dir production)
    echo 0 > "$wd/install-rc"
    printf '%s\n' ENVIRONMENT=development PMA_PORT=50099 MARIADB_HOST=ext-db > "$wd/.env"
    cp "$wd/.env" "$wd/env.before"
    echo "PMA_PORT=50011" > "$wd/.env.dev"
    [ "$files" = rendered ] || printf '%s\n' "committed compose.yaml" | tee "$wd/Makefile" > "$wd/compose.yaml"
    out=$(run_switch "$wd" dev) && rc=0 || rc=$?
    check "switch dev: a dev setup without the application is installed ($files files)" "$rc" 0 \
        "docker compose up -d"
    check_docker_calls "switch dev: only the application is installed ($files files)" \
        "docker compose down --remove-orphans with committed compose.yaml
docker compose run --rm -T -e COMPOSER_AUTH buildbox ./scripts/build/install-application.sh with committed compose.yaml"
    [ -d "$wd/app" ] && [ -d "$wd/persistent/media" ] && [ -d "$wd/persistent/database" ] && rc=0 || rc=1
    check "switch dev: the folders of the volumes exist ($files files)" "$rc" 0
    out=$(diff "$wd/env.before" "$wd/.env" && echo unchanged) || true
    check "switch dev: the settings of the dev setup stay ($files files)" 0 0 "unchanged"
done

wd=$(unfinished_switch_dir production)
echo "ENVIRONMENT=development" > "$wd/.env"
# shellcheck disable=SC2016  # expansions belong to the generated docker stub
stub_into "$wd/stub" docker '[ "$2" != run ] || { mkdir -p app/vendor; exit 1; }'
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: an application that cannot be installed" "$rc" 4 \
    "webtrees could not be installed." \
    "    COMPOSE_PROJECT_NAME=family docker compose run --rm -e COMPOSER_AUTH buildbox ./scripts/build/install-application.sh"
check_absent "switch dev: a failed installation keeps the committed files" "$rc" 4 "did not finish"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: a second call after a failed installation tries it again" "$rc" 4 \
    "webtrees could not be installed."

# Another spelling of the folder of the clone is fine.
wd=$(unfinished_switch_dir production)
printf '%s\n' ENVIRONMENT=development "WORK_DIR=\"$wd/\"" > "$wd/.env"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: an .env that names the folder with a slash at the end" "$rc" 0 "docker compose up -d"
check_docker_calls "switch dev: an .env with a slash at the end installs the application" \
    "docker compose down --remove-orphans with committed compose.yaml
docker compose run --rm -T -e COMPOSER_AUTH buildbox ./scripts/build/install-application.sh with committed compose.yaml"

wd=$(unfinished_switch_dir production)
mkdir -p "$wd/original/app"
printf '%s\n' ENVIRONMENT=development "WORK_DIR=\"$wd/original\"" > "$wd/.env"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: an .env of a copied clone" "$rc" 1 "WORK_DIR in .env does not name this folder"

# The volumes would keep a folder that the host does not have.
wd=$(unfinished_switch_dir production)
printf '%s\n' ENVIRONMENT=development 'WORK_DIR="/work"' > "$wd/.env"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: an .env that names another folder" "$rc" 1 "    COMPOSE_PROJECT_NAME=family ./install --mode dev"
check_docker_calls "switch dev: an .env that names another folder creates no volume" \
    "docker compose down --remove-orphans with committed compose.yaml"
out=$(cat "$wd/compose.yaml")
check "switch dev: an .env that names another folder gets the committed files" 0 0 "committed compose.yaml"

wd=$(unfinished_switch_dir production)
echo "ENVIRONMENT=development" > "$wd/.env"
mkdir -p "$wd/app/vendor"
: > "$wd/app/vendor/autoload.php"
stub_into "$wd/stub" docker 'exit 1'
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: a dev setup with rendered files that does not stop" "$rc" 1 "did not finish" \
    $'Solve the problem above and repeat the switch:\n    COMPOSE_PROJECT_NAME=family ./switch dev'
# Compose can refuse the files that are back in place.
check_absent "switch dev: no start with rendered files" "$rc" 1 "docker compose up -d"
out=$(cat "$wd/compose.yaml" "$wd/Makefile")
check "switch dev: a dev setup that does not stop keeps its files" 0 0 "old compose" "old makefile"

# The volumes of an older dev setup have the names of the standalone mode. A
# volume on a folder of the dev mode is removed. When the one of the application
# is among them, the others with a folder are removed too.
#
# The stub knows the volumes of the file volumes, and Compose reports the
# folders in devices.
old_dev_volumes_dir() {
    local wd
    wd=$(unfinished_switch_dir "$1")
    echo 0 > "$wd/install-rc"
    # shellcheck disable=SC2016  # expansions belong to the generated docker stub
    stub_into "$wd/stub" docker '
        case "$1 $2" in
            "compose config") printf "        %s\n" "source: /clone/other" "MARIADB_PASSWORD: hidden"; sed "s/^/            device: /" devices
                [ "$(cat config-rc)" = 0 ] || echo "refused by Compose" >&2
                exit "$(cat config-rc)" ;;
            "compose down") echo "$*" >> docker.log ;;
            "volume ls") [ "$3" = -q ] && cut -d " " -f 1 volumes; exit "$(cat ls-rc)" ;;
            "volume inspect")
                [ "$(cat inspect-rc)" = 0 ] || exit 1
                [ "$4" = "{{index .Options \"device\"}}" ] && grep -q "^$5 " volumes || exit 1
                sed -n "s/^$5 //p" volumes ;;
            "volume rm") echo "$*" >> docker.log; exit "$(cat rm-rc)" ;;
        esac'
    printf '%s\n' "/[old]/media" /clone/app "\"/my photos\"" "'/it # media'" /clone/persistent/database > "$wd/devices"
    echo 0 | tee "$wd/rm-rc" "$wd/config-rc" "$wd/inspect-rc" > "$wd/ls-rc"
    printf '%s\n' "$wd"
}

wd=$(old_dev_volumes_dir development)
printf 'family_%s\n' "app /clone/app" "media /my photos" "database /clone/persistent/database" > "$wd/volumes"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check "switch standalone: a clone with old dev volumes" "$rc" 0 "install --" \
    "NOTE: The dev data stays in the folders of the dev mode."
check_docker_calls "switch standalone: old dev volumes are removed after the stop" \
    $'compose down\nvolume rm family_database\nvolume rm family_media\nvolume rm family_app'

for folder in "/it # media" "/my photos" "/[old]/media" /work/persistent/media; do
    wd=$(old_dev_volumes_dir development)
    echo "family_media $folder" > "$wd/volumes"
    out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
    check_docker_calls "switch standalone: an old dev volume on $folder is removed" $'compose down\nvolume rm family_media'
done

# The .env can name another media folder than the one of the old dev setup.
wd=$(old_dev_volumes_dir development)
printf 'family_%s\n' "app /clone/app" "media /old photos" "database " > "$wd/volumes"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check_docker_calls "switch standalone: an old dev setup with another media folder" \
    $'compose down\nvolume rm family_media\nvolume rm family_app'

# The volume of the application marks the old setup, so a switch that is repeated
# after a failed removal still needs it.
wd=$(old_dev_volumes_dir development)
printf 'family_%s\n' "app /clone/app" "media /old photos" "database " > "$wd/volumes"
echo 1 > "$wd/rm-rc"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check "switch standalone: an old media volume in use" "$rc" 1 "did not finish"
check_docker_calls "switch standalone: an old media volume in use keeps the one of the application" \
    $'compose down\nvolume rm family_media\ncompose down --remove-orphans --timeout 120'

wd=$(old_dev_volumes_dir development)
echo "family_media $wd/persistent/media" > "$wd/volumes"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check_docker_calls "switch standalone: an old dev volume on the default media folder" \
    $'compose down\nvolume rm family_media'

# An installation can have folders of its own for the media and the database.
wd=$(old_dev_volumes_dir development)
printf 'family_%s\n' "app " "media $wd/persistent/media" "database /srv/db" > "$wd/volumes"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check_docker_calls "switch standalone: a database folder of the installation stays" \
    $'compose down\nvolume rm family_media'

wd=$(old_dev_volumes_dir development)
echo "family_app $wd/app" > "$wd/volumes"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check_docker_calls "switch standalone: an old dev volume on the default application folder" \
    $'compose down\nvolume rm family_app'

wd=$(old_dev_volumes_dir development)
printf 'family_%s\n' "app /clone/app2" "media /clone/other" "database /clone" > "$wd/volumes"
echo "other_app /clone/app" >> "$wd/volumes"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check "switch standalone: a clone without old dev volumes" "$rc" 0 "install --"
check_docker_calls "switch standalone: other volumes stay" "compose down"

wd=$(old_dev_volumes_dir development)
echo "my-family_app /clone/app" > "$wd/volumes"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check "switch standalone: a project whose name ends like this one" "$rc" 0 "install --"

for step in config ls inspect; do
    wd=$(old_dev_volumes_dir development)
    echo "family_app /clone/app" > "$wd/volumes"
    echo 1 > "$wd/$step-rc"
    out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
    check_absent "switch standalone: no installer run when docker fails at $step" "$rc" 1 "install --"
done

# A failed switch of an older launcher can leave files that Compose refuses.
wd=$(old_dev_volumes_dir development)
echo 1 > "$wd/config-rc"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check "switch standalone: files that Compose cannot read" "$rc" 1 "refused by Compose" \
    "    git checkout HEAD -- compose.yaml Makefile" "    COMPOSE_PROJECT_NAME=family ./switch standalone"
check_absent "switch standalone: a value that Compose prints stays hidden" "$rc" 1 "hidden"
check_no_docker_calls "switch standalone: files that Compose cannot read keep the stack"

wd=$(old_dev_volumes_dir development)
echo "family_app /clone/app" > "$wd/volumes"
echo 1 > "$wd/rm-rc"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check "switch standalone: an old dev volume that cannot be removed" "$rc" 1 "did not finish"
check_absent "switch standalone: no installer run beside an old dev volume" 0 0 "install --"

# An older launcher started the standalone mode on the volumes of the dev mode.
for key in app media database; do
    wd=$(old_dev_volumes_dir production)
    folder=$wd/persistent/$key
    [ "$key" != app ] || folder=$wd/app
    echo "family_$key $folder" > "$wd/volumes"
    out=$(run_switch "$wd" dev) && rc=0 || rc=$?
    check "switch dev: names a standalone installation on the dev folders ($key)" "$rc" 0 \
        "Copy them before you go on" "          $folder"$'\n' "install --"
    check_docker_calls "switch dev: no volume is removed ($key)" "compose down"
done

wd=$(old_dev_volumes_dir production)
printf 'family_%s\n' "app $wd/app" "media /photos" "database " > "$wd/volumes"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: names the real media folder of a standalone installation" "$rc" 0 \
    "          $wd/app"$'\n'"          /photos"$'\n'"      Copy them"

wd=$(old_dev_volumes_dir production)
printf 'family_%s\n' "app " "media /photos" "database " > "$wd/volumes"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: a standalone installation with its own data" "$rc" 0 \
    "stays in the Docker volumes family_*." "Dev mode does not use it" "Keep the volumes"

# Each file can hold secrets, and a switch carries them from one to the other.
# So the result is private unless everybody could read both files before.
while read -r env_mode copy_mode mode; do
    wd=$(unfinished_switch_dir production)
    echo 0 > "$wd/install-rc"
    chmod "$env_mode" "$wd/.env"
    echo "MARIADB_PASSWORD=pw1" > "$wd/.env.dev"
    chmod "$copy_mode" "$wd/.env.dev"
    sed -i 's/echo "ENVIRONMENT=development" > .env/{ stat -c "mode %a" .env; grep APP_PORT .env; &; }/' "$wd/install"
    out=$(run_switch "$wd" dev) && rc=0 || rc=$?
    check "switch dev: an .env of $env_mode beside a copy of $copy_mode" "$rc" 0 "mode $mode"$'\n'"APP_PORT=28080"

    wd=$(unfinished_switch_dir development)
    echo 0 > "$wd/install-rc"
    chmod "$env_mode" "$wd/.env"
    echo "OLD=1" > "$wd/.env.dev"
    chmod "$copy_mode" "$wd/.env.dev"
    out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
    out=$(stat -c "mode %a" "$wd/.env.dev"; cat "$wd/.env.dev")
    check "switch standalone: an .env of $env_mode beside a copy of $copy_mode" "$rc" 0 \
        "mode $mode"$'\n'"ENVIRONMENT=development"
done <<'MODES'
644 644 644
644 600 600
644 400 600
644 640 600
644 604 600
600 644 600
640 644 600
640 640 600
664 664 664
MODES

# The copy gets its mode in the private folder, before anybody can open it. The
# mode of a link says nothing about the file behind it.
for target in dev standalone; do
    for kind in file link; do
        environment=production
        [ "$target" = dev ] || environment=development
        wd=$(unfinished_switch_dir "$environment")
        echo 0 > "$wd/install-rc"
        chmod 755 "$wd"
        chmod 644 "$wd/.env"
        echo "MARIADB_PASSWORD=pw1" > "$wd/credentials"
        chmod 600 "$wd/credentials"
        if [ "$kind" = link ]; then
            ln -s credentials "$wd/.env.dev"
        else
            mv "$wd/credentials" "$wd/.env.dev"
        fi
        # shellcheck disable=SC2016  # expansions belong to the generated mv stub
        stub_into "$wd/stub" mv 'case "$3" in .env | .env.dev) stat -c "moved with %a" "${2%/*}" "$2" ;; esac; exec /bin/mv "$@"'
        out=$(run_switch "$wd" "$target") && rc=0 || rc=$?
        check "switch $target: the copy is private before it is in place ($kind)" "$rc" 0 \
            "moved with 700"$'\n'"moved with 600"
    done
done

wd=$(unfinished_switch_dir development)
echo 0 > "$wd/install-rc"
chmod 644 "$wd/.env"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
out=$(stat -c "mode %a" "$wd/.env.dev")
check "switch standalone: a first copy keeps the mode of the .env" "$rc" 0 "mode 644"

wd=$(unfinished_switch_dir production)
rm "$wd/.env"
echo 0 > "$wd/install-rc"
echo "MARIADB_PASSWORD=pw1" > "$wd/.env.dev"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
out=$(stat -c "mode %a" "$wd/.env")
check "switch dev: a new .env beside a copy is private" "$rc" 0 "mode 600"

# Default passwords would replace the real ones. Root can read every file.
if [ "$(id -u)" -ne 0 ]; then
    for target in dev standalone; do
        wd=$(unfinished_switch_dir "$([ "$target" = dev ] && echo production || echo development)")
        echo 0 > "$wd/install-rc"
        echo "MARIADB_PASSWORD=pw1" > "$wd/.env.dev"
        chmod 000 "$wd/.env.dev"
        out=$(run_switch "$wd" "$target") && rc=0 || rc=$?
        check "switch $target: a copy that the caller cannot read" "$rc" 1 "The file .env.dev cannot be read."
        out=$(cat "$wd/docker.log" 2>/dev/null) || true
        check_absent "switch $target: the stack keeps running" 0 0 "docker compose down"
        chmod 600 "$wd/.env.dev"
        out=$(cat "$wd/.env.dev")
        check "switch $target: the copy stays" 0 0 "MARIADB_PASSWORD=pw1"
    done
fi

# The .env of the standalone mode has no credentials of the dev database.
wd=$(unfinished_switch_dir development)
echo 0 > "$wd/install-rc"
printf '%s\n' PMA_PORT=50099 MARIADB_ROOT_PASSWORD=root1 MARIADB_DATABASE=tree MARIADB_USER=ann MARIADB_PASSWORD=pw1 >> "$wd/.env"
chmod 600 "$wd/.env"
# An earlier copy that others can read must not pass its mode on.
: > "$wd/.env.dev"
chmod 644 "$wd/.env.dev"
exec 8< "$wd/.env.dev"
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
out=$(cat <&8)
exec 8<&-
check_absent "switch standalone: nobody who opened the former copy reads the new one" "$rc" 0 "MARIADB_PASSWORD"
out=$(stat -c %a "$wd/.env.dev" 2>&1) || true
check "switch standalone: the copy of the dev .env stays private" "$rc" 0 "600"
printf '%s\n' APP_PORT=8080 EDITION=core DEV_DOMAIN=new.example >> "$wd/.env"
echo "DEV_DOMAIN=old.example" >> "$wd/.env.dev"
# A failed switch must not replace the kept values.
echo 4 > "$wd/install-rc"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
echo 0 > "$wd/install-rc"
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch dev: the port and the edition of the standalone mode stay" "$rc" 0 "--edition core" "--port 8080" \
    "--dev-domain new.example"
check "switch dev: the values of the dev mode come back" "$rc" 0 "--pma-port 50099" \
    "--mariadb-database tree --mariadb-user ann" "passwords: root1 pw1"

# Without a file beforehand there is none to put back. An .env of the dev mode
# that stays would make the next call take the folder for a dev setup.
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
check "switch: a failed switch without a project name" "$rc" 4 "    docker compose up -d" "    ./switch dev" "project: wd"
check_absent "switch: a derived project name is not printed as a command" 0 0 "COMPOSE_PROJECT_NAME="

# Without copies there is no way back, so the old stack keeps running.
wd=$(unfinished_switch_dir production)
stub_into "$wd/stub" mktemp 'echo "mktemp failed" >&2; exit 1'
out=$(run_switch "$wd" dev) && rc=0 || rc=$?
check "switch: a folder that cannot be written" "$rc" 1 "mktemp failed"
check_no_docker_calls "switch: a folder that cannot be written keeps the old stack"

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
stub_into "$wd/stub" docker '[[ "$2" =~ ^(ps|config|ls)$ ]] || echo "docker $* with $(head -n 1 compose.yaml)" >> docker.log; [ "$1" != kill ]'
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check_docker_calls "switch: a failed switch stops the installer before the containers" \
    $'docker compose down with old compose\ndocker kill 4711 with new compose\ndocker compose down --remove-orphans --timeout 120 with new compose'

# A container that fills its volume for the first time finishes that before it
# is stopped.
wd=$(unfinished_switch_dir development)
# shellcheck disable=SC2016  # expansions belong to the generated docker stub
stub_into "$wd/stub" docker '
    [[ "$2" =~ ^(config|ls)$ ]] || echo "docker $2" >> docker.log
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
stub_into "$wd/stub" docker 'case "$2" in ps) echo starting ;; config | ls) ;; *) echo "docker $2" >> docker.log ;; esac'
stub_into "$wd/stub" sleep ':'
out=$(run_switch "$wd" standalone) && rc=0 || rc=$?
check_docker_calls "switch: a container that stays in its start is stopped" $'docker down\ndocker down'

# The reader ends while the installer runs, as tee does at Ctrl+C.
wd=$(unfinished_switch_dir development)
stub_into "$wd" install 'echo "new compose" > compose.yaml; echo installer; sleep 1; exit 4'
# shellcheck disable=SC2016  # expansions belong to the generated docker stub
stub_into "$wd/stub" docker 'if grep -q new compose.yaml; then echo stopping >&2; echo stopping; fi; [[ "$2" =~ ^(ps|config|ls)$ ]] || echo "$*" >> docker.log'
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
# shellcheck disable=SC2016  # expansions belong to the generated mv stub
stub_into "$wd/stub" mv '[[ "$2" == */committed.* ]] && exec /bin/mv "$@"; exit 1'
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
    "docker run --rm --pull=always -e WORK_DIR=/webtrees -e HOST_SSH_DIR=/dev/null -e HOST_GITCONFIG=/dev/null "

out=$("${macos_bash[@]}" -t "$CI_IMAGE_BASH_MACOS" \
    bash -c 'PATH=/stub:$PATH exec bash /launcher' 2>&1) && rc=0 || rc=$?
check "install: started in a terminal passes the terminal flags on" "$rc" 0 \
    "docker run --rm --pull=always -it -e WORK_DIR=/webtrees"

# Docker creates a missing source of a mount as a folder of the root user.
out=$("${macos_bash[@]}" "$CI_IMAGE_BASH_MACOS" \
    bash -c 'mkdir ~/.ssh; : > ~/.gitconfig; PATH=/stub:$PATH exec bash /launcher' 2>&1) && rc=0 || rc=$?
check "install: names the SSH and Git configuration of the caller" "$rc" 0 \
    "-e HOST_SSH_DIR=/root/.ssh -e HOST_GITCONFIG=/root/.gitconfig "

# Docker could have created the missing file of an older dev mode as a folder.
out=$("${macos_bash[@]}" "$CI_IMAGE_BASH_MACOS" \
    bash -c 'mkdir ~/.gitconfig; PATH=/stub:$PATH exec bash /launcher' 2>&1) && rc=0 || rc=$?
check "install: a folder is no Git configuration" "$rc" 0 "-e HOST_GITCONFIG=/dev/null "

# A mount of ${HOME}/.ssh without HOME lets Docker create the folder /.ssh.
out=$("${macos_bash[@]}" "$CI_IMAGE_BASH_MACOS" \
    bash -c 'mkdir /.ssh; : > /.gitconfig; unset HOME; PATH=/stub:$PATH exec bash /launcher' 2>&1) && rc=0 || rc=$?
check "install: runs without a home folder" "$rc" 0 \
    "-e HOST_SSH_DIR=/dev/null -e HOST_GITCONFIG=/dev/null "

out=$("${macos_bash[@]}" -e DEV_DB_ROOT_PASSWORD=hidden1 -e DEV_DB_PASSWORD=hidden2 "$CI_IMAGE_BASH_MACOS" \
    bash -c 'PATH=/stub:$PATH exec bash /launcher' 2>&1) && rc=0 || rc=$?
check "install: passes the database passwords on by name" "$rc" 0 "-e DEV_DB_ROOT_PASSWORD -e DEV_DB_PASSWORD "
check_absent "install: no database password in the arguments of docker" "$rc" 0 "hidden"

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
