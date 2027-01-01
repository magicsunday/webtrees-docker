#!/usr/bin/env bash
# Probes the current multi-arch digest of the base images whose patch
# releases reach the published images by a rebuild: `php:X.Y-fpm-alpine`
# for every PHP minor in dev/versions.json and `nginx:X.Y-alpine` for the
# minor in dev/nginx-version.json. It compares them against
# dev/php_digests.lock and dev/nginx_digests.lock and emits the moved tags
# as a workflow output. A new minor is reported as an issue instead, for
# PHP by check-php.yml and for nginx by check-nginx.yml.
#
# Required env vars:
#   GITHUB_OUTPUT  Path to the GHA outputs file (set by every
#                  workflow step automatically — required so the
#                  caller can branch on `lockfile_dirty` /
#                  `changes`).
#
# Side effects:
#   * Writes `$NEW_DIGESTS`, by default /tmp/new_digests, and
#     `$NEW_NGINX_DIGEST`, by default /tmp/new_nginx_digest (both consumed by
#     the lockfile-update step that follows in the same job).
#   * Emits `changes` (multi-line) + `lockfile_dirty=true` to
#     $GITHUB_OUTPUT when relevant.
#
# Exit codes:
#   0  Probe completed (possibly with no changes).
#   1  Hard failure: docker buildx imagetools inspect could not
#      read a digest for a tracked minor (Docker Hub outage, tag
#      removed upstream, daemon misconfigured). The caller's
#      `set -euo pipefail` propagates the exit code.

set -euo pipefail

: "${GITHUB_OUTPUT:?GITHUB_OUTPUT env var is required}"

# Pull every distinct PHP minor from versions.json.
versions=$(jq -r '.[].php' dev/versions.json | sort -u)
changes=""
# Tests point this at a directory of their own, so that runs on one host do not
# disturb each other.
new_digests=${NEW_DIGESTS:-/tmp/new_digests}
new_nginx_digest=${NEW_NGINX_DIGEST:-/tmp/new_nginx_digest}
: > "$new_digests"
: > "$new_nginx_digest"

# Reads the digest of an image and records it under `<minor>=` in the new
# file. A digest that differs from the line of the lock file counts as a
# change, a minor without a line is a new baseline.
#   $1 image reference  $2 minor  $3 name for the messages
#   $4 new file  $5 lock file
probe() {
    local image=$1 minor=$2 name=$3 new_file=$4 lock_file=$5 current previous
    # docker buildx imagetools inspect emits a multi-arch index
    # digest; that's stable across architectures and is what we
    # want to detect rolling-tag movement.
    current=$(docker buildx imagetools inspect "docker.io/library/${image}" \
        --format '{{ .Manifest.Digest }}' 2>/dev/null) || current=""
    [ -n "$current" ] || { echo "::error::failed to read digest for ${image}"; exit 1; }
    echo "${minor}=${current}" >> "$new_file"
    previous=$(grep "^${minor}=" "$lock_file" 2>/dev/null | cut -d= -f2- || echo "")
    if [ -n "$previous" ] && [ "$current" != "$previous" ]; then
        changes="${changes}${name} ($previous → $current)\n"
    elif [ -z "$previous" ]; then
        # No baseline digest yet. Seed the lockfile silently and do NOT
        # dispatch a rebuild. The minor-bump issue is the place to gate
        # the human review.
        echo "Seeding new digest for ${name} (no prior baseline)"
    fi
}

for ver in $versions; do
    probe "php:${ver}-fpm-alpine" "$ver" "$ver" "$new_digests" dev/php_digests.lock
done
nginx_base=$(jq -r .nginx_base dev/nginx-version.json)
probe "nginx:${nginx_base}-alpine" "$nginx_base" "nginx ${nginx_base}" \
    "$new_nginx_digest" dev/nginx_digests.lock
sort "$new_digests" > "${new_digests}.sorted"
mv "${new_digests}.sorted" "$new_digests"
if [ -n "$changes" ]; then
    {
        echo "changes<<EOF"
        printf '%b' "$changes"
        echo "EOF"
    } >> "$GITHUB_OUTPUT"
fi
if ! cmp -s "$new_digests" dev/php_digests.lock \
    || ! cmp -s "$new_nginx_digest" dev/nginx_digests.lock; then
    echo "lockfile_dirty=true" >> "$GITHUB_OUTPUT"
fi
