#!/usr/bin/env bash
# Prints the currently-pinned MariaDB X.Y minor from the canonical
# site (`compose.mariadb.yaml`).
# The cron workflow reads the pin through this script. The Python lockstep test
# matches the pin with a pattern of its own.
#
# Output: the X.Y minor on stdout (no newline beyond `echo`'s default),
# exit 0 on success.
# Exit 1 with an actionable `::error::` annotation if the canonical
# site cannot be parsed.

# shellcheck source=scripts/lib/lockstep.sh
source "$(dirname "$0")/../lib/lockstep.sh"
lockstep_init "$@"

canonical="${repo_root}/compose.mariadb.yaml"

[ -f "$canonical" ] || {
    echo "::error::parse-mariadb-pin: canonical compose file missing at ${canonical}" >&2
    exit 1
}

# Anchor against the `image:` directive so a comment line carrying
# `mariadb:X.Y` (e.g. the BYOD bind-mount explainer) cannot be
# misread by `head -1`. The regex tolerates a trailing comment and
# rejects X.Y.Z patch-pinned variants — the rolling-minor pin is the
# project's contract. _PIN_RE in tests/python/test_mariadb_pin_lockstep.py
# accepts the same line shapes, change both together.
#
# `|| true` keeps the script alive under set -euo pipefail when grep
# finds zero matches, so the `[ -z … ]` guard can produce the
# actionable error instead of leaking a raw shell exit.
pinned_minor=$( { grep -hE '^\s*image:\s*mariadb:[0-9]+\.[0-9]+([[:space:]]|$)' "$canonical" || true; } \
    | head -1 \
    | sed -E 's|^\s*image:\s*mariadb:([0-9]+\.[0-9]+).*|\1|')

if [ -z "$pinned_minor" ]; then
    echo "::error::parse-mariadb-pin: could not parse the mariadb pin from compose.mariadb.yaml — expected an 'image: mariadb:X.Y' line" >&2
    exit 1
fi

echo "$pinned_minor"
