#!/usr/bin/env bash
# Tests how `install` finds the address of this computer in the home network. The
# functions are loaded from there, and stand-ins answer for `ip` and `ipconfig`.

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
for name in _filter_lan_ipv4 _default_route_ipv4 _macos_lan_ipv4 lan_address; do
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

# ──────────────────────────────────────────────────────────────────────
# The order of the probes, and the cases without an address
# ──────────────────────────────────────────────────────────────────────

# Stand-ins for the name of the kernel and for `hostname`.
# shellcheck disable=SC2329,SC2034  # called by lan_address, which reads the variable
read() { kernel=$KERNEL; }
# shellcheck disable=SC2329  # called by lan_address
hostname() { echo "172.17.0.1 192.168.1.60"; }

# address <kernel> <routes> <address of en0> [<DOCKER_HOST>]
# shellcheck disable=SC2034 # lan_address reads DOCKER_HOST.
address() {
    local KERNEL=$1 ROUTES=$2 ADDRESSES=${3:+en0=$3} DOCKER_HOST=${4:-} FAILS=""
    lan_address
}
route=$'default via 192.168.1.1 dev eth0\n'

run_test "address: the default route goes first" "192.168.1.50" "$(address 6.1.0 "$route" 192.168.10.8)"
run_test "address: then the list of hostname" "192.168.1.60" "$(address 6.1.0 '' 192.168.10.8)"
run_test "address: a socket of this computer" "192.168.1.50" "$(address 6.1.0 "$route" '' unix:///run/docker.sock)"
run_test "address: Docker on another computer" "" "$(address 6.1.0 "$route" '' ssh://other)"
run_test "address: Linux in Windows" "" "$(address 5.15.0-microsoft-standard-WSL2 "$route" '')"
# shellcheck disable=SC2329  # called by lan_address
hostname() { return 1; }
run_test "address: then macOS" "192.168.10.8" "$(address 24.0.0 '' 192.168.10.8)"
run_test "address: none" "" "$(address 24.0.0 '' '')"

echo
total=$((pass + fail))
if [ "$fail" -ne 0 ]; then
    echo "$pass passed, $fail failed (of $total)"
    exit 1
fi
echo "$pass passed, 0 failed"
