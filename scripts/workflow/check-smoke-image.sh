#!/usr/bin/env bash
# Checks that a smoke stack runs the image of its matrix cell.
#
# Usage: check-smoke-image.sh config  <edition> <webtrees> <php>
#        check-smoke-image.sh running <edition> <webtrees> <php> <port>
#
# Both phases run in the directory of the rendered stack. `config` compares
# the rendered image before the stack starts, `running` compares the versions
# in the started container and probes the served page.
set -euo pipefail

phase=${1:?expected config or running}
edition=${2:?expected core or full}
webtrees=${3:?expected webtrees release}
php=${4:?expected PHP minor}

case "$edition" in
    core) family="webtrees-php" ;;
    full) family="webtrees-php-full" ;;
    *) echo "::error::unexpected smoke edition: $edition"; exit 1 ;;
esac
image="ghcr.io/magicsunday/${family}:${webtrees}-php${php}"

# The stack is gone after the job, so the log keeps the start of the page.
reject_page() {
    echo "::error::response body does not contain $1"
    head -n 50 <<< "$body"
    exit 1
}

case "$phase" in
    config)
        config=$(docker compose config --format json)
        actual=$(jq -er '.services.phpfpm.image' <<< "$config")
        if [[ "$actual" != "$image" ]]; then
            echo "::error::rendered phpfpm image is $actual, expected $image"
            exit 1
        fi
        ;;
    running)
        port=${5:?expected HTTP port}
        actual=$(docker compose exec -T phpfpm php -r '
            require "/var/www/html/vendor/autoload.php";
            $lock = json_decode(file_get_contents("/var/www/html/composer.lock"), true);
            echo PHP_VERSION, " ", \Fisharebest\Webtrees\Webtrees::VERSION, " ",
                $lock["platform-overrides"]["php"] ?? "", PHP_EOL;
        ')
        read -r release version platform <<< "$actual"
        if [[ "${release%.*} $version" != "$php $webtrees" ]]; then
            echo "::error::running PHP and webtrees versions are $release $version, expected $php $webtrees"
            exit 1
        fi
        # Packages that are resolved for an earlier PHP release can stay on an
        # older line without any message in the build.
        if [[ "$platform" != "$release" ]]; then
            echo "::error::the packages are resolved for PHP ${platform:-(not recorded)}, but the image runs $release"
            exit 1
        fi

        # A fresh 2.2 install has no tree, so `/` answers with 404. The login
        # route also answers without one. The header stands for a proxy that
        # has terminated TLS, otherwise nginx redirects to https.
        #
        # The setup wizard of webtrees 2.1 names no version, so its page only
        # proves that the front controller starts.
        body=$(curl -fsSL --max-time 30 -H 'X-Forwarded-Proto: https' -H 'Accept-Language: en' \
            "http://localhost:${port}/index.php?route=/login")
        if [[ "$webtrees" == 2.1.* ]]; then
            if ! grep -Fiq 'Setup wizard for webtrees' <<< "$body"; then
                reject_page "the webtrees setup wizard"
            fi
        elif ! grep -Fqi 'sign in' <<< "$body" \
            || ! grep -Fqi "name=\"generator\" content=\"webtrees ${webtrees}\"" <<< "$body"; then
            reject_page "the webtrees $webtrees sign-in page"
        fi
        ;;
    *) echo "::error::unexpected smoke phase: $phase"; exit 1 ;;
esac

printf 'Verified %s for %s\n' "$phase" "$image"
