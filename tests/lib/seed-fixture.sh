# shellcheck shell=bash
# Fixture of the seed tests: a distribution tree, stubs and the sourced seeder.
# The caller sets -euo pipefail.

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
# shellcheck source=/dev/null
source "$repo_root/rootfs/docker-entrypoint.sh"

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

dist="$tmp/dist"
mkdir -p "$dist/html/"{data,public,vendor}
printf 'bundled config must not win\n' > "$dist/html/data/config.ini.php"
printf 'bundled default\n' > "$dist/html/data/.htaccess"
printf 'bundled guard\n' > "$dist/html/data/index.php"
printf 'entry point\n' > "$dist/html/public/index.php"
printf 'test autoloader\n' > "$dist/html/vendor/autoload.php"
printf 'bundled manifest\n' > "$dist/html/composer.json"

# chown and su need root in the image. Keep the structure/copy checks
# independent of the account running this test.
mkdir "$tmp/bin"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$tmp/bin/chown"
# Accepts www-data only, logs the inner script and runs it as the test user.
printf '%s\n' '#!/bin/sh' "[ \"\$1\" = www-data ] || exit 1" 'shift 4' "echo \"\$1\" >> '$tmp/su.log'" 'exec sh -c "$@"' > "$tmp/bin/su"
chmod +x "$tmp/bin/chown" "$tmp/bin/su"
export PATH="$tmp/bin:$PATH"
export WEBTREES_AUTO_SEED=true WEBTREES_VERSION=2.2.6

# A volume that already holds application data but no code.
make_kept_volume() {
    local volume="$1"
    mkdir -p "$volume/data/media"
    printf 'saved configuration\n' > "$volume/data/config.ini.php"
    printf 'saved SQLite bytes\n' > "$volume/data/webtrees.sqlite"
    printf 'saved media\n' > "$volume/data/media/photo.jpg"
    printf 'customised guard\n' > "$volume/data/index.php"
}

assert_data_kept() {
    local volume="$1" file
    for file in config.ini.php webtrees.sqlite media/photo.jpg index.php; do
        cmp "$tmp/original-data/$file" "$volume/data/$file"
    done
}

make_kept_volume "$tmp/original"
command cp -a "$tmp/original/data" "$tmp/original-data"
