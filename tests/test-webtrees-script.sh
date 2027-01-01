#!/usr/bin/env bash
#
# Tests what the script `webtrees` does when a step fails or a backup is not usable.
# A stand-in for docker answers its calls. The Bash is the one of macOS. The part with
# a real MariaDB shows which tables a restore replaces.
#
# Usage:
#   ./tests/test-webtrees-script.sh

set -o errexit -o nounset -o pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)
# shellcheck source=scripts/lib/images.env
source "$repo/scripts/lib/images.env"

status=0
# The volumes lie on one file system, as folders of the user mostly do.
docker run --rm -i --network none \
    -v "$repo/webtrees:/webtrees:ro" \
    -v "$repo/tests/lib/check.sh:/check.sh:ro" \
    -v "$repo/tests/lib/date-stand-in.sh:/date-stand-in.sh:ro" \
    -v /var/www/data -v /var/www/data/media \
    -v /var/www/modules -v "/var/www/modules/own folder" \
    --mount "type=volume,destination=/var/www/modules/fixed [1],readonly" \
    "$CI_IMAGE_BASH_MACOS" bash -s <<'CHECKS' || status=1
set -o nounset
# shellcheck source=/dev/null
source /check.sh

mkdir /stand-in /new /archived
# The backup comes from a computer on which the user has another id.
echo "made-up file" > /archived/hostname
mkdir "/archived/fixed [1]" "/archived/fixed 1"
touch "/archived/fixed [1]/module.php" "/archived/fixed 1/module.php"
# More than a pipe holds.
head -c 3000000 /dev/urandom > /archived/picture.jpg
# The second line of the name must not become an option of a program.
touch "/archived/name
-delete"
# A link among the pictures of the backup, to check that nothing follows it.
ln -s other.jpg /archived/link-other
chown -hR 1000:1000 /archived
chmod 700 /archived
cat > /stand-in/docker <<'DOCKER'
#!/usr/local/bin/bash
call=$(printf '%s ' "$@" | tr '\n' ' ')
echo "$call" >> /tmp/calls
[[ -z "${!COMPOSE_@}${!MARIADB_@}${!TRAEFIK_@}${!WEBTREES_@}${!LOCAL_@}${APP_PORT:-}${DOMAIN:-}${SQLITE_DBNAME:-}${SELF_SIGNED_HOST:-}${ENFORCE_HTTPS:-}${NGINX_TRUSTED_PROXIES:-}${ACME_DIRECTORY:-}${ENVIRONMENT:-}${DEV_DOMAIN:-}${UPLOAD_LIMIT:-}${!PHP_@}${!WT_SMTP_@}" ]] || { echo "made-up other installation" >&2; exit 1; }
[[ -z "${FAIL_ON:-}" || "$call" != *"$FAIL_ON"* ]] || { echo "made-up failure" >&2; exit 1; }
case "$call" in
    *parse_ini_file*) printf '%s\n%s\n%s\n\n\n\n0\n' "${KIND:-mysql}" "${NAME:-webtrees}" "${PREFIX-wt_}" ;;
    *VACUUM*) echo "made-up file" ;;
    *"config --services "*) printf 'phpfpm\nnginx\n%s\n' "${SERVICE:-db}" ;;
    *"config --images "*) printf 'nginx:1\nwebtrees:%s\n' "${CONFIGURED:-2.2}" ;;
    *"ps --services "*) printf 'phpfpm\nnginx\n%s\n' "${RUNNING-db}" ;;
    *"ps --all "*) echo "${CONTAINERS-one}" ;;
    "inspect "*) echo "sha256:old webtrees:2.2 phpfpm made-up-project" ;;
    *mariadb-dump*) printf 'CREATE TABLE `wt_user` (\n%s\n' "${LAST_LINE--- Dump completed on 2026-01-01}" ;;
    *webtrees-stack*) tar -C /new -cf - . ;;
    *"tar -cf - "*) tar -C /archived -cf - . ;;
    *"DROP TABLE"*) cat > /dev/null ;;
    *"tar -x"* | *".sqlite.new"*)
        while [[ "$1" != -c ]]; do shift; done
        LOCAL_USER_ID=1234 LOCAL_GROUP_ID=1235 sh "$@"
        ;;
