#!/usr/bin/env bash
# Writes the digest of a pushed platform image as a file of that name, in the
# form that publish-manifest.sh reads.
#
# Usage: write-digest.sh <sha256:…> <directory>

set -euo pipefail

digest=${1-}
directory=${2:?usage: write-digest.sh <digest> <directory>}

if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "::error::the build handed over no digest: '$digest'" >&2
    exit 1
fi

mkdir -p "$directory"
: > "$directory/${digest#sha256:}"
