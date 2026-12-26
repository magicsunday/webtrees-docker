#!/usr/bin/env bash
# Asserts the nginx healthcheck start_period matches between the macro of the
# installer templates and the Portainer template.
# Invoked by `make ci-healthcheck-lockstep`.
#
# The macro file has Jinja braces, which yq cannot read, so sed picks the line there.

# shellcheck source=scripts/lib/lockstep.sh
source "$(dirname "$0")/../lib/lockstep.sh"
lockstep_init "$@"

portainer_value=$(docker run --rm -v "$repo_root:/work:ro" -w /work "$CI_IMAGE_YQ" \
    '.services.nginx.healthcheck.start_period' templates/portainer/compose.yaml)
# `|| true` after the grep prevents pipefail from aborting the
# assignment when the template silently drops the `start_period:`
# key — the explicit empty-value check below is the canonical error
# surface. Without this, set -euo pipefail would short-circuit the
# script with no `::error::` annotation.
# `sed -n '/nginx_healthcheck/,/endmacro/p'` walks from the macro
# header to its terminator; `grep -E '^[[:space:]]+start_period:'`
# then picks the line. The macro file is a single source of truth
# for both standalone + traefik, so one extraction covers both.
# `|| true` after the grep prevents pipefail from aborting the
# assignment when the macro silently drops the `start_period:` key.
# Anchor the sed range against the Jinja `{%- macro nginx_healthcheck(`
# header AND `{%- endmacro -%}` terminator rather than substring
# matches — otherwise a stray comment containing "macro nginx_healthcheck"
# above the real definition would shift the start address.
macro_value=$(sed -n '/{%- macro nginx_healthcheck(/,/{%- endmacro -%}/p' \
    installer/webtrees_installer/templates/_compose_macros.j2 \
    | { grep -E '^[[:space:]]+start_period:' || true; } \
    | head -1 | awk '{print $2}')

if [ -z "$portainer_value" ] || [ "$portainer_value" = "null" ] \
    || [ -z "$macro_value" ]; then
    echo "::error::healthcheck start_period not found (portainer='$portainer_value', macro='$macro_value')" >&2
    exit 1
fi

if [ "$portainer_value" != "$macro_value" ]; then
    echo "::error::nginx healthcheck start_period drift, portainer='$portainer_value' vs macro='$macro_value'" >&2
    exit 1
fi

echo "  canonical start_period: $macro_value"
