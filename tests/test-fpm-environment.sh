#!/usr/bin/env bash
#
# Tests which variables of the container a PHP page behind php-fpm can read.
# The entrypoint and the pool file of this checkout run in the given image.
#
# Usage:
#   TEST_IMAGE=<image> ./tests/test-fpm-environment.sh

set -o errexit -o nounset -o pipefail

if [[ -z "${TEST_IMAGE:-}" ]]; then
    echo "TEST_IMAGE is not set" >&2
    exit 2
fi

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)
work=$(mktemp -d)
container=
trap '[[ -z "$container" ]] || docker rm -f "$container" >/dev/null; rm -rf -- "$work"' EXIT
chmod 0755 "$work"

cat >"$work/page.php" <<'PHP'
<?php
phpinfo();
foreach (getenv() as $name => $value) {
    echo "page $name=$value\n";
}
echo shell_exec('env | sed "s/^/child /"');
PHP

# Asks php-fpm for the page without a web server in between.
cat >"$work/request.php" <<'PHP'
<?php
$record = static fn (int $type, string $content): string =>
    pack('CCnnCx', 1, $type, 1, strlen($content), 0) . $content;
$parameter = static fn (string $name, string $value): string =>
    chr(strlen($name)) . chr(strlen($value)) . $name . $value;
$socket = fsockopen('127.0.0.1', 9000);
fwrite(
    $socket,
    $record(1, pack('nCx5', 1, 0))
    . $record(4, $parameter('SCRIPT_FILENAME', '/work/page.php') . $parameter('REQUEST_METHOD', 'GET'))
    . $record(4, '')
    . $record(5, '')
);
echo stream_get_contents($socket);
PHP

printf 'from-a-file' >"$work/secret"
chmod 0644 "$work"/*

container=$(docker run -d --network none \
    -e WEBTREES_AUTO_SEED=false \
    -e MARIADB_PASSWORD=plain-value \
    -e WT_SMTP_AUTH_PASSWORD_FILE=/work/secret \
    -e HTTPS_PROXY=http://proxy.example.org:3128 \
    -v "$work:/work:ro" \
    -v "$repo/rootfs/docker-entrypoint.sh:/docker-entrypoint.sh:ro" \
    -v "$repo/rootfs/usr/local/etc/php-fpm.d/zz-environment.conf:/usr/local/etc/php-fpm.d/zz-environment.conf:ro" \
    "$TEST_IMAGE")

for _ in {1..30}; do
    if docker exec "$container" php /work/request.php 2>/dev/null | tr -d '\0' >"$work/answer" \
        && [[ -s "$work/answer" ]]; then
        break
    fi
    sleep 1
done
answer=$(<"$work/answer")

fail=0

# expect <yes|no> <text> <where> <description>
expect() {
    local found=no
    [[ "$3" != *"$2"* ]] || found=yes
    if [[ "$found" == "$1" ]]; then
        echo "PASS  $4"
    else
        echo "FAIL  $4" >&2
        fail=1
    fi
}

expect yes "PHP Version" "$answer" "php-fpm answers"
expect no "plain-value" "$answer" "a page does not see a password"
expect no "from-a-file" "$answer" "a page does not see a password from a file"
expect yes "page HTTPS_PROXY=http://proxy.example.org:3128" "$answer" "a page sees the proxy"
expect yes "child HTTPS_PROXY=http://proxy.example.org:3128" "$answer" "a program of a page sees the proxy"
expect yes "child PATH=/usr/local/sbin" "$answer" "a program of a page has a search path"

exit "$fail"
