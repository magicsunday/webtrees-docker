#!/usr/bin/env bash
# Audits the Composer packages that the image build puts into one image.
#
# Usage: audit-bundled-packages.sh <edition> <webtrees> <php>
#
# Builds the webtrees stage of the Dockerfile with the arguments of the image
# build and audits the lock file in it. The manifest of setup/ alone would not
# do, because the stage pins the webtrees release and the PHP release first.
set -euo pipefail

edition=${1:?expected core or full}
webtrees=${2:?expected webtrees release}
php=${3:?expected PHP minor}

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

case "$edition" in
    core) target="webtrees-build" ;;
    full) target="webtrees-build-full" ;;
    *) echo "::error::unexpected edition: $edition"; exit 1 ;;
esac

digest=$(awk -F= -v minor="$php" '$1 == minor { print $2 }' dev/php_digests.lock)
if [ -z "$digest" ]; then
    echo "::error::dev/php_digests.lock has no entry for PHP $php"
    exit 1
fi

# The image is named by its id, so that another run cannot swap it under a tag.
id_file=$(mktemp)
trap 'rm -f -- "$id_file"' EXIT
docker build \
    --target "$target" \
    --build-arg "PHP_VERSION=$php" \
    --build-arg "PHP_DIGEST_REF=@$digest" \
    --build-arg "WEBTREES_VERSION=$webtrees" \
    --iidfile "$id_file" \
    .
docker run --rm --workdir /opt/webtrees-dist/html "$(<"$id_file")" \
    composer audit --locked --no-scripts --no-plugins --no-interaction
