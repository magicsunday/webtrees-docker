#!/usr/bin/env bash
#
# Runs the php-fpm health check of compose.external-db.yaml inside the runtime
# image, against a stand-in for the external database.
#
# Usage:
#   TEST_IMAGE=ghcr.io/magicsunday/webtrees-php:<tag> ./tests/test-external-db-health.sh

set -o errexit -o nounset -o pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib/images.env
source "$repo_root/scripts/lib/images.env"

# Compose turns `$$` into `$` before the shell of the container sees it.
probe=$(docker run --rm -v "$repo_root:/work:ro" -w /work "$CI_IMAGE_YQ" \
    '.services.phpfpm.healthcheck.test[1]' compose.external-db.yaml | sed 's/\$\$/$/g')

docker run --rm -i --network none \
    -v "$repo_root/tests/lib/database-stand-in.php:/stand-in.php:ro" \
    -e PROBE="$probe" \
    -e MARIADB_HOST=127.0.0.1 \
    -e MARIADB_PORT=3307 \
    -e MARIADB_USER=environment \
    -e MARIADB_PASSWORD=environment \
    --entrypoint bash \
    "${TEST_IMAGE:?TEST_IMAGE names the webtrees-php image to test}" -s <<'EOF'
set -o nounset
failed=0
stand_in=""

# start_stand_in <arguments of the stand-in>
start_stand_in() {
    # A client that refuses the certificate leaves early, and PHP warns about that.
    php -d display_errors=0 /stand-in.php "$@" &
    stand_in=$!
    # In /proc/net/tcp 127.0.0.1:3307 is written in hex, 0A is the state LISTEN.
    for _ in {1..50}; do
        grep -q '0100007F:0CEB 00000000:0000 0A' /proc/net/tcp && return
        sleep 0.1
    done
    echo "FAIL  the stand-in does not listen"
    exit 1
}

stop_stand_in() {
    kill "$stand_in"
    wait "$stand_in" 2>/dev/null
}

# expect <exit code> <error code in the output, empty for no output> <name>
expect() {
    local output code=0
    output=$(sh -c "$PROBE" 2>&1) || code=$?
    if [[ "$code" == "$1" && "$output" == *"${2:+[$2]}"* && ( -n "$2" || -z "$output" ) ]]; then
        echo "PASS  $3"
    else
        echo "FAIL  $3: exit code $code, output: $output"
        failed=1
    fi
}

data=/var/www/html/vendor/fisharebest/webtrees/data
mkdir -p "$data"

# configure <key and certificate of the client> <CA> <verify the server>
# writes the configuration of webtrees, the files lie in its data directory.
configure() {
    cat > "$data/config.ini.php" <<INI
; <?php exit; ?>
dbhost="127.0.0.1"
dbport="3307"
dbuser="webtrees"
dbpass="pass word"
dbkey="$1"
dbcert="$1"
dbca="$2"
dbverify="$3"
INI
}

start_stand_in login webtrees-healthcheck ''
expect 1 "" "no php-fpm process is unhealthy"

php-fpm --daemonize 2>/dev/null
expect 0 "" "the probe sends no real user or password before the setup"
stop_stand_in

# A blocked host and a server that demands TLS.
for code in 1129 3159; do
    start_stand_in refuse "$code"
    expect 0 "$code" "a server that answers with $code is healthy"
    stop_stand_in
done

start_stand_in method
expect 0 2054 "a server with an unknown login method is healthy"
stop_stand_in

start_stand_in drop
expect 1 2006 "a server that closes the connection without an answer is unhealthy"
stop_stand_in

expect 1 2002 "a stopped database is unhealthy"

# From here on the host and the port of the environment are wrong.
export MARIADB_HOST=192.0.2.1 MARIADB_PORT=3399
start_stand_in login webtrees 'pass word'
configure "" "" ""
expect 0 "" "the probe logs in with the configuration of webtrees"
configure "" missing.pem ""
expect 0 "" "an incomplete TLS configuration is ignored, as in webtrees"

# This stand-in offers no TLS, so a login without it would succeed.
configure missing.pem missing.pem ""
expect 1 2006 "the probe never logs in without the TLS that webtrees uses"
stop_stand_in

start_stand_in login webtrees other
configure "" "" ""
expect 0 1045 "a refused login is healthy"
stop_stand_in

# certify <host name>, writes one file that serves as key, certificate and CA
certify() {
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$1" \
        -keyout - -out - > "$data/tls.pem" 2>/dev/null
}

certify 127.0.0.1
start_stand_in login webtrees 'pass word' "$data/tls.pem"
configure tls.pem tls.pem 1
expect 0 "" "the probe logs in with TLS and checks the certificate"
certify database
expect 1 2002 "a certificate of another host is unhealthy"
configure tls.pem tls.pem ""
expect 0 "" "the probe skips the check of the certificate when webtrees does"
stop_stand_in

exit "$failed"
EOF
