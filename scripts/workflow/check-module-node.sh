#!/usr/bin/env bash
# Build and test a candidate module toolchain locally, without publishing it.
set -euo pipefail

if [[ $# -ne 2 || ! $1 =~ ^[0-9]+$ ]]; then
    echo "Usage: $0 <Node major> <module checkout>" >&2
    exit 2
fi
node_major=$1
module=$(git -C "$2" rev-parse --show-toplevel)
module_ref=$(git -C "$module" rev-parse HEAD)
repo=$(cd "$(dirname "$0")/../.." && pwd)
uid=$(id -u)
gid=$(id -g)
if [[ "$uid" == 0 ]]; then
    echo "Run as a non-root user so the ownership check is meaningful." >&2
    exit 2
fi

php_minor=$(jq -er '[.supported[][]] | unique | sort_by(split(".") | map(tonumber)) | last' \
    "$repo/dev/php-versions.json")
if [[ ! "$php_minor" =~ ^[0-9]+\.[0-9]+$ ]]; then
    echo "Could not select the newest supported PHP minor." >&2
    exit 1
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
checkout="$work/module"
git clone --quiet --no-hardlinks -- "$module" "$checkout"
git -C "$checkout" checkout --quiet --detach "$module_ref"

image=$(docker build --quiet --target module-base \
    --build-arg "NODE_VERSION=$node_major" \
    --build-arg "PHP_VERSION=$php_minor" "$repo")
# shellcheck disable=SC2016  # $1 and $actual belong to the container shell
docker run --rm --user "$uid:$gid" -e HOME=/tmp \
    -v "$checkout:/app" -w /app "$image" sh -eu -c '
        actual=$(node -p "process.versions.node.split(\".\")[0]")
        if [ "$actual" != "$1" ]; then
            echo "Expected Node $1, got Node $actual" >&2
            exit 1
        fi
        git config --global --add url."https://github.com/".insteadOf "git@github.com:"
        git config --global --add url."https://github.com/".insteadOf "ssh://git@github.com/"
        npm ci
        make build lang COMPOSE_RUN= COMPOSE_RUN_USER=
    ' module-check "$node_major"

changes=$(git -C "$checkout" status --porcelain)
if [[ -n "$changes" ]]; then
    printf 'The build or catalogue changed the checkout:\n%s\n' "$changes" >&2
    exit 1
fi
foreign=$(find "$checkout" ! -uid "$uid" -print -quit)
if [[ -n "$foreign" ]]; then
    printf 'A file is not owned by the caller: %s\n' "$foreign" >&2
    exit 1
fi
printf 'Node %s / PHP %s: %s builds cleanly as UID %s.\n' \
    "$node_major" "$php_minor" "$module_ref" "$uid"