esac
DOCKER
ln -s /date-stand-in.sh /stand-in/date
# GNU tar, which the image has, writes a line break in a name as it is.
cat > /stand-in/tar <<'TAR'
#!/usr/local/bin/bash
[[ " $* " == *" -xvf "* ]] || exec /bin/tar "$@"
names=$(/bin/tar "$@") || exit
# The tar of this image leaves the link with root, the one of the real image does not.
[[ ! -L link-other ]] || chown -h "$(stat -c %u:%g hostname)" link-other
tr '?' '\n' <<< "$names"
TAR
chmod +x /stand-in/docker /stand-in/tar
PATH="/stand-in:$PATH"

# installation makes a folder with a finished installation and goes there.
installation() {
    rm -rf /site
    mkdir /site
    cd /site || exit 1
    cp /webtrees webtrees
    chmod +x webtrees
    echo "MARIADB_PASSWORD='made-up secret'" > .env
    echo "one" > compose.yaml
    echo "one" > compose.publish.yaml
    cksum -- *.yaml webtrees > .webtrees-files
    cp compose.yaml compose.publish.yaml webtrees /new/
    : > /tmp/calls
}
# run [<VARIABLE=value>...] <argument>..., the output lies in /tmp/out
run() {
    local settings=()
    while [[ "$1" == *=* ]]; do
        settings[${#settings[@]}]=$1
        shift
    done
    : > /tmp/calls
    env ${settings[@]+"${settings[@]}"} ./webtrees "$@" > /tmp/out 2>&1 < /dev/null
}
refused() { ! run "$@"; }
says() { grep -qF -- "$1" /tmp/out; }
called() { grep -qF -- "$1" /tmp/calls; }
never() { ! called "$1"; }
folder() { sed -n 's/^Saved to //p' /tmp/out | head -n 1; }
only_incomplete() { [[ "$(ls backup)" == *.incomplete ]]; }

installation
check "a backup ends well" run backup
saved=$(folder)
check "the backup holds everything" test "$(ls "$saved" | tr '\n' ' ')" \
    = "compose.publish.yaml compose.yaml data.tar.gz database.sql.gz env media.tar.gz modules.tar.gz webtrees "
check "only the user can read the backup" test "$(stat -c %a "$saved")" = 700
check "the cache is left out" called "--exclude=./cache"
check "no password is in an argument" never "made-up secret"
check "a running database is not stopped" never "compose stop"
(cd / && /site/webtrees backup --database-only > /tmp/out 2>&1)
check "the script works from another folder" test -f "/site/$(folder)/database.sql.gz"
check "the backup of the database alone has no files" test ! -e "/site/$(folder)/data.tar.gz"
check "a stopped database is started" run RUNNING= backup
check "it is started as it is" called "up --detach --wait --no-recreate db"
check "it is stopped again" called "compose stop db"
check "an external server is saved" run SERVICE=db-client backup --database-only
check "its programs run in a container of their own" called "run --rm --no-deps -T --env TLS_OPTIONS= db-client"

installation
check "start ends well" run start
check "start sets webtrees up first" called "run --rm -T phpfpm true"
check "start brings the containers up" called "up --detach --wait --remove-orphans"
echo "SELF_SIGNED_HOST=nas.example" >> .env
echo "APP_PORT=8443" >> .env
check "start names the address in the home network" run start
check "the address has the port" says "Address:   https://nas.example:8443"
echo "DOMAIN=webtrees.example.org" >> .env
run start
check "a domain is the address" says "Address:   https://webtrees.example.org"
echo "WEBTREES_BASE_URL=https://example.org/tree" >> .env
run start
check "a base URL wins" says "Address:   https://example.org/tree"
echo "WEBTREES_BASE_URL='https://example.org/quoted' # a note" >> .env
run start
check "quotes and a comment are no part of it" eval "grep -qx 'Address:   https://example.org/quoted' /tmp/out"
check "a failing setup ends with an error" refused FAIL_ON="phpfpm true" start
check "the message names the logs" says "./webtrees logs"
check "stop ends well" run stop
check "stop stops every container" grep -qx "compose stop *" /tmp/calls
check "stop removes nothing" never "down"
check "a failed stop ends with an error" refused FAIL_ON="compose stop" stop
check "logs ends well" run logs
check "logs shows the last messages of every container" grep -qx "compose logs --tail 100 *" /tmp/calls
for command in start stop logs; do
    check "$command takes no argument" refused "$command" phpfpm
    check "$command with an argument touches nothing" never "compose"
done

installation
run start
check "no address is named without one in .env" eval "! grep -q 'Address:' /tmp/out"
printf '%s\n' SELF_SIGNED_HOST=fd00::5 APP_PORT=1 APP_PORT=8443 >> .env
run start
check "the last line counts, and IPv6 gets brackets" says "Address:   https://[fd00::5]:8443"

installation
run backup --database-only
saved=$(folder)
check "another backup in the same second is refused" refused SAME_SECOND=yes backup
check "the first one stays as it is" test "$(ls -A backup | tr '\n' ' ')$(ls "$saved" | grep -c tar)" = "${saved#backup/} 0"

# A backup that breaks off never looks complete.
for broken in "FAIL_ON=mariadb-dump" "LAST_LINE=CREATE TABLE wt_name;" "FAIL_ON=/var/www/data/media" "FAIL_ON=/var/www/modules"; do
    installation
    check "$broken: the backup ends with an error" refused "$broken" backup
    check "$broken: the folder says that it is not complete" only_incomplete
    check "$broken: the message says so" says "not complete"
done
installation
refused FAIL_ON=mariadb-dump backup
check "the message of the failed program is shown" says "made-up failure"
check "a prefix that is no name is refused" refused "PREFIX=wt';" backup
check "the message names the prefix" says "unusual table prefix"
check "an own server without a prefix is refused" refused PREFIX= SERVICE=db-client backup
check "the message says why" says "have no prefix"
check "nothing is saved" never mariadb-dump
check "the own database works without a prefix" run PREFIX= backup --database-only
installation
check "an installation without a setup is refused" refused FAIL_ON=parse_ini_file backup
check "the message says so" says "not set up yet"
check "a silent Docker is refused" refused FAIL_ON=info backup
check "the message names sudo" says "sudo"

installation
echo two > /new/compose.yaml
echo mine > compose.publish.yaml
sed 's/webtrees is up to date/The new script ran/' webtrees > /new/webtrees
check "an update ends well" run update
check "the new script finishes it" says "The new script ran"
check "the new file is there" test "$(cat compose.yaml)" = two
check "a changed file is kept" test "$(cat compose.publish.yaml.bak-*)" = mine
check "it is replaced" test "$(cat compose.publish.yaml)" = one
check "a file that nobody changed has no copy" test ! -e "$(echo compose.yaml.bak-*)"
check "the setup runs before the start" test "$(grep -oE 'phpfpm true|up --detach --wait --remove-orphans' /tmp/calls | tr '\n' ' ')" \
    = "phpfpm true up --detach --wait --remove-orphans "
: > /tmp/calls
check "an update with the backup of the last one still there ends well" run update
check "the images of that backup stay" never "image rm webtrees-backup:"
rm -r backup/2*
echo three > /new/compose.yaml
check "the next update ends well" run update
check "it leaves no changed file" test "$(ls -d ./*.bak-* | wc -l)" -eq 1
check "the image of a removed backup goes" called "image rm webtrees-backup:"
check "the name of the image tells the installations apart" called "tag sha256:old webtrees-backup:made-up-project-2"

for broken in mariadb-dump "docker tag" "compose pull" webtrees-stack; do
    installation
    echo two > /new/compose.yaml
    [[ "$broken" != "docker tag" ]] || broken="tag sha256:old"
    check "$broken fails: the update ends with an error" refused "FAIL_ON=$broken" update
    check "$broken fails: the message says that nothing changed" says "before it changed anything"
    check "$broken fails: the files are the old ones" test "$(cat compose.yaml)" = one
    check "$broken fails: webtrees keeps running" never "stop nginx phpfpm"
    [[ "$broken" == compose* || "$broken" == webtrees* ]] || continue
    check "$broken fails: the names lead to the old images again" \
        grep -q "^tag webtrees-backup:.* webtrees:2.2" <(tail -n 1 /tmp/calls)
done
check "an installation without containers is refused" refused CONTAINERS= update
check "the message says how to start it" says "./webtrees start"
rm /new/webtrees
check "an image without the files is refused" refused update
check "no temporary folder stays" test -z "$(ls -d .webtrees-new.* 2>/dev/null)"

for broken in "phpfpm true" "--remove-orphans"; do
    installation
    echo two > /new/compose.yaml
    check "$broken fails: the update ends with an error" refused "FAIL_ON=$broken" update
    check "$broken fails: the message names the way back" says "./webtrees restore $(folder)"
done
check "the named way back works" run restore "$(ls -d backup/2*)" --yes
check "it uses the old images" called "tag webtrees-backup:"
check "it brings the old files back" test "$(cat compose.yaml)" = one
check "settings that lead to the old image stay" test "$(cat .env)" = "MARIADB_PASSWORD='made-up secret'"
printf '%s' "export WEBTREES_TAG = 2.3" >> .env
chmod 600 .env
first=$(ls -d backup/2* | head -n 1)
echo "webtrees-backup:other nginx:0 nginx" >> "$first/images"
echo "mine" > compose.override.yaml
chmod 600 compose.override.yaml
echo "former" > "$first/compose.override.yaml"
chmod 600 compose.yaml
check "a way back after a change of the version works" run CONFIGURED=2.3 restore "$first" --yes
check "the settings lead to the old version" test "$(cat .env)" = "MARIADB_PASSWORD='made-up secret'
WEBTREES_IMAGE=webtrees
WEBTREES_TAG=2.2"
check "own changes to the services stay" test "$(cat compose.override.yaml):$(stat -c %a compose.override.yaml)" = mine:600
check "the message says so" says "compose.override.yaml stays"
check "others can read the compose files" test "$(stat -c %a compose.yaml)" = 644
check "the settings stay private" test "$(stat -c %a .env)" = 600
check "the message names the version" says "webtrees:2.2 again"

# Everything that can be wrong is found before webtrees stops.
installation
run backup
saved=$(folder)
cannot() {
    check "$1 is refused" refused "${@:3}" --yes
    check "$1: the message says why" says "$2"
    check "$1: webtrees keeps running" never "stop nginx phpfpm"
    check "$1: the database is left alone" never "DROP TABLE"
}
cannot "a missing backup" "no backup" restore other
cp -r "$saved" backup/part.incomplete
cannot "a backup that is not complete" "not complete" restore part.incomplete
cannot "a backup of the other kind of database" "other kind" KIND=sqlite restore "$saved"
cannot "a failing backup of the present database" "--skip-backup" FAIL_ON=mariadb-dump restore "$saved"
cp -r "$saved" backup/file
rm backup/file/database.sql.gz
echo "made-up file" | gzip > backup/file/database.sqlite.gz
cannot "a backup of SQLite for MariaDB" "other kind" restore file
for file in database.sql.gz data.tar.gz media.tar.gz modules.tar.gz; do
    cp -r "$saved" backup/broken
    head -c 40 "$saved/$file" > "backup/broken/$file"
    cannot "a broken $file" "broken" restore broken
    rm -r backup/broken
done
cp -r "$saved" backup/old
echo "webtrees-backup:old-1 webtrees:2.2" > backup/old/images
cannot "a backup whose image is gone" "is gone" FAIL_ON="image inspect" restore old
check "a restore without a terminal needs --yes" refused restore "$saved"
check "the message names --yes" says "--yes"
check "nothing is stopped without the answer" never "stop nginx phpfpm"
for variable in COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES APP_PORT DOMAIN SQLITE_DBNAME \
    SELF_SIGNED_HOST ENFORCE_HTTPS NGINX_TRUSTED_PROXIES ACME_DIRECTORY LOCAL_USER_ID MARIADB_HOST TRAEFIK_NETWORK WEBTREES_TAG ENVIRONMENT DEV_DOMAIN \
    UPLOAD_LIMIT PHP_MEMORY_LIMIT PHP_MAX_EXECUTION_TIME WT_SMTP_HOST WT_SMTP_PORT; do
    check "a value of the shell for $variable does not count" run "$variable=other" backup --database-only
done
check "a restore ends well" run restore "$saved" --yes
check "the present database is saved before" says "Saved to"
steps='stop nginx phpfpm|up --detach --wait db|DROP TABLE|sh /var/www/[a-z/]+|phpfpm true|up --detach --wait --remove'
check "the steps follow each other" test "$(grep -oE "$steps" /tmp/calls | tr '\n' ',')" = "stop nginx phpfpm,\
up --detach --wait db,DROP TABLE,sh /var/www/data,sh /var/www/data/media,sh /var/www/modules,\
stop nginx phpfpm,phpfpm true,up --detach --wait --remove,"
check "equal settings are not mentioned" bash -c "! grep -q differ /tmp/out"
echo "OTHER=1" >> .env
check "a slash at the end of the name is fine" run restore "$saved/" --yes --skip-backup
check "a restore can leave that out" run FAIL_ON=mariadb-dump restore "${saved##*/}" --yes --skip-backup
check "other settings are mentioned" says "differ"
check "a restore with a stopped database ends well" run RUNNING= restore "$saved" --yes --skip-backup
check "the database starts before its tables are compared" \
    test "$(grep -oE 'no-recreate db|exec -T db|stop nginx' /tmp/calls | head -n 3 | tr '\n' ',')" = "no-recreate db,exec -T db,stop nginx,"
check "a restore that breaks off ends with an error" refused FAIL_ON="DROP TABLE" restore "$saved" --yes
check "the message says how to go on" says "Run the same command again"

# The owner in the archives is another one than that of webtrees.
chown 4321:4321 /var/www/data/media "/var/www/modules/own folder"
chmod 750 /var/www/data/media
touch /var/www/data/media/other.jpg "/var/www/modules/own folder/other.php" /var/www/data/media/same-id.jpg
chown 4322:4322 /var/www/data/media/other.jpg
chown 1000:1000 /var/www/data/media/same-id.jpg
chown 4321:4321 "/var/www/modules/own folder/other.php"
# The files behind links belong to somebody else.
touch /var/www/behind-data /var/www/behind-media
chown 4323:4323 /var/www/behind-data /var/www/behind-media
ln -s /var/www/behind-data /var/www/data/link
ln -s /var/www/behind-media /var/www/data/media/link
chown -h 1000:1000 /var/www/data/link /var/www/data/media/link
check "a restore with own folders ends well" run restore "$saved" --yes
check "data belongs to webtrees" test "$(stat -c %u:%g /var/www/data/hostname)" = 1234:1235
check "modules belong to webtrees" test "$(stat -c %u:%g /var/www/modules/hostname)" = 1234:1235
check "an own folder for pictures keeps its owner and mode" \
    test "$(stat -c %u:%g:%a /var/www/data/media)" = 4321:4321:750
check "the pictures of the backup belong to that owner" test "$(stat -c %u:%g /var/www/data/media/hostname)" = 4321:4321
chown -hR 4321:1000 /archived
check "a backup from another group ends well" run backup
check "a restore with another group ends well" run restore "$(folder)" --yes
check "the pictures keep the group of the folder" test "$(stat -c %g /var/www/data/media/hostname)" = 4321
check "the files of others keep their owner" test "$(stat -c %u /var/www/data/media/other.jpg)" = 4322
check "a name with a line break removes nothing" test -s /var/www/data/media/picture.jpg
check "a folder that is read-only is left out" test ! -e "/var/www/modules/fixed [1]/module.php"
check "the message names it" says "/var/www/modules/fixed [1] is mounted read-only"
check "a folder with a name like it is back" test -e "/var/www/modules/fixed 1/module.php"
check "a link in data does not lead to another owner" test "$(stat -c %u /var/www/behind-data)" = 4323
check "a file with the former id that is not in the backup keeps it" \
    test "$(stat -c %u /var/www/data/media/same-id.jpg)" = 1000
check "a link in the pictures does not lead to another owner" test "$(stat -c %u /var/www/behind-media)" = 4323
check "an own folder below keeps its owner" test "$(stat -c %u "/var/www/modules/own folder/other.php")" = 4321

installation
check "a backup of SQLite ends well" run KIND=sqlite backup
check "its restore ends well" run KIND=sqlite restore "$(folder)" --yes
check "the database is back" test "$(cat /var/www/data/webtrees.sqlite)" = "made-up file"
check "only webtrees can read it" test "$(stat -c %a:%u /var/www/data/webtrees.sqlite)" = 600:1234
check "a database name with a path is refused" \
    refused KIND=sqlite NAME=../outside restore "$(folder)" --yes --skip-backup
check "the message names the file with the name" says "data/config.ini.php holds an unusual"
check "nothing is written beside data" test ! -e /var/www/outside.sqlite

# A volume of a NAS can ignore the umask, so the modes are set on their own.
installation
echo 'umask() { :; }' > /no-umask
check "a backup without a working umask ends well" run BASH_ENV=/no-umask backup
check "only the user can read it" test "$(stat -c %a "$(folder)")" = 700
echo "webtrees-backup:old-1 webtrees:2.1 phpfpm" > "$(folder)/images"
check "a restore of an earlier version ends well" run BASH_ENV=/no-umask restore "$(folder)" --yes
check "only the user can read the changed .env" test "$(stat -c %a .env)" = 600

for wrong in "backup --other" "update now" "restore" "other"; do
    # shellcheck disable=SC2086 # The words are the arguments.
    run $wrong
    check "'$wrong' shows the help" test "$?" = 2
done
rm .env
check "a folder without an installation is refused" refused backup
check "the message names .env" says ".env is missing"

exit "$fail"
CHECKS

# A folder for pictures that is read-only itself.
docker run --rm -i --network none \
    -v "$repo/webtrees:/webtrees:ro" \
    -v "$repo/tests/lib/check.sh:/check.sh:ro" \
    -v /var/www/data -v /var/www/modules \
    --mount "type=volume,destination=/var/www/data/media,readonly" \
    "$CI_IMAGE_BASH_MACOS" bash -s <<'CHECKS' || status=1
set -o nounset
# shellcheck source=/dev/null
source /check.sh
mkdir -p /stand-in /site/backup/one /archived
cat > /stand-in/docker <<'DOCKER'
#!/usr/local/bin/bash
echo "$*" >> /tmp/calls
case "$*" in
    *parse_ini_file*) printf 'mysql\nwebtrees\nwt_\n\n\n\n0\n' ;;
    *"config --services"* | *"ps --services"*) echo db ;;
    *"DROP TABLE"*) cat > /dev/null ;;
    *"tar -xvf -"*)
        while [[ "$1" != -c ]]; do shift; done
        sh "$@"
        ;;
