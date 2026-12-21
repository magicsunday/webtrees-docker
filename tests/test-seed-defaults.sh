#!/usr/bin/env bash
# The seed adds the bundled data defaults that are missing, also into an
# existing data/ directory, and never leaves a partial one behind.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib/seed-fixture.sh
source "$(dirname "$0")/lib/seed-fixture.sh"

kept="$tmp/kept"
make_kept_volume "$kept"
setup_webtrees_dist "$kept" "$dist"
cmp "$dist/html/data/.htaccess" "$kept/data/.htaccess"
assert_data_kept "$kept"

# A volume without data/ gets the bundled defaults.
fresh="$tmp/fresh"
mkdir "$fresh"
setup_webtrees_dist "$fresh" "$dist"
for file in .htaccess index.php config.ini.php; do
    cmp "$dist/html/data/$file" "$fresh/data/$file"
done

# A default whose copy breaks off is installed completely by the retry, and
# a dangling link under data/ is left alone.
partial="$tmp/partial"
mkdir -p "$partial/data"
ln -s "$tmp/missing-target" "$partial/data/index.php"
# shellcheck disable=SC2329  # called by the sourced seed function
cp() {
    if [[ "${*: -2:1}" == "$dist/html/data/.htaccess" ]]; then
        printf 'bund' > "${*: -1}"
        return 1
    fi
    command cp "$@"
}
if setup_webtrees_dist "$partial" "$dist"; then
    echo "Expected seed to fail on the .htaccess copy" >&2
    exit 1
fi
unset -f cp
test ! -e "$partial/data/.htaccess"
test ! -e "$partial/.webtrees-bundled-version"
setup_webtrees_dist "$partial" "$dist"
cmp "$dist/html/data/.htaccess" "$partial/data/.htaccess"
test -L "$partial/data/index.php"
test ! -e "$tmp/missing-target"
echo "PASS: the seed adds missing data defaults completely"
