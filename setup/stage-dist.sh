#!/usr/bin/env bash
#
# Turns a finished `composer install` into the code tree that the image ships.
# The Dockerfile runs it once per edition.
#
# Usage: stage-dist.sh <install-dir> <dist-dir>
#
# Result in <dist-dir>:
#   html/     the code tree, with data/ next to vendor/
#   code-id   changes whenever a file of the tree changes

set -o errexit -o nounset -o pipefail

install_dir=$1
dist_dir=$2
webtrees=vendor/fisharebest/webtrees

cd "$install_dir"

# webtrees compiles a missing messages.php on the first request in a language,
# but with data/ as a mount of its own the code tree is not writable for PHP. The
# compiled files replace the sources, which nothing reads after that.
# shellcheck disable=SC2016 # The dollar signs belong to the PHP code.
php -d error_reporting=0 -r '
    require "vendor/autoload.php";

    foreach (glob($argv[1] . "/resources/lang/*/messages.po") as $source) {
        $translations = (new Fisharebest\Localization\Translation($source))->asArray();
        $code         = "<?php\n\nreturn " . var_export($translations, true) . ";\n";

        if (
            ($translations === [])
            || (file_put_contents(dirname($source) . "/messages.php", $code) === false)
            || !unlink($source)
        ) {
            fwrite(STDERR, "cannot compile " . $source . "\n");
            exit(1);
        }
    }
' "$webtrees"

# The bundled modules move out of the class map, so an own copy of such a module
# runs with its own classes. See patches/prefer-own-modules-*.patch.
# shellcheck disable=SC2016 # The dollar signs belong to the PHP code.
modules=$(php -r '
    foreach (json_decode(file_get_contents("vendor/composer/installed.json"), true)["packages"] as $package) {
        if ($package["type"] === "webtrees-module") {
            echo "vendor/composer/", $package["install-path"], "\n";
        }
    }
')

if [[ -n "$modules" ]]; then
    base=vendor/magicsunday/webtrees-module-base
    mkdir bundled_modules

    while IFS= read -r module; do
        target="bundled_modules/${module##*/}"
        mv "$module" "$target"

        # Each module loads the shared classes from its own folder.
        if [[ -d "$base" ]]; then
            mkdir -p "$target/vendor/magicsunday"
            cp -a "$base" "$target/vendor/magicsunday/"
        fi
    done <<<"$modules"

    rm -rf "$base"
    composer dump-autoload --no-dev --classmap-authoritative --no-plugins --no-scripts --no-interaction
fi

# Promote data/ out of vendor/. webtrees keeps its fixed path through the link.
mv "$webtrees/data" data
ln -s ../../../data "$webtrees/data"

mkdir -p "$dist_dir/html"
mv composer.json composer.lock vendor public data "$dist_dir/html/"
[[ -z "$modules" ]] || mv bundled_modules "$dist_dir/html/"

cd "$dist_dir/html"

# Nothing serves webtrees without the first file, and the second one keeps a web
# server from handing out data/.
test -f public/index.php
test -f data/.htaccess

# With data/ as a mount of its own the code belongs to root, so PHP reads it with
# the rights of others.
chmod -R o+rX .

{
    find . -exec stat -c '%a %N' {} +
    find . -type f -exec sha256sum {} +
} | sort | sha256sum | cut -d ' ' -f 1 > ../code-id