esac
DOCKER
chmod +x /stand-in/docker
PATH="/stand-in:$PATH"
cd /site || exit 1
cp /webtrees webtrees
chmod +x webtrees
touch .env
# More than a pipe holds.
head -c 3000000 /dev/urandom > /archived/file.jpg
for name in data media modules; do tar -C /archived -czf "backup/one/$name.tar.gz" .; done
printf 'CREATE TABLE `wt_user` (\n-- Dump completed on 2026-01-01\n' | gzip > backup/one/database.sql.gz
check "a restore passes a read-only folder for pictures" bash -c "./webtrees restore one --yes --skip-backup > /tmp/out 2>&1"
check "the message names the folder" grep -q "/var/www/data/media is mounted read-only" /tmp/out
check "the folder stays empty" test -z "$(ls -A /var/www/data/media)"
check "the modules are back" test -s /var/www/modules/file.jpg
check "webtrees starts" grep -q "up --detach --wait --remove-orphans" /tmp/calls

exit "$fail"
CHECKS

image=$(sed -n 's/^ *image: *//p' "$repo/compose.mariadb.yaml")
docker run --rm -i --network none \
    -v "$repo/webtrees:/webtrees:ro" \
    -v "$repo/tests/lib/check.sh:/check.sh:ro" \
    -v "$repo/tests/lib/date-stand-in.sh:/date-stand-in.sh:ro" \
    -e MARIADB_ROOT_PASSWORD=made-up -e MARIADB_DATABASE=webtrees \
    -e MARIADB_USER=webtrees -e MARIADB_PASSWORD=made-up \
    "$image" bash -s <<'CHECKS' || status=1
