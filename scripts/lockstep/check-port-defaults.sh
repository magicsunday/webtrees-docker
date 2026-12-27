#!/usr/bin/env bash
# Asserts that every documented site carries _DEFAULT_PORT. Invoked by `make ci-port-default-lockstep`.
#
# Source of truth: installer/webtrees_installer/flow.py:_DEFAULT_PORT.
# The comment above _DEFAULT_PORT lists the mirrors
# for a reader, default_sites below is checked.

# shellcheck source=scripts/lib/lockstep.sh
source "$(dirname "$0")/../lib/lockstep.sh"
lockstep_init "$@"

pair=$(./scripts/lockstep/parse-port-defaults.sh)
default_port=${pair%:*}
echo "  canonical default: $default_port"

# The upgrade launcher is disabled until issue 300 is resolved and has no
# port default. Add it back to this inventory when it reads one again.
default_sites="compose.publish.yaml install README.md docs/developing.md docs/env-vars.md templates/portainer/compose.yaml"

missing=""
for f in $default_sites; do
    grep -qFw "$default_port" "$f" 2>/dev/null \
        || missing="$missing $f(default)"
done

if [ -n "$missing" ]; then
    echo "::error::Port-default lockstep drift — these sites do not carry the canonical value:$missing" >&2
    exit 1
fi
