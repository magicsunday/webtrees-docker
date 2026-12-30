#!/usr/bin/env bash
# Joins the images of all platforms to one multi-arch image and moves its tags.
#
# Usage: publish-manifest.sh <image> <digest directory> <platforms> <tag>...
#
# The build jobs push each platform by digest only and hand the digest over as
# a file of that name in the directory. The platforms of one manifest so come
# from one run, also when failed jobs of it are started again.
#
# The first tag is the one that is checked for the attestations afterwards: a
# join can drop the SBOM and provenance of the platform images while every
# step stays green.

set -euo pipefail

if [ "$#" -lt 4 ]; then
    echo "usage: publish-manifest.sh <image> <digest directory> <platforms> <tag>..." >&2
    exit 1
fi

image=$1
directory=$2
platforms=$3
shift 3

if [[ ! "$platforms" =~ ^[1-9][0-9]*$ ]]; then
    echo "::error::platform count is no number: '$platforms'" >&2
    exit 1
fi

tag_args=()
for tag in "$@"; do
    if [[ ! "$tag" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "::error::tag '$tag' contains characters outside [A-Za-z0-9._-]" >&2
        exit 1
    fi
    tag_args+=(-t "${image}:${tag}")
done
first="${image}:$1"

sources=()
for file in "$directory"/*; do
    [ -e "$file" ] || continue
    digest=${file##*/}
    if [[ ! "$digest" =~ ^[0-9a-f]{64}$ ]]; then
        echo "::error::not a digest: $digest" >&2
        exit 1
    fi
    sources+=("${image}@sha256:${digest}")
done
if [ "${#sources[@]}" -ne "$platforms" ]; then
    echo "::error::expected ${platforms} digests for ${first}, found ${#sources[@]}" >&2
    exit 1
fi

docker buildx imagetools create "${tag_args[@]}" "${sources[@]}"

# A failed inspect is told apart from dropped attestations, so that an outage
# of the registry does not read as a broken image.
raw=$(docker buildx imagetools inspect "$first" --raw) || raw=""
if [ -z "$raw" ]; then
    echo "::error::could not inspect ${first}, so the SBOM and provenance attestations are unverified" >&2
    exit 1
fi
count=$(jq '[.manifests[]? | select(.annotations["vnd.docker.reference.type"] == "attestation-manifest")] | length' <<<"$raw") || {
    echo "::error::could not parse the manifest of ${first}, so the SBOM and provenance attestations are unverified" >&2
    exit 1
}
if [ "$count" -lt "$platforms" ]; then
    echo "::error::merged tag ${first} carries ${count} attestation manifests (expected ${platforms}), imagetools create dropped them" >&2
    exit 1
fi
echo "attestation gate: ${first} carries ${count} attestation manifests"
