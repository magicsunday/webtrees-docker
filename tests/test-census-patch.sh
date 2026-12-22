#!/usr/bin/env bash
#
# Runs the Census Assistant of each webtrees release in the published image,
# with setup/patches/validate-census-class.patch applied where the Composer
# manifest of the release line references it.
#
# Usage:
#   ./tests/test-census-patch.sh <webtrees-version>-php<php-version>...

set -o errexit -o nounset -o pipefail

if [[ $# -eq 0 ]]; then
    echo "usage: $0 <image-tag>..." >&2
    exit 2
fi

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)
module=app/Module/CensusAssistantModule.php
patch=patches/validate-census-class.patch
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail=0
for tag in "$@"; do
    version=${tag%%-php*}
    source_dir="$work/$tag"

    git -c advice.detachedHead=false clone --quiet --depth=1 --branch "$version" \
        https://github.com/fisharebest/webtrees "$source_dir"
    if grep -qF "$patch" "$repo/setup/composer-core-${version%.*}.json"; then
        git -C "$source_dir" apply "$repo/setup/$patch"
    fi
    chmod -R a+rX "$work"

    # The individual form reads the database, so its call is checked in the source.
    # shellcheck disable=SC2016 # The dollar sign belongs to the PHP code.
    if grep -nE 'new \(?\$' "$source_dir/$module"; then
        echo "FAIL  $tag: the module still creates a census without the check" >&2
        fail=1
    fi

    if docker run --rm --network none --entrypoint php \
        -v "$repo/tests/lib/census-check.php:/census-check.php:ro" \
        -v "$source_dir/$module:/opt/webtrees-dist/html/vendor/fisharebest/webtrees/$module:ro" \
        "ghcr.io/magicsunday/webtrees-php:$tag" /census-check.php; then
        echo "PASS  $tag: only the offered census classes are accepted"
    else
        echo "FAIL  $tag: census class check" >&2
        fail=1
    fi
done

exit "$fail"
