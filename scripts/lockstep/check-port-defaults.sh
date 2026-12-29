#!/usr/bin/env bash
# Asserts that every documented site carries the default port. Invoked by `make ci-port-default-lockstep`.
#
# Source of truth: the `port=${port:-…}` line of install.

# shellcheck source=scripts/lib/lockstep.sh
source "$(dirname "$0")/../lib/lockstep.sh"
lockstep_init "$@"

default_port=$(sed -nE 's/^[[:space:]]*port=\$\{port:-([0-9]+)\}$/\1/p' install)
[ -n "$default_port" ] || {
    echo "::error::Could not read the default port from install" >&2
    exit 1
}
echo "  canonical default: $default_port"

default_sites="compose.publish.yaml README.md docs/env-vars.md docs/portainer.md"

missing=""
for f in $default_sites; do
    grep -qFw "$default_port" "$f" 2>/dev/null \
        || missing="$missing $f(default)"
done

if [ -n "$missing" ]; then
    echo "::error::Port-default lockstep drift — these sites do not carry the canonical value:$missing" >&2
    exit 1
fi
