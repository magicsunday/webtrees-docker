#!/usr/bin/env bash
# Bash-level regression tests for the HOST_LAN_IP detection block in
# `install` (issue #134). The Python boundary already re-validates
# semantics, so a bash-side regression degrades the user experience
# from "LAN URL emitted" to "LAN URL silently missing" rather than a
# wrong URL — but the awk filter is still the first gate and the
# regex lines are easy to drop accidentally during a refactor.
#
# Coverage:
#   - `_filter_lan_ipv4`: 127/8, 172.16/12, 100.64/10, 169.254/16
#     dropped; first remaining IPv4 picked.
#   - `_default_route_ipv4` and `_macos_lan_ipv4` against stand-ins for
#     `ip` and `ipconfig`.
#   - DOCKER_HOST scheme classification: ssh://, tcp://, http://,
#     https://, fd:// → skip; unix://, unix:///custom, empty → run.
#   - WSL osrelease probe: `microsoft` and `wsl` (any case) → skip;
#     plain Linux kernel string → run.
#   - Cloud dev-env probe: CODESPACES / GITHUB_CODESPACES /
#     GITPOD_WORKSPACE_ID / REMOTE_CONTAINERS / DEVCONTAINER set → skip.
#   - WSL2 + Docker Desktop powershell.exe probe (#137):
#     CRLF-strip + same awk block-list as `hostname -I`. The actual
#     powershell.exe invocation isn't exercised (Linux CI has no
#     interop layer); the input-parsing + filter chain is.
#
# The three helpers are loaded from `install`. The scheme, WSL and cloud
# probes are inline there, so their cases run copies kept in this file.

set -o errexit -o nounset -o pipefail

fail=0
pass=0

run_test() {
    local name=$1 expected=$2 actual=$3
    if [ "$expected" = "$actual" ]; then
        echo "PASS  $name"
        pass=$((pass + 1))
    else
        echo "FAIL  $name"
        echo "        expected: ${expected@Q}"
        echo "        actual:   ${actual@Q}"
        fail=$((fail + 1))
    fi
}

# Load the helpers from the launcher without running it.
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
for name in _filter_lan_ipv4 _default_route_ipv4 _macos_lan_ipv4; do
    definition=$(sed -n "/^$name() {\$/,/^}\$/p" "$repo_root/install")
    if [ -z "$definition" ]; then
        echo "install does not define $name" >&2
        exit 1
    fi
    eval "$definition"
done

# ──────────────────────────────────────────────────────────────────────
# awk IPv4-filter matrix
# ──────────────────────────────────────────────────────────────────────

run_test "awk: only-loopback yields empty" "" \
    "$(_filter_lan_ipv4 '127.0.0.1')"

run_test "awk: docker-bridge-first then real LAN" "192.168.1.5" \
    "$(_filter_lan_ipv4 '172.17.0.1 192.168.1.5')"

run_test "awk: CGNAT (100.64.0.1) skipped, real LAN picked" "10.0.0.5" \
    "$(_filter_lan_ipv4 '100.64.0.1 10.0.0.5')"

run_test "awk: link-local (169.254.x) skipped, real LAN picked" "192.168.178.25" \
    "$(_filter_lan_ipv4 '169.254.1.1 192.168.178.25')"

run_test "awk: 172.15.x.x is OUT of docker block (172.16/12)" "172.15.0.1" \
    "$(_filter_lan_ipv4 '172.15.0.1')"

run_test "awk: 172.32.x.x is OUT of docker block" "172.32.0.1" \
    "$(_filter_lan_ipv4 '172.32.0.1')"

run_test "awk: 100.128.x.x is OUT of CGNAT block (100.64/10)" "100.128.0.1" \
    "$(_filter_lan_ipv4 '100.128.0.1')"

run_test "awk: empty input yields empty" "" \
    "$(_filter_lan_ipv4 '')"

run_test "awk: multi-NIC picks first valid" "192.168.1.10" \
    "$(_filter_lan_ipv4 '192.168.1.10 10.0.0.5 172.17.0.1')"

run_test "awk: IPv6-only string yields empty (only-IPv4 by shape)" "" \
    "$(_filter_lan_ipv4 'fe80::1')"

# ──────────────────────────────────────────────────────────────────────
# Address of the default route interface, issue #135 (preferred path
# before the `hostname -I` heuristic).
# ──────────────────────────────────────────────────────────────────────

# Stand-in for `ip`. ROUTES holds the default routes, an empty value stands for
# a host without one. A route or address query fails when its name is in FAILS.
# shellcheck disable=SC2329  # called by _default_route_ipv4
ip() {
    case "$*" in
        "-4 -o route show default")
            [ "$FAILS" != route ] || return 1
            printf '%s' "$ROUTES"
            ;;
        "-4 -o addr show dev eth0")
            [ "$FAILS" != addr ] || return 1
            printf '%s\n' \
                '2: eth0    inet 192.168.1.50/24 brd 192.168.1.255 scope global eth0' \
                '2: eth0    inet 192.168.1.51/24 scope global secondary eth0'
            ;;
        "-4 -o addr show dev wg0")
            printf '%s\n' '5: wg0    inet 10.8.0.2/24 scope global wg0'
            ;;
        *) return 1 ;;
    esac
}

