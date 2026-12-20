#!/usr/bin/env bash
# Asserts _DEFAULT_PORT / _FALLBACK_PORT mirrors agree across every
# documented site. Invoked by `make ci-port-default-lockstep`.
#
# Source of truth: installer/webtrees_installer/flow.py:_DEFAULT_PORT
# and _FALLBACK_PORT. The mirror block at flow.py:74-82 documents
# every file that must carry the same literal; this target enforces
# the discipline programmatically.

# shellcheck source=scripts/lib/lockstep.sh
source "$(dirname "$0")/../lib/lockstep.sh"
lockstep_init "$@"

pair=$(./scripts/lockstep/parse-port-defaults.sh)
default_port=${pair%:*}
fallback_port=${pair#*:}
echo "  canonical default: $default_port, fallback: $fallback_port"

# The upgrade launcher is disabled until issue 300 is resolved and has no
# port default. Add it back to this inventory when it reads one again.
default_sites="compose.publish.yaml install switch README.md docs/customizing.md docs/developing.md docs/env-vars.md templates/portainer/compose.yaml"
fallback_sites="README.md"

missing=""
for f in $default_sites; do
    grep -qFw "$default_port" "$f" 2>/dev/null \
        || missing="$missing $f(default)"
done
for f in $fallback_sites; do
    grep -qFw "$fallback_port" "$f" 2>/dev/null \
        || missing="$missing $f(fallback)"
done

if [ -n "$missing" ]; then
    echo "::error::Port-default lockstep drift — these sites do not carry the canonical value:$missing" >&2
    exit 1
fi
