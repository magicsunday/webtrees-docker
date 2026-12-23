#!/usr/bin/env bash
# Asserts that every Dockerfile `ADD` of a remote file carries a SHA-256
# checksum, so that a build stops when the download is not the pinned file.
# Invoked by `make ci-remote-adds-lockstep`.

# shellcheck source=scripts/lib/lockstep.sh
source "$(dirname "$0")/../lib/lockstep.sh"
lockstep_init "$@"

unpinned=""
for dockerfile in Dockerfile installer/Dockerfile; do
    # The checksum and the URL may stand on different continued lines.
    instructions=$(sed -e ':join' -e '/\\$/{N;s/\\\n/ /;b join' -e '}' "$dockerfile")
    remote_adds=$(grep -iE '^[[:space:]]*ADD[[:space:]].*https?://' <<<"$instructions" || true)
    unpinned+=$(grep -vE -- '--checksum=sha256:[0-9a-f]{64}[[:space:]]' <<<"$remote_adds" || true)
done

if [ -n "$unpinned" ]; then
    echo "::error::A Dockerfile adds a remote file without a SHA-256 checksum:" >&2
    printf '%s\n' "$unpinned" >&2
    exit 1
fi