# Prints the address and the exit code, a failing query must not end the
# launcher, which runs under errexit.
default_route() {
    local ROUTES=$1 FAILS=${2:-} address status=0
    address=$(_default_route_ipv4) || status=$?
    echo "$address/$status"
}

run_test "default route: first address of the interface" "192.168.1.50/0" \
    "$(default_route $'default via 192.168.1.1 dev eth0 proto dhcp\n')"
run_test "default route: over a tunnel" "10.8.0.2/0" \
    "$(default_route $'default via 10.0.0.1 dev wg0\n')"
run_test "default route: the first of two routes wins" "192.168.1.50/0" \
    "$(default_route $'default via 192.168.1.1 dev eth0\ndefault via 10.0.0.1 dev wg0\n')"
run_test "default route: a line without an interface" "/0" \
    "$(default_route $'default via 192.168.1.1 weird\n')"
run_test "default route: no route" "/0" \
    "$(default_route '')"
run_test "default route: the route query fails" "/0" \
    "$(default_route $'default via 192.168.1.1 dev eth0\n' route)"
run_test "default route: the address query fails" "/0" \
    "$(default_route $'default via 192.168.1.1 dev eth0\n' addr)"

# ──────────────────────────────────────────────────────────────────────
# DOCKER_HOST scheme classification — case statement from install:151-153
# (after the printf|sed|tr|tr normalisation pipeline).
# ──────────────────────────────────────────────────────────────────────

# Reproduces the normalise-then-classify chain from install:144-153.
classify_docker_host() {
    local dh=$1
    local lc
    lc=$(printf '%s' "$dh" \
        | sed -e 's/^[^a-zA-Z0-9]*//' 2>/dev/null \
        | tr -d '[:space:]' 2>/dev/null \
        | tr '[:upper:]' '[:lower:]' 2>/dev/null) || { echo "skip"; return; }
    case "$lc" in
        ssh://*|tcp://*|http://*|https://*|fd://*) echo "skip" ;;
        *) echo "run" ;;
    esac
}

run_test "DOCKER_HOST=ssh://daemon  → skip" "skip" \
    "$(classify_docker_host 'ssh://daemon')"
run_test "DOCKER_HOST=SSH://daemon  (uppercase) → skip" "skip" \
    "$(classify_docker_host 'SSH://daemon')"
run_test "DOCKER_HOST=tcp://x:2375  → skip" "skip" \
    "$(classify_docker_host 'tcp://x:2375')"
run_test "DOCKER_HOST=http://x      → skip" "skip" \
    "$(classify_docker_host 'http://x')"
run_test "DOCKER_HOST=https://x     → skip" "skip" \
    "$(classify_docker_host 'https://x')"
run_test "DOCKER_HOST=fd://3        → skip" "skip" \
    "$(classify_docker_host 'fd://3')"
run_test "DOCKER_HOST=unix:///var/run/docker.sock → run" "run" \
    "$(classify_docker_host 'unix:///var/run/docker.sock')"
run_test "DOCKER_HOST=unix:///custom/sock  → run" "run" \
    "$(classify_docker_host 'unix:///custom/sock')"
run_test "DOCKER_HOST=''            → run (detection proceeds)" "run" \
    "$(classify_docker_host '')"
# Paste-pollution prefixes from #134 / #117 R8.
run_test "DOCKER_HOST=$'\\nssh://daemon' (newline prefix) → skip" "skip" \
    "$(classify_docker_host $'\nssh://daemon')"
run_test "DOCKER_HOST=' ssh://daemon ' (whitespace pad) → skip" "skip" \
    "$(classify_docker_host ' ssh://daemon ')"
run_test "DOCKER_HOST=$'\\xc2\\xa0ssh://daemon' (NBSP prefix) → skip" "skip" \
    "$(classify_docker_host $'\xc2\xa0ssh://daemon')"

# ──────────────────────────────────────────────────────────────────────
# WSL osrelease probe — install:154-158
# ──────────────────────────────────────────────────────────────────────

wsl_probe() {
    # mimic `grep -qi -e microsoft -e wsl` against a fixture string
    local osrelease=$1
    if grep -qi -e microsoft -e wsl <<<"$osrelease"; then
        echo "skip"
    else
        echo "run"
    fi
}

run_test "WSL osrelease: 'microsoft-standard-WSL2'      → skip" "skip" \
    "$(wsl_probe 'microsoft-standard-WSL2')"
run_test "WSL osrelease: 'Microsoft' (PascalCase)       → skip" "skip" \
    "$(wsl_probe 'Microsoft')"
run_test "WSL osrelease: '5.15.0-WSL2-something'        → skip" "skip" \
    "$(wsl_probe '5.15.0-WSL2-something')"
run_test "WSL osrelease: plain Linux kernel             → run"  "run" \
    "$(wsl_probe '6.1.0-12-amd64')"

# ──────────────────────────────────────────────────────────────────────
# Cloud dev-env probe — install:166-169
# ──────────────────────────────────────────────────────────────────────

