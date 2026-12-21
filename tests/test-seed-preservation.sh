#!/usr/bin/env bash
# Exercise the real distribution seeder against a disposable app tree.
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=/dev/null
source "$repo_root/rootfs/docker-entrypoint.sh"

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

app="$tmp/app"
dist="$tmp/dist"
mkdir -p "$app/data/media" "$dist/html/"{data,public,vendor}
printf 'saved configuration\n' > "$app/data/config.ini.php"
printf 'saved SQLite bytes\n' > "$app/data/webtrees.sqlite"
printf 'saved media\n' > "$app/data/media/photo.jpg"
printf 'customised guard\n' > "$app/data/index.php"
command cp -a "$app/data" "$tmp/original-data"
printf 'bundled config must not win\n' > "$dist/html/data/config.ini.php"
printf 'bundled default\n' > "$dist/html/data/.htaccess"
printf 'bundled guard\n' > "$dist/html/data/index.php"
printf 'entry point\n' > "$dist/html/public/index.php"
printf 'test autoloader\n' > "$dist/html/vendor/autoload.php"

# chown needs root in the image. Keep the structure/copy checks independent
# of the account running this test.
mkdir "$tmp/bin"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$tmp/bin/chown"
chmod +x "$tmp/bin/chown"
export PATH="$tmp/bin:$PATH"
export WEBTREES_AUTO_SEED=true WEBTREES_VERSION=2.2.6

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
test ! -e "$app/vendor"
for file in config.ini.php webtrees.sqlite media/photo.jpg index.php; do
    cmp "$tmp/original-data/$file" "$app/data/$file"
done

# A retry must install the code without altering any of the saved data.
setup_webtrees_dist "$app" "$dist"
test "$(cat "$app/.webtrees-bundled-version")" = "$WEBTREES_VERSION"
test -f "$app/public/index.php"
cmp "$dist/html/data/.htaccess" "$app/data/.htaccess"
for file in config.ini.php webtrees.sqlite media/photo.jpg index.php; do
    cmp "$tmp/original-data/$file" "$app/data/$file"
done

# A volume without data/ gets the bundled defaults.
fresh="$tmp/fresh"
mkdir "$fresh"
setup_webtrees_dist "$fresh" "$dist"
for file in .htaccess index.php config.ini.php; do
    cmp "$dist/html/data/$file" "$fresh/data/$file"
done

# A data/ that is a symlink or a plain file is refused before anything is copied.
mkdir "$tmp/linked" "$tmp/plain" "$tmp/elsewhere"
ln -s "$tmp/elsewhere" "$tmp/linked/data"
printf 'not a directory\n' > "$tmp/plain/data"
for volume in "$tmp/linked" "$tmp/plain"; do
    if setup_webtrees_dist "$volume" "$dist"; then
        echo "Expected the seed to refuse $volume/data" >&2
        exit 1
    fi
    test ! -e "$volume/public"
    test ! -e "$volume/.webtrees-bundled-version"
done
test -z "$(ls -A "$tmp/elsewhere")"
echo "PASS: failed seed and retry preserve pre-existing app data"
