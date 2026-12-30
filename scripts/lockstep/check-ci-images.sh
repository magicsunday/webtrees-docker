#!/usr/bin/env bash
# Asserts the CI tooling image pins in Make/images.mk and
# scripts/lib/images.env stay in sync (issue #120). Both files
# encode the same set of CI_IMAGE_* variables; this script extracts
# each side, sorts canonically, and diffs. A mismatch fails the
# build with the exact divergence rather than the operator
# discovering it via a half-bumped CI run weeks later.
#
# It also rejects a pin that is no release tag plus a sha256 digest. The
# language runtimes are exempt, see the filter below.

# shellcheck source=scripts/lib/lockstep.sh
source "$(dirname "$0")/../lib/lockstep.sh"
lockstep_init "$@"

mk=Make/images.mk
env=scripts/lib/images.env

[ -f "$mk" ] || { echo "::error::$mk not found" >&2; exit 1; }
[ -f "$env" ] || { echo "::error::$env not found" >&2; exit 1; }

# Extract `CI_IMAGE_X := value` from Make/images.mk and
# `CI_IMAGE_X="value"` from images.env, normalising both to the
# same `NAME=value` shape for sort+diff. The Make form uses ` := `
# with mandatory single space; the env form uses `=` with no
# surrounding whitespace. Both sides strip surrounding quotes.
# A pin in any other form stays in the list as written, so that it fails
# one of the checks below instead of passing unseen.
# Also an exported or indented line, so that it shows up as a line of its own.
pin_line='^[[:space:]]*(export[[:space:]]+)?CI_IMAGE_'

mk_pairs=$(grep -E "$pin_line" "$mk" \
    | sed -E 's/^([A-Z0-9_]+) +:= +(.*)$/\1=\2/' \
    | sort)

env_pairs=$(grep -E "$pin_line" "$env" \
    | sed -E 's/^([A-Z0-9_]+)="(.*)"$/\1=\2/' \
    | sort)

if [ "$mk_pairs" != "$env_pairs" ]; then
    echo "::error::CI image pins drifted between $mk and $env." >&2
    echo "::error::Run \`diff\` between the two files and reconcile." >&2
    echo "--- $mk" >&2
    printf '%s\n' "$mk_pairs" >&2
    echo "--- $env" >&2
    printf '%s\n' "$env_pairs" >&2
    exit 1
fi

# The Python and Node images follow the releases of their line on
# purpose, the reason is at each pin in Make/images.mk.
floating=$(grep -Ev \
    -e '^CI_IMAGE_(PYTHON|NODE)=' \
    -e '^CI_IMAGE_[A-Z0-9_]+=[^ #]+:v?[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$' \
    <<<"$mk_pairs" || true)
if [ -n "$floating" ]; then
    echo "::error::CI images without a release tag and a sha256 digest in $mk and $env:" >&2
    printf '%s\n' "$floating" >&2
    exit 1
fi