devenv_probe() {
    # Reproduces the `[ -n "${CODESPACES:-}${GITHUB_CODESPACES:-}..." ]`
    # bash test by sourcing the joined env into a subshell.
    eval "$1"
    if [ -n "${CODESPACES:-}${GITHUB_CODESPACES:-}${GITPOD_WORKSPACE_ID:-}${REMOTE_CONTAINERS:-}${DEVCONTAINER:-}" ]; then
        echo "skip"
    else
        echo "run"
    fi
}

run_test "CODESPACES=true              → skip" "skip" \
    "$(devenv_probe 'CODESPACES=true')"
run_test "GITHUB_CODESPACES=true       → skip" "skip" \
    "$(devenv_probe 'GITHUB_CODESPACES=true')"
run_test "GITPOD_WORKSPACE_ID=xyz      → skip" "skip" \
    "$(devenv_probe 'GITPOD_WORKSPACE_ID=xyz')"
run_test "REMOTE_CONTAINERS=true       → skip" "skip" \
    "$(devenv_probe 'REMOTE_CONTAINERS=true')"
run_test "DEVCONTAINER=true            → skip" "skip" \
    "$(devenv_probe 'DEVCONTAINER=true')"
run_test "no dev-env var set           → run"  "run" \
    "$(devenv_probe ':')"

# ──────────────────────────────────────────────────────────────────────
# WSL2 + Docker Desktop powershell.exe probe — issue #137.
# The probe pipes powershell.exe stdout through `tr -d '\r\n'` and
# then through the same awk block-list as `hostname -I`. Tests
# exercise the post-CRLF-strip + filter chain against representative
# powershell.exe outputs; the actual powershell.exe invocation can't
# run on Linux CI.
# ──────────────────────────────────────────────────────────────────────

# Reproduces install's powershell.exe probe under the WSL2 osrelease
# branch: `tr -d '\r\n'` strips Windows CRLF, then `_filter_lan_ipv4`
# applies the shared block-list. The CRLF strip is the only step the
# WSL2 probe adds on top of `_filter_lan_ipv4`, so compose rather than
# re-implement the block-list a second time inside this test file.
winhost_filter() {
    local stripped
    stripped=$(printf '%s' "$1" | tr -d '\r\n')
    _filter_lan_ipv4 "$stripped"
}

run_test "winhost: '192.168.178.50\\r\\n' (Windows CRLF) → 192.168.178.50" "192.168.178.50" \
    "$(winhost_filter $'192.168.178.50\r\n')"
run_test "winhost: '10.0.0.5\\r' (bare CR)              → 10.0.0.5"        "10.0.0.5" \
    "$(winhost_filter $'10.0.0.5\r')"
run_test "winhost: '192.168.1.10' (no CR)                → 192.168.1.10"   "192.168.1.10" \
    "$(winhost_filter '192.168.1.10')"
run_test "winhost: empty (no DHCP adapter)               → empty"          "" \
    "$(winhost_filter '')"
run_test "winhost: '\\r\\n' (whitespace-only)            → empty"          "" \
    "$(winhost_filter $'\r\n')"
run_test "winhost: 'fe80::1\\r\\n' (IPv6, not IPv4)      → empty"          "" \
    "$(winhost_filter $'fe80::1\r\n')"
run_test "winhost: '127.0.0.1\\r\\n' (loopback)          → empty"          "" \
    "$(winhost_filter $'127.0.0.1\r\n')"
run_test "winhost: '172.17.0.1\\r\\n' (docker bridge)    → empty"          "" \
    "$(winhost_filter $'172.17.0.1\r\n')"
run_test "winhost: '169.254.1.1\\r\\n' (APIPA)           → empty"          "" \
    "$(winhost_filter $'169.254.1.1\r\n')"

# ──────────────────────────────────────────────────────────────────────

# macOS probe
# ──────────────────────────────────────────────────────────────────────

# Stand-in for `ipconfig`. ADDRESSES maps interfaces to addresses, every other
# interface has none and fails like the real command.
# shellcheck disable=SC2329  # called by _macos_lan_ipv4
ipconfig() {
    local entry
    [ "$1" = getifaddr ] || return 1
    for entry in $ADDRESSES; do
        if [ "${entry%%=*}" = "$2" ]; then
            echo "${entry#*=}"
            return 0
        fi
    done
    return 1
}

macos_address() {
    local ADDRESSES=$1 address status=0
    address=$(_macos_lan_ipv4) || status=$?
    echo "$address/$status"
}

run_test "macOS: an adapter on a later interface" "192.168.10.8/0" \
    "$(macos_address 'en6=192.168.10.8')"
run_test "macOS: the first interface with an address wins" "192.168.10.1/0" \
    "$(macos_address 'en1=192.168.10.1 en6=192.168.10.8')"
run_test "macOS: no interface has an address" "/0" \
    "$(macos_address '')"

echo
total=$((pass + fail))
if [ "$fail" -ne 0 ]; then
    echo "$pass passed, $fail failed (of $total)"
    exit 1
fi
echo "$pass passed, 0 failed"
