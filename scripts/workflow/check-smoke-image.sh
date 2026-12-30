#!/usr/bin/env bash
# Checks the versions in a running smoke stack and the page that it serves. Runs in the
# folder of the installation.
#
# Usage: check-smoke-image.sh <webtrees> <php> <port>
set -euo pipefail

webtrees=${1:?expected webtrees release}
php=${2:?expected PHP minor}
port=${3:?expected HTTP port}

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

# A new installation has no tree, so `/` answers with 404. The login
# route also answers without one. curl trusts the certificate that nginx made.
certificate=$(mktemp)
trap 'rm -f "$certificate"' EXIT
docker compose exec -T nginx cat /etc/nginx/tls/cert.pem > "$certificate"
body=$(curl -fsSL --max-time 30 --cacert "$certificate" -H 'Accept-Language: en' \
    "https://localhost:${port}/index.php?route=/login")
if ! grep -Fqi 'sign in' <<< "$body" \
    || ! grep -Fqi "name=\"generator\" content=\"webtrees ${webtrees}\"" <<< "$body"; then
    echo "::error::response body does not contain the webtrees $webtrees sign-in page"
    # The stack is gone after the job, so the log keeps the start of the page.
    head -n 50 <<< "$body"
    exit 1
fi

printf 'Verified webtrees %s with PHP %s\n' "$webtrees" "$php"
