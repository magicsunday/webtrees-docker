#!/usr/bin/env bash
#
# Tests the webtrees code that setup/patches changes. Each webtrees release
# gets the patches that the Composer manifest of its line references, and the
# checks in tests/lib run on that code in the published image.
#
# Usage:
#   ./tests/test-webtrees-patches.sh <webtrees-version>-php<php-version>...

set -o errexit -o nounset -o pipefail

if [[ $# -eq 0 ]]; then
    echo "usage: $0 <image-tag>..." >&2
    exit 2
fi

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail=0

# run_check <image-tag> <source-dir> <check-file> <description>
run_check() {
    local tag=$1 source_dir=$2 check=$3 description=$4

    if docker run --rm --network none --entrypoint php \
        -v "$repo/tests/lib/$check:/$check:ro" \
        -v "$source_dir/app:/opt/webtrees-dist/html/vendor/fisharebest/webtrees/app:ro" \
        "ghcr.io/magicsunday/webtrees-php:$tag" "/$check"; then
        echo "PASS  $tag: $description"
    else
        echo "FAIL  $tag: $description" >&2
        fail=1
    fi
}

for tag in "$@"; do
    version=${tag%%-php*}
    source_dir="$work/$tag"

    git -c advice.detachedHead=false clone --quiet --depth=1 --branch "$version" \
        https://github.com/fisharebest/webtrees "$source_dir"
    patches=$(grep -oE 'patches/[^"]+\.patch' "$repo/setup/composer-core-${version%.*}.json")
    while IFS= read -r patch; do
        git -C "$source_dir" apply "$repo/setup/$patch"
    done <<<"$patches"

    # The individual form reads the database, so its call is checked in the source.
    # shellcheck disable=SC2016 # The dollar sign belongs to the PHP code.
    if grep -nE 'new \(?\$' "$source_dir/app/Module/CensusAssistantModule.php"; then
        echo "FAIL  $tag: the module still creates a census without the check" >&2
        fail=1
    fi
    run_check "$tag" "$source_dir" census-check.php \
        "only the offered census classes are accepted"
    run_check "$tag" "$source_dir" empty-response-check.php \
        "an empty response announces no content"
    run_check "$tag" "$source_dir" upgrade-wizard-check.php \
        "no request reaches the upgrade wizard"
    run_check "$tag" "$source_dir" own-modules-check.php \
        "own, bundled and Composer modules are loaded"

    # The 2.1 line does not get this patch.
    if [[ "$version" != 2.1.* ]]; then
        run_check "$tag" "$source_dir" family-members-check.php \
            "only the family members that are not cached are queried"
    fi
done

exit "$fail"
