#!/usr/bin/env bash
# A failed seed keeps application data and user modules. A data path that is
# no directory and a linked seed marker are refused.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib/seed-fixture.sh
source "$(dirname "$0")/lib/seed-fixture.sh"

app="$tmp/app"
make_kept_volume "$app"
# A module the user keeps below vendor/, for example through a bind mount.
mkdir -p "$app/vendor/modules_v4"
printf 'user module\n' > "$app/vendor/modules_v4/mine.php"

# Fail on the final code entry, after public/ and data/ have been copied.
# shellcheck disable=SC2329  # called by the sourced seed function
cp() {
    if [[ "${*: -2:1}" == "$dist/html/vendor" ]]; then
        return 1
    fi
    command cp "$@"
}
if setup_webtrees_dist "$app" "$dist"; then
    echo "Expected seed to fail on vendor copy" >&2
    exit 1
fi
unset -f cp

test ! -e "$app/.webtrees-bundled-version"
test ! -e "$app/public/index.php"
test "$(cat "$app/vendor/modules_v4/mine.php")" = 'user module'
assert_data_kept "$app"

# A retry must install the code without altering any of the saved data.
setup_webtrees_dist "$app" "$dist"
test "$(cat "$app/.webtrees-bundled-version")" = "$WEBTREES_VERSION"
test -f "$app/public/index.php"
assert_data_kept "$app"
# The marker is handed over without following a link.
grep -qF -- "-h www-data:www-data $app/.webtrees-bundled-version" "$tmp/chown.log"

# A data/ that is a symlink or a plain file is refused before anything is copied.
mkdir "$tmp/linked" "$tmp/plain" "$tmp/elsewhere"
ln -s "$tmp/elsewhere" "$tmp/linked/data"
printf 'not a directory\n' > "$tmp/plain/data"
printf 'own manifest\n' > "$tmp/plain/composer.json"
for volume in "$tmp/linked" "$tmp/plain"; do
    if setup_webtrees_dist "$volume" "$dist"; then
        echo "Expected the seed to refuse $volume/data" >&2
        exit 1
    fi
    test ! -e "$volume/public"
    test ! -e "$volume/.webtrees-bundled-version"
done
test ! -e "$tmp/linked/composer.json"
test "$(cat "$tmp/plain/composer.json")" = 'own manifest'
test -z "$(ls -A "$tmp/elsewhere")"
# A marker that is a link is refused, so nothing is written through it.
mkdir "$tmp/marked"
ln -s "$tmp/marker-target" "$tmp/marked/.webtrees-bundled-version"
if setup_webtrees_dist "$tmp/marked" "$dist"; then
    echo "Expected the seed to refuse a linked marker" >&2
    exit 1
fi
test ! -e "$tmp/marker-target"
test ! -e "$tmp/marked/public"
# A link to an existing file is refused too, so it is never read as a marker.
mkdir -p "$tmp/read/public"
printf 'entry point\n' > "$tmp/read/public/index.php"
printf '%s\n' "$WEBTREES_VERSION" > "$tmp/version-file"
ln -s "$tmp/version-file" "$tmp/read/.webtrees-bundled-version"
if setup_webtrees_dist "$tmp/read" "$dist"; then
    echo "Expected the seed to refuse a marker linking to a file" >&2
    exit 1
fi
# A link planted while the seed runs is not followed by the marker write.
mkdir "$tmp/raced"
# shellcheck disable=SC2329  # called by the sourced seed function
cp() {
    command cp "$@"
    if [[ "${*: -1}" == "$tmp/raced/" && ! -L "$tmp/raced/.webtrees-bundled-version" ]]; then
        ln -s "$tmp/raced-target" "$tmp/raced/.webtrees-bundled-version"
    fi
}
if setup_webtrees_dist "$tmp/raced" "$dist"; then
    echo "Expected the seed to refuse a marker linked during the run" >&2
    exit 1
fi
unset -f cp
test ! -e "$tmp/raced-target"
echo "PASS: failed seed and retry preserve pre-existing app data"
