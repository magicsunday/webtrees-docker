#!/usr/bin/env bash
# Asserts that every documented site carries the default port. Invoked by `make ci-port-default-lockstep`.
#
# Source of truth: the lines `readonly PORT_HTTPS=…` and `readonly PORT_PROXY=…` of install.

# shellcheck source=scripts/lib/lockstep.sh
source "$(dirname "$0")/../lib/lockstep.sh"
lockstep_init "$@"

missing=""
# check_sites <name in install> <file>...
check_sites() {
    local port file content
    port=$(sed -nE "s/^readonly $1=([0-9]+)$/\1/p" install)
    [ -n "$port" ] || {
        echo "::error::Could not read $1 from install" >&2
        exit 1
    }
    echo "  canonical $1: $port"
    shift
    for file in "$@"; do
        content=$(cat "$file" 2>/dev/null) || content=""
        # In a compose file only a setting counts, not a comment about it.
        [[ "$file" != *.yaml ]] || content=$(grep -v '^[[:space:]]*#' <<<"$content") || true
        grep -qFw "$port" <<<"$content" \
            || missing="$missing $file($port)"
    done
}

check_sites PORT_HTTPS compose.selfsigned.yaml README.md docs/env-vars.md docs/portainer.md
check_sites PORT_PROXY compose.publish.yaml docs/env-vars.md

if [ -n "$missing" ]; then
    echo "::error::Port-default lockstep drift — these sites do not carry the canonical value:$missing" >&2
    exit 1
fi
