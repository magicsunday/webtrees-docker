#!/usr/bin/env bash
# Verify the matrix image before startup and probe the running application.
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

case "$phase" in
    config)
        config=$(docker compose config --format json)
        actual=$(jq -er '.services.phpfpm.image' <<< "$config")
        if [[ "$actual" != "$image" ]]; then
            echo "::error::rendered phpfpm image is $actual; expected $image"
            exit 1
        fi
        ;;
    running)
        port=${5:?expected HTTP port}
        actual=$(docker compose exec -T phpfpm php -r '
            require "/var/www/html/vendor/autoload.php";
            echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION, " ",
                \Fisharebest\Webtrees\Webtrees::VERSION, PHP_EOL;
        ')
        if [[ "$actual" != "$php $webtrees" ]]; then
            echo "::error::running PHP and webtrees versions are $actual; expected $php $webtrees"
            exit 1
        fi

        # The 2.1 setup layout does not expose a generator meta tag. Its
        # first page still proves that the older front controller boots;
        # the exact software versions were checked in that same stack.
        body=$(curl -fsSL -H 'X-Forwarded-Proto: https' -H 'Accept-Language: en' \
            "http://localhost:${port}/index.php?route=/login")
        if [[ "$webtrees" == 2.1.* ]]; then
            if ! grep -Fiq 'Setup wizard for webtrees' <<< "$body"; then
                echo "::error::response body does not contain the webtrees setup wizard"
                exit 1
            fi
        elif ! grep -Fqi 'sign in' <<< "$body" \
            || ! grep -Fqi "name=\"generator\" content=\"webtrees ${webtrees}\"" <<< "$body"; then
            echo "::error::response body does not contain the webtrees $webtrees sign-in page"
            exit 1
        fi
        ;;
    *) echo "::error::unexpected smoke phase: $phase"; exit 1 ;;
esac

printf 'Verified %s for %s\n' "$phase" "$image"
