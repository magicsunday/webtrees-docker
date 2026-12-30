#!/usr/bin/env bash
#
# Tests setup/stage-dist.sh, which turns a `composer install` into the code
# tree of the image, on a small stand-in for that tree.
#
# Usage:
#   ./tests/test-stage-dist.sh

set -o errexit -o nounset -o pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)

# The checks run inside the image that the Dockerfile uses for the build.
docker run --rm -i --network none --entrypoint bash -e COMPOSER_ALLOW_SUPERUSER=1 \
    -v "$repo/setup/stage-dist.sh:/stage-dist.sh:ro" \
    -v "$repo/tests/lib/check.sh:/check.sh:ro" composer:2 -s <<'CHECKS'
set -o errexit -o nounset -o pipefail

# shellcheck source=/dev/null
source /check.sh

# fixture <dir> <install path of the module, relative to vendor/composer>
fixture() {
    local dir=$1 module=${2:-}
    local webtrees="$dir/vendor/fisharebest/webtrees"

    mkdir -p "$dir/public" "$dir/vendor/composer" "$webtrees/data" "$webtrees/modules_v4" "$webtrees/resources/lang/de"
    echo '{}' > "$dir/composer.json"
    echo '{"content-hash": "0", "packages": []}' > "$dir/composer.lock"
    echo front > "$dir/public/index.php"
    echo deny > "$webtrees/data/.htaccess"
    echo 'Hallo' > "$webtrees/resources/lang/de/messages.po"
    cat > "$dir/vendor/autoload.php" <<'PHP'
<?php
namespace Fisharebest\Localization;
class Translation
{
    public function __construct(private string $file) {}
    public function asArray(): array { return ['Hello' => trim(file_get_contents($this->file))]; }
}
PHP

    if [[ -z "$module" ]]; then
        echo '{"packages": []}' > "$dir/vendor/composer/installed.json"
        return
    fi

    cat > "$dir/vendor/composer/installed.json" <<JSON
{"packages": [
    {"name": "example/base", "version": "1.0.0", "version_normalized": "1.0.0.0", "type": "library", "install-path": "../magicsunday/webtrees-module-base"},
    {"name": "example/fan", "version": "1.0.0", "version_normalized": "1.0.0.0", "type": "webtrees-module", "install-path": "$module",
     "autoload": {"psr-4": {"Example\\\\Fan\\\\": "src/"}}}
]}
JSON
    mkdir -p "$dir/vendor/composer/$module/src" "$dir/vendor/magicsunday/webtrees-module-base"
    echo '<?php namespace Example\Fan; class Module {}' > "$dir/vendor/composer/$module/src/Module.php"
    echo shared > "$dir/vendor/magicsunday/webtrees-module-base/Base.php"
}

stage() {
    /stage-dist.sh "$1" "$2" >"$2.log" 2>&1 || { cat "$2.log" >&2; return 1; }
}

for path in ../magicsunday/fan ../fisharebest/webtrees/modules_v4/fan; do
    rm -rf /in /out
    fixture /in "$path"
    check "$path: the script succeeds" stage /in /out
    cd /out/html
    check "$path: the module lies in its own folder" test -f bundled_modules/fan/src/Module.php
    check "$path: the module left its old folder" test ! -e "vendor/composer/$path"
    check "$path: the module has its own copy of the shared classes" \
        test -f bundled_modules/fan/vendor/magicsunday/webtrees-module-base/Base.php
    check "$path: the shared classes left vendor/" test ! -e vendor/magicsunday/webtrees-module-base
    check "$path: the class map has no class of the module" \
        test "$(grep -c 'Example' vendor/composer/autoload_classmap.php || true)" = 0
done

check "the translation is compiled" \
    test "$(php -r 'echo (require "vendor/fisharebest/webtrees/resources/lang/de/messages.php")["Hello"];')" = Hallo
check "the source of the translation is gone" test ! -e vendor/fisharebest/webtrees/resources/lang/de/messages.po
check "data/ lies next to vendor/" test -f data/.htaccess
check "webtrees finds data/ through its link" test -f vendor/fisharebest/webtrees/data/.htaccess

rm -rf /in /plain
fixture /in
check "an edition without modules: the script succeeds" stage /in /plain
check "an edition without modules: no folder for them" test ! -e /plain/html/bundled_modules

rm -rf /in /same
fixture /in
stage /in /same
check "the same code gives the same id" cmp -s /plain/code-id /same/code-id

rm -rf /in /changed
fixture /in
echo changed > /in/public/index.php
chmod 0600 /in/public/index.php
stage /in /changed
check "changed code gives another id" test "$(cat /plain/code-id)" != "$(cat /changed/code-id)"
check "others may read a file that was private" test "$(stat -c %a /changed/html/public/index.php)" = 604

rm -rf /in /broken
fixture /in
sed -i 's/return \[.*\];/return [];/' /in/vendor/autoload.php
check "an empty translation stops the build" bash -c '! /stage-dist.sh /in /broken 2>/dev/null'

for missing in public/index.php vendor/fisharebest/webtrees/data/.htaccess; do
    rm -rf /in /incomplete
    fixture /in
    rm "/in/$missing"
    check "a tree without $missing stops the build" bash -c '! /stage-dist.sh /in /incomplete 2>/dev/null'
done

exit "$fail"
CHECKS
