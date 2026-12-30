#!/usr/bin/env bash
#
# Tests which steps of setup/setup.php the entrypoint runs at a start, and what a
# failure of them does. One run at the end uses the real script on SQLite.
#
# Usage:
#   TEST_IMAGE=<image> ./tests/test-start-setup.sh

set -o errexit -o nounset -o pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)
fail=0

# checks <together|apart|data-only> [<docker option>...], where data/ lies in the volume
# of the code, in a mount like the modules, or in a mount without one for the modules
checks() {
    docker run --rm -i --network none --entrypoint bash \
        -e LAYOUT="$1" -e WEBTREES_AUTO_SEED=true -e WEBTREES_VERSION=2.2.6 "${@:2}" \
        -v "$repo/rootfs/docker-entrypoint.sh:/docker-entrypoint.sh:ro" \
        -v "$repo/setup/setup.php:/real-setup.php:ro" \
        -v "$repo/tests/lib/check.sh:/check.sh:ro" \
        "${TEST_IMAGE:?name the image to test}" -s <<'CHECKS' || fail=1
set -o nounset
html=/var/www/html
marker=$html/.webtrees-bootstrapped
script=/opt/webtrees-setup/setup.php
mkdir -p "${script%/*}"
# An image from before the code id gets one here.
[[ -e /opt/webtrees-dist/code-id ]] || echo test > /opt/webtrees-dist/code-id

# shellcheck source=/dev/null
source /check.sh
# start [<VARIABLE=value>...], records the steps in /tmp/steps
start() {
    rm -f /tmp/steps
    env "$@" timeout 120 /docker-entrypoint.sh echo REACHED_COMMAND >/tmp/out 2>&1 </dev/null
}
refused() { ! start "$@" && ! grep -q REACHED_COMMAND /tmp/out; }
ran() { [[ "$(cat /tmp/steps 2>/dev/null)" == "$1" ]]; }
says() { grep -qF -- "$1" /tmp/out; }

# Stands in for the real script and ends with the status in /tmp/status.
cat > "$script" <<'PHP'
<?php
file_put_contents('/tmp/steps', implode(' ', array_slice($argv, 1)) . ' as ' . posix_getpwuid(posix_geteuid())['name'] . "\n", FILE_APPEND);
if (file_exists('/tmp/plant-link')) {
    symlink('/tmp/planted-target', '/var/www/html/.webtrees-bootstrapped');
    touch('/tmp/planted');
}
exit((int) @file_get_contents('/tmp/status'));
PHP
admin=(WT_ADMIN_USER=admin WT_ADMIN_PASSWORD=secret)

if [[ "$LAYOUT" == apart ]]; then
    for time in first second; do
        check "the $time start sets everything up" start
        check "the $time start runs all steps" ran 'config database admin mail as www-data'
    done
    check "no marker is written" test ! -e "$marker"
    check "webtrees uses the data mount" test $html/vendor/fisharebest/webtrees/data -ef /var/www/data
    check "the code is the one of the image" cmp $html/.webtrees-code-id /opt/webtrees-dist/code-id
    echo 1 > /tmp/status
    check "a failure stops the start" refused
    rm /tmp/status
    chown -R 1026:100 /var/www/data
    check "a start with the ids of the host completes" start LOCAL_USER_ID=1026 LOCAL_GROUP_ID=100
    check "www-data has the ids of the host" test "$(id -u www-data):$(id -g www-data)" = 1026:100
    check "the steps run as www-data" ran 'config database admin mail as www-data'
elif [[ "$LAYOUT" == data-only ]]; then
    check "a start without the modules mount is refused" refused
    check "the message names the modules mount" says /var/www/modules
    check "no step runs" ran ''
    check "no code is copied" test -z "$(ls -A $html)"
    exit "$fail"
else
    check "a start without an administrator completes" start
    check "a start without an administrator runs no step" ran ''
    check "a start without an administrator leaves no marker" test ! -e "$marker"
    echo 1 > /tmp/status
    check "a failure stops the start" refused "${admin[@]}"
    check "a failure leaves no marker" test ! -e "$marker"
    rm /tmp/status
    ln -s /tmp/planted-target "$marker"
    check "a linked marker is refused" refused "${admin[@]}"
    check "a linked marker is not followed" test ! -e /tmp/planted-target
    check "a linked marker stops before the first step" ran ''
    check "the message names what a removal leads to" says 'sets webtrees up again'
    rm "$marker"
    mkdir "$marker"
    check "a marker that cannot be written stops the start" refused "${admin[@]}"
    check "a marker that cannot be written is reported" says 'Cannot create marker'
    check "no file is left behind" test -z "$(find $html -maxdepth 1 -name '.webtrees-bootstrapped*' ! -type d)"
    rmdir "$marker"
    # A write through the link to the FIFO would block until the time limit.
    chmod 777 "$html"
    mkfifo /tmp/planted-target
    touch /tmp/plant-link
    check "a marker that is linked during the steps does not stop the start" start "${admin[@]}"
    check "the link was there" test -e /tmp/planted
    check "the link is replaced and not followed" test -f "$marker" -a ! -L "$marker"
    check "the first start sets webtrees up" ran 'config database named-admin as www-data'
    rm /tmp/plant-link
    check "the next start completes" start "${admin[@]}"
    check "the next start runs no step" ran ''

    # The marker of an image that left out the default rows is empty.
    : > "$marker"
    echo 1 > /tmp/status
    check "a failed repair does not stop the start" start
    check "the repair needs no administrator" ran 'defaults as www-data'
    check "a failed repair is reported" says 'Could not add the default rows'
    check "a failed repair is repeated" test ! -s "$marker"
    rm /tmp/status
    printf '%s\n' '#!/bin/sh' 'case "$*" in *webtrees-bootstrapped*) exit 1 ;; esac' 'exec /bin/mv "$@"' > /usr/local/bin/mv
    chmod +x /usr/local/bin/mv
    check "a marker that cannot be filled does not stop the start" start
    check "a marker that cannot be filled is reported" says 'Cannot write marker'
    rm /usr/local/bin/mv
    check "the repair completes" start "${admin[@]}"
    check "the repair ran" ran 'defaults as www-data'
    check "the start after the repair completes" start "${admin[@]}"
    check "the repair runs once" ran ''

    check "a mail server is stored" start WT_SMTP_HOST=relay
    check "only the step for mail runs" ran 'mail as www-data'
    check "the steps do not depend on the PHP directory" start WT_SMTP_HOST=relay PHP_INI_DIR=/missing
    check "the step for mail ran" ran 'mail as www-data'
    echo 1 > /tmp/status
    check "a wrong mail server stops the start" refused WT_SMTP_HOST=relay
    rm /tmp/status "$marker"
    mv $html/vendor/autoload.php /tmp/autoload.php
    check "missing code stops the setup" refused "${admin[@]}"
    check "missing code is reported" says 'The code of webtrees is missing'
    mv /tmp/autoload.php $html/vendor/autoload.php
fi

# The real script, while the list of processes is watched for the passwords.
command cp -f /real-setup.php "$script"
seen() { cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' '\n' | grep -q 'hidden-[v]alue'; }
bash -c 'sleep 1; :' hidden-value &
sleep 0.2
check "the watch sees a password in the list of processes" seen
wait
start_real() {
    export SQLITE_DBNAME=webtrees WT_ADMIN_USER=admin WT_ADMIN_PASSWORD=hidden-value \
        WT_SMTP_HOST=relay WT_SMTP_AUTH_USER=me WT_SMTP_AUTH_PASSWORD=hidden-value
    timeout 120 /docker-entrypoint.sh echo REACHED_COMMAND >/tmp/out 2>&1 </dev/null
}
start_real &
running=$!
while kill -0 "$running" 2>/dev/null; do seen && touch /tmp/seen; done
check "the real script completes" wait "$running"
check "the command runs" says REACHED_COMMAND
check "no password is in the list of processes" test ! -e /tmp/seen
check "no password is in the log" bash -c '! grep -q hidden-value /tmp/out'
check "a user id that is no number stops the start" refused LOCAL_USER_ID=me
check "the message names the variable" says LOCAL_USER_ID
check "the administrator and the mail server are stored" test "$(php -r '
    $db = new PDO("sqlite:/var/www/html/data/webtrees.sqlite");
    echo $db->query("SELECT count(*) FROM wt_user_setting WHERE setting_name = \"canadmin\" AND setting_value = \"1\"")->fetchColumn();
    echo $db->query("SELECT count(*) FROM wt_site_setting WHERE setting_name = \"SMTP_HOST\" AND setting_value = \"relay\"")->fetchColumn();
')" = 11

exit "$fail"
CHECKS
}

checks together
checks data-only --tmpfs /var/www/data:mode=0755
checks apart --tmpfs /var/www/data:mode=0755 --tmpfs /var/www/modules:mode=0755
exit "$fail"