set -o nounset
# shellcheck source=/dev/null
source /check.sh

# start_server [<option>...] waits until the server answers.
start_server() {
    docker-entrypoint.sh mariadbd "$@" > /tmp/server 2>&1 < /dev/null &
    for _ in {1..120}; do
        healthcheck.sh --connect --innodb_initialized > /dev/null 2>&1 && break
        sleep 1
    done
}
start_server
sql() { MYSQL_PWD=made-up mariadb --user=webtrees --batch --skip-column-names webtrees --execute="$1"; }

mkdir /stand-in /site
cat > /stand-in/docker <<'DOCKER'
#!/bin/bash
echo "$*" >> /tmp/calls
case "$*" in
    *parse_ini_file*) printf 'mysql\nwebtrees\n%s\n%s\n%s\n%s\n%s\n' "${PREFIX-wt_}" "${KEY:-}" "${CERT:-}" "${CA:-}" "${VERIFY:-0}" ;;
    *"config --services"* | *"ps --services"*) echo "${SERVICE:-db}" ;;
    # The container of the database has settings of its own.
    "compose exec -T db "*) MARIADB_DATABASE=webtrees MARIADB_USER=webtrees MARIADB_PASSWORD=made-up exec "${@:5}" ;;
    "compose run "*" db-client "*)
        export MARIADB_HOST=127.0.0.1 MARIADB_PORT=3307 MARIADB_DATABASE=webtrees MARIADB_USER=remote MYSQL_PWD=made-up
        while [[ "$1" != db-client ]]; do
            [[ "$1" != --env ]] || export "${2?}"
            shift
        done
        exec "${@:2}"
        ;;
