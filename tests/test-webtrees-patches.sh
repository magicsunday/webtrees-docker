#!/usr/bin/env bash
#
# Tests webtrees code in the published image of each release. A check of code
# that setup/patches changes runs with the patches that the Composer manifest
# of its line references. The census check has no patch and runs on the code
# of the image.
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
# An empty source directory checks the code of the image itself.
run_check() {
    local tag=$1 source_dir=$2 check=$3 description=$4
    local -a source_mount=()

    if [[ -n "$source_dir" ]]; then
        source_mount=(-v "$source_dir/app:/opt/webtrees-dist/html/vendor/fisharebest/webtrees/app:ro")
    fi

    if docker run --rm --network none --entrypoint php \
        -v "$repo/tests/lib/$check:/$check:ro" \
        "${source_mount[@]}" \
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

    run_check "$tag" "" census-check.php \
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