esac
DOCKER
ln -s /date-stand-in.sh /stand-in/date
chmod +x /stand-in/docker
PATH="/stand-in:$PATH"
cp /webtrees /site/webtrees
cd /site || exit 1
touch .env

sql "CREATE TABLE wt_site_setting (v INT); INSERT INTO wt_site_setting VALUES (1);
    CREATE TABLE other_app (v INT); INSERT INTO other_app VALUES (1);
    CREATE TABLE WT_app (v INT); INSERT INTO WT_app VALUES (1)"
check "a backup ends well" ./webtrees backup --database-only
saved=$(echo backup/*)
sql "UPDATE wt_site_setting SET v = 2; UPDATE other_app SET v = 2; UPDATE WT_app SET v = 2; CREATE TABLE wt_new (v INT)"
check "its restore ends well" ./webtrees restore "$saved" --yes --skip-backup
check "the table of webtrees is back" test "$(sql "SELECT v FROM wt_site_setting")" = 1
check "a newer table of webtrees is gone" test -z "$(sql "SHOW TABLES LIKE 'wt_new'")"
check "the table of another application stays as it is" test "$(sql "SELECT v FROM other_app")" = 2
check "a prefix in capitals is another one" test "$(sql "SELECT v FROM WT_app")" = 2

refused() { ! ./webtrees "$@" > /tmp/out 2>&1; }
sql "UPDATE wt_site_setting SET v = 3"
export PREFIX=WT_
: > /tmp/calls
check "the backup of another webtrees is refused" refused restore "$saved" --yes --skip-backup
check "the message names the table and the prefix" grep -q 'holds the table wt_site_setting, but .* begin with WT_\.' /tmp/out
check "the message says that nothing is changed" grep -q 'Nothing was changed' /tmp/out
check "webtrees is not stopped for it" bash -c "! grep -q 'compose stop' /tmp/calls"
check "its table stays as it is" test "$(sql "SELECT v FROM wt_site_setting")" = 3
check "the table of the present webtrees stays" test "$(sql "SELECT v FROM WT_app")" = 2
export PREFIX=wt_test_
sql "CREATE TABLE wt_test_site_setting (v INT)"
check "a backup of the longer prefix ends well" bash -c "./webtrees backup --database-only > /tmp/out 2>&1"
longer=$(sed -n 's/^Saved to //p' /tmp/out)
sql "DROP TABLE wt_test_site_setting"
export PREFIX=wt_
: > /tmp/calls
check "a backup with a longer prefix is refused" refused restore "$longer" --yes --skip-backup
check "the message names its table" grep -q wt_test_site_setting /tmp/out
check "webtrees is not stopped for the longer prefix" bash -c "! grep -q 'compose stop' /tmp/calls"
check "the table of the installation stays" test "$(sql "SELECT v FROM wt_site_setting")" = 3

mkdir backup/unusual
gzip -dc "$saved/database.sql.gz" | sed 's/`wt_site_setting`/`wt_x other_app`/g' | gzip > backup/unusual/database.sql.gz
: > /tmp/calls
check "a backup with such a name is refused" refused restore unusual --yes --skip-backup
check "the message names it whole" grep -q "wt_x other_app" /tmp/out
check "webtrees is not stopped for it" bash -c "! grep -q 'compose stop' /tmp/calls"

sql 'CREATE TABLE `wt_x other_app` (v INT); CREATE TABLE `wt_my-module$1` (v INT)'
check "a table whose name the shell splits is refused" refused backup --database-only
check "the message names it" grep -q "wt_x other_app" /tmp/out
: > /tmp/calls
check "a restore refuses it as well" refused restore "$saved" --yes --skip-backup
check "webtrees keeps running then" bash -c "! grep -q 'compose stop' /tmp/calls"
check "the other table stays" test "$(sql "SELECT v FROM other_app")" = 2
sql 'DROP TABLE `wt_x other_app`'
check "other characters in a name are fine" ./webtrees backup --database-only

sql "CREATE TABLE wt_anna_site_setting (v INT)"
: > /tmp/calls
check "a backup with the tables of another webtrees is refused" refused backup --database-only
check "the message names the table" grep -q wt_anna_site_setting /tmp/out
check "a restore is refused" refused restore "$saved" --yes --skip-backup
check "webtrees is not stopped for the other tables" bash -c "! grep -q 'compose stop' /tmp/calls"
check "the tables of the other webtrees stay" test -n "$(sql "SHOW TABLES LIKE 'wt_anna_site_setting'")"

# An own server that asks for a certificate, on a port of its own.
sql "DROP TABLE wt_anna_site_setting"
kill %1
wait %1
mkdir /data
cd /data || exit 1
for name in ca other; do
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$name" -keyout "$name.key" -out "$name.pem" 2>/dev/null
done
for name in server client; do
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$name" -keyout "$name.key" -out "$name.csr" 2>/dev/null
    openssl x509 -req -in "$name.csr" -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 \
        -extfile <(echo "subjectAltName=IP:127.0.0.1") -out "$name.pem" 2>/dev/null
done
chmod 644 ./*
cd /site || exit 1
rm -rf backup
start_server --port=3307 --ssl-ca=/data/ca.pem --ssl-cert=/data/server.pem --ssl-key=/data/server.key
MYSQL_PWD=made-up mariadb --user=root --execute="
    CREATE USER remote@'%' IDENTIFIED BY 'made-up' REQUIRE X509; GRANT ALL ON webtrees.* TO remote@'%'"
export SERVICE=db-client KEY=client.key CERT=client.pem CA=ca.pem VERIFY=1
check "own server: a backup shows the certificate of webtrees" ./webtrees backup --database-only
saved=$(echo backup/*)
sql "UPDATE wt_site_setting SET v = 9"
check "own server: a restore as well" ./webtrees restore "$saved" --yes --skip-backup
check "own server: the table is back" test "$(sql "SELECT v FROM wt_site_setting")" = 3
export CA=other.pem
check "own server: a certificate of another authority is refused" refused backup --database-only
check "own server: the message says so" grep -qi "certificate" /tmp/out
export VERIFY=0
check "own server: without the check it is taken" ./webtrees backup --database-only
export CERT="made up.pem"
check "own server: a file name with a space is refused" refused backup --database-only
check "own server: the message names the settings" grep -q "dbkey, dbcert or dbca" /tmp/out
unset SERVICE KEY CERT CA VERIFY

kill %1
wait %1
rm -rf /var/lib/mysql/* backup
start_server --lower-case-table-names=1
export PREFIX=WT_
sql "CREATE TABLE WT_site_setting (v INT); INSERT INTO WT_site_setting VALUES (1)"
check "names in lower case: a backup finds the tables" ./webtrees backup --database-only
saved=$(echo backup/*)
sql "UPDATE wt_site_setting SET v = 2; CREATE TABLE WT_new (v INT)"
check "names in lower case: its restore ends well" ./webtrees restore "$saved" --yes --skip-backup
check "names in lower case: the table is back" test "$(sql "SELECT v FROM wt_site_setting")" = 1
check "names in lower case: a newer table is gone" test -z "$(sql "SHOW TABLES LIKE 'wt_new'")"
sql "CREATE TABLE WT_anna_site_setting (v INT)"
check "names in lower case: the tables of another webtrees are refused" refused backup --database-only

exit "$fail"
CHECKS

exit "$status"
