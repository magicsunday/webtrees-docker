#!/usr/bin/env bash
#
# Tests what `make install` does before it uses Docker: scripts/dev/write-env.sh,
# which completes the .env, scripts/dev/check-project.sh and the commands of the
# Make targets. Each case uses a folder of its own, without Docker.

set -o errexit -o nounset -o pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# The output of the program under test, which check() shows on a failure. The
# other host tests run at the same time.
OUT=$work/out

# shellcheck source=tests/lib/check.sh
source "$repo/tests/lib/check.sh"

mkdir -p "$work/bin" "$work/home/.ssh" "$work/bare-home"
touch "$work/home/.gitconfig"

# Stand-in for `ip`, so that the address in the home network is known.
cat >"$work/bin/ip" <<'SH'
#!/bin/sh
case "$*" in
    *"route show default"*) echo "default via 192.168.1.1 dev eth0" ;;
    *"addr show dev eth0"*) echo "2: eth0    inet 192.168.1.50/24 scope global eth0" ;;
esac
SH
chmod +x "$work/bin/ip"

# folder <name> creates a folder with a copy of the files the script reads.
folder() {
    rm -rf -- "${work:?}/$1"
    mkdir -p "$work/$1/scripts/dev"
    cp "$repo/scripts/dev/write-env.sh" "$work/$1/scripts/dev/"
    mkdir -p "$work/$1/dev"
    cp "$repo/install" "$repo/.env.dist" "$work/$1/"
    cp "$repo/dev/versions.json" "$work/$1/dev/"
    dir=$work/$1
}

# write [<home>] runs the script in $dir. Output in $OUT, status in $status.
# write_env holds further variables of the run.
write_env=()
write() {
    status=0
    env -u DOCKER_HOST -u SUDO_UID -u SUDO_GID -u SUDO_USER HOME="${1:-$work/home}" PATH="$work/bin:$PATH" \
        ${write_env[@]+"${write_env[@]}"} \
        bash "$dir/scripts/dev/write-env.sh" >"$OUT" 2>&1 || status=$?
}

# The value that Docker Compose would take: the last line of the name, without quotes.
value() {
    sed -n "s/^$1=//p" "$dir/.env" | tail -n 1 | sed -e "s/^'\(.*\)'\$/\1/"
}

# shellcheck disable=SC2329 # check runs it by name.
is() {
    [[ "$(value "$1")" == "$2" ]]
}

mode() {
    stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"
}

# The value that .env.dist gives a name.
dist() {
    sed -n "s/^$1=//p" "$repo/.env.dist"
}

# shellcheck disable=SC2329 # check runs it by name.
valid_for_scripts() (
    set -o allexport
    # shellcheck disable=SC1091 # Written by the script under test.
    source "$dir/.env"
    # shellcheck source=scripts/configuration
    source "$repo/scripts/configuration"
    validate_environment
)

LAYOUT="fresh folder"
folder "My Family.2"
write
check "the run ends well" test "$status" -eq 0
check "the chain is the development one" is COMPOSE_FILE compose.yaml:compose.mariadb.yaml:compose.pma.yaml:compose.development.yaml:compose.selfsigned.yaml
check "the project is named after the folder" is COMPOSE_PROJECT_NAME myfamily2
check "the user id is the caller's" is LOCAL_USER_ID "$(id -u)"
check "the database is the one in the stack" is MARIADB_HOST db
check "a password is made" test "$(value MARIADB_PASSWORD | wc -c)" -ge 32
check "both passwords differ" test "$(value MARIADB_PASSWORD)" != "$(value MARIADB_ROOT_PASSWORD)"
check "the address is the one in the home network" is DEV_DOMAIN 192.168.1.50:50010
check "HTTPS is enforced" is ENFORCE_HTTPS TRUE
check "no hint about HTTPS is given" test -z "$(grep -F 'Set it to FALSE' "$OUT")"
check "the certificate names the address" is SELF_SIGNED_HOST 192.168.1.50
check "the web port is set" is APP_PORT 50010
check "the port of phpMyAdmin is set" is PMA_PORT 50011
check "the PHP version is the newest of the webtrees version" is PHP_VERSION 8.5
check "the SSH folder is the caller's" is HOST_SSH_DIR "$work/home/.ssh"
check "the Git configuration is the caller's" is HOST_GITCONFIG "$work/home/.gitconfig"
check "no media folder is set" test -z "$(value MEDIA_DIR)"
check "only the owner reads .env" test "$(mode "$dir/.env")" = 600
check "the database folder is there" test -d "$dir/persistent/database"
check "the media folder is there" test -d "$dir/persistent/media"
check "the application folder is there" test -d "$dir/app"
check "no password is printed" test -z "$(grep -F -- "$(value MARIADB_PASSWORD)" "$OUT")"
check "the build scripts accept the settings" valid_for_scripts
check "the environment is the development one" is ENVIRONMENT development
for key in WEBTREES_VERSION WEBTREES_NGINX_VERSION NGINX_CONFIG_REVISION NGINX_BASE DOCKER_SERVER \
    MARIADB_PORT MARIADB_DATABASE MARIADB_USER APP_DIR LOCAL_GROUP_ID LOCAL_GROUP_NAME \
    WEBTREES_TABLE_PREFIX WEBTREES_REWRITE_URLS PHP_MAX_EXECUTION_TIME PHP_MAX_INPUT_VARS \
    PHP_MEMORY_LIMIT PHP_POST_MAX_SIZE PHP_UPLOAD_MAX_FILESIZE UPLOAD_LIMIT; do
    check "$key is the one of .env.dist" is "$key" "$(dist "$key")"
done
root_password=$(value MARIADB_ROOT_PASSWORD)
check "the root password is long" test "${#root_password}" -ge 32
check "the database is a new one" is USE_EXISTING_DB 0
check "the group is the one of the web server" is LOCAL_GROUP_ID 82
check "the buildbox user has a name" is LOCAL_USER_NAME developer
for folder_name in persistent persistent/database persistent/media app; do
    check "all can enter $folder_name" test "$(mode "$dir/$folder_name")" = 755
done

LAYOUT="second run"
cp "$dir/.env" "$work/before"
write
check "the run ends well" test "$status" -eq 0
check "nothing changes" cmp -s "$work/before" "$dir/.env"

LAYOUT="without SSH and Git settings"
folder plain
write "$work/bare-home"
check "no SSH folder is mounted" is HOST_SSH_DIR /dev/null
check "no Git configuration is mounted" is HOST_GITCONFIG /dev/null

LAYOUT="a copied .env.dist"
folder copied
cp "$dir/.env.dist" "$dir/.env"
chmod 644 "$dir/.env"
write
check "the run ends well" test "$status" -eq 0
check "an empty chain is filled" is COMPOSE_FILE compose.yaml:compose.mariadb.yaml:compose.pma.yaml:compose.development.yaml:compose.selfsigned.yaml
check "an empty password is filled" test -n "$(value MARIADB_PASSWORD)"
check "the project is named after the folder" is COMPOSE_PROJECT_NAME copied
check "no relative media folder stays" test -z "$(value MEDIA_DIR)"
check "only the owner reads .env" test "$(mode "$dir/.env")" = 600
check "the build scripts accept the settings" valid_for_scripts

LAYOUT="own values"
folder own
printf 'APP_PORT=8080\nMARIADB_PASSWORD=own-secret\nCOMPOSE_PROJECT_NAME=other\nLOCAL_USER_ID=1234' >"$dir/.env"
write
check "the port stays" is APP_PORT 8080
check "the address follows the port" is DEV_DOMAIN 192.168.1.50:8080
check "the password stays" is MARIADB_PASSWORD own-secret
check "the project name stays" is COMPOSE_PROJECT_NAME other
check "a last line without a line break stays" is LOCAL_USER_ID 1234

# Two lines with PHP versions of their own, neither the one of .env.dist.
two_lines() {
    printf '%s\n' '[' '    {"webtrees": "2.2.8", "php": "8.3"},' \
        '    {"webtrees": "2.1.28", "php": "8.4"}' ']' >"$dir/dev/versions.json"
}

# Every spelling here is one that Docker Compose reads. The later COMPOSE_FILE
# line replaces the blank one.
LAYOUT="a hand-edited .env"
folder hand-edited
two_lines
cat >"$dir/.env" <<ENV
COMPOSE_FILE=
  export MARIADB_PASSWORD = "own pass"  
APP_PORT="8080" # web
WEBTREES_VERSION='2.1.28'   
COMPOSE_FILE=compose.yaml:compose.development.yaml
ENV
write
check "the run ends well" test "$status" -eq 0
check "no second password is added" test "$(grep -c 'MARIADB_PASSWORD[[:space:]]*=' "$dir/.env")" -eq 1
check "the address uses the port without quotes and comment" is DEV_DOMAIN 192.168.1.50:8080
check "the PHP version fits the quoted version" is PHP_VERSION 8.4
check "the last chain of the file counts" is COMPOSE_FILE compose.yaml:compose.development.yaml
check "no chain is added" test "$(grep -c '^COMPOSE_FILE=' "$dir/.env")" -eq 2

LAYOUT="webtrees 2.1"
folder old-line
two_lines
printf 'WEBTREES_VERSION=2.1.28\n' >"$dir/.env"
write
check "the PHP version fits that line" is PHP_VERSION 8.4

LAYOUT="a webtrees version without images"
folder unknown-version
printf 'WEBTREES_VERSION=9.9.9\n' >"$dir/.env"
write
check "the PHP version is the one of .env.dist" is PHP_VERSION "$(dist PHP_VERSION)"

LAYOUT="folder named webtrees"
folder webtrees
write
check "the name differs from an installation" is COMPOSE_PROJECT_NAME webtrees-dev

# Many rows of one webtrees version, more output than a pipe holds, so that a
# reader which stops at the first row leaves the writer behind.
LAYOUT="many PHP versions for one webtrees version"
folder many-rows
awk -v row="    {\"webtrees\": \"$(dist WEBTREES_VERSION)\", \"php\": \"8.5\"}," \
    'BEGIN { print "["; for (i = 0; i < 40000; i++) print row; print "]" }' >"$dir/dev/versions.json"
write
check "the run ends well" test "$status" -eq 0
check "the PHP version is taken from the first row" is PHP_VERSION 8.5

LAYOUT="folder with capitals, a dot and a leading underscore"
folder _My.Tree
write
check "the name is one that Docker Compose accepts" is COMPOSE_PROJECT_NAME mytree

# A stand-in for `chown`, because only root may give files away.
mkdir "$work/sudo-bin"
cat >"$work/sudo-bin/chown" <<SH
#!/bin/sh
echo "\$*" >>"$work/chown.log"
SH
chmod +x "$work/sudo-bin/chown"

LAYOUT="called with sudo"
folder sudo
write_env=(SUDO_UID=4242 SUDO_GID=4343 PATH="$work/sudo-bin:$work/bin:$PATH")
write
write_env=()
check "the run ends well" test "$status" -eq 0
check "the user id is the one of the caller of sudo" is LOCAL_USER_ID 4242
check "the caller gets .env and the new folders" grep -qxF \
    "4242:4343 .env persistent persistent/database persistent/media app" "$work/chown.log"

# The caller of sudo has a home folder of its own.
mkdir -p "$work/caller/.ssh"
cat >"$work/sudo-bin/getent" <<SH
#!/bin/sh
[ "\$*" = "passwd alice" ] && echo "alice:x:4242:4343::$work/caller:/bin/sh"
SH
chmod +x "$work/sudo-bin/getent"

LAYOUT="sudo with the home folder of root"
folder sudo-home
write_env=(SUDO_UID=4242 SUDO_GID=4343 SUDO_USER=alice PATH="$work/sudo-bin:$work/bin:$PATH")
write
write_env=()
check "the SSH folder is the one of the caller of sudo" is HOST_SSH_DIR "$work/caller/.ssh"
check "a missing Git configuration of the caller stays unset" is HOST_GITCONFIG /dev/null

LAYOUT="Docker on another computer"
folder remote
write_env=(DOCKER_HOST=ssh://other)
write
write_env=()
check "the address is the own computer" is DEV_DOMAIN localhost:50010

# The kernel name comes from a file of the test instead of /proc.
LAYOUT="Linux in Windows"
folder wsl
echo 5.15.0-microsoft-standard-WSL2 >"$work/osrelease"
sed "s|/proc/sys/kernel/osrelease|$work/osrelease|" "$repo/install" >"$dir/install"
write
check "the address is the own computer" is DEV_DOMAIN localhost:50010

# macOS has neither `ip` nor `hostname -I`.
mkdir "$work/mac-bin"
printf '#!/bin/sh\nexit 1\n' >"$work/mac-bin/ip"
printf '#!/bin/sh\nexit 1\n' >"$work/mac-bin/hostname"
cat >"$work/mac-bin/ipconfig" <<'SH'
#!/bin/sh
[ "$*" = "getifaddr en0" ] && echo 192.168.7.7
SH
chmod +x "$work/mac-bin/ip" "$work/mac-bin/hostname" "$work/mac-bin/ipconfig"

LAYOUT="macOS"
folder mac
write_env=(PATH="$work/mac-bin:$work/bin:$PATH")
write
write_env=()
check "the address is the one in the home network" is DEV_DOMAIN 192.168.7.7:50010

LAYOUT="folder without letters"
folder "..."
write
check "a name is found" is COMPOSE_PROJECT_NAME webtrees-dev

# refused <file content> <text of the message>
refused() {
    printf '%s\n' "$1" >"$dir/.env"
    cp "$dir/.env" "$work/before"
    write
    check "the run fails" test "$status" -ne 0
    check "the message names $2" grep -qF -- "$2" "$OUT"
    check ".env stays as it is" cmp -s "$work/before" "$dir/.env"
}

LAYOUT="an installation in the folder"
folder installed
refused "COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.publish.yaml" "compose.development.yaml"

LAYOUT="external database without its settings"
folder external
refused "COMPOSE_FILE=compose.yaml:compose.pma.yaml:compose.development.yaml:compose.external.yaml" "MARIADB_HOST"

LAYOUT="external database without its password"
folder external-host
refused $'COMPOSE_FILE=compose.yaml:compose.development.yaml:compose.external.yaml\nMARIADB_HOST=database' "MARIADB_PASSWORD"

LAYOUT="external database without its server"
folder external-password
refused $'COMPOSE_FILE=compose.yaml:compose.development.yaml:compose.external.yaml\nMARIADB_PASSWORD=own' "MARIADB_HOST"

LAYOUT="external database"
folder external-set
printf 'COMPOSE_FILE=compose.yaml:compose.development.yaml:compose.external.yaml\nMARIADB_HOST=database\nMARIADB_PASSWORD=own\n' >"$dir/.env"
write
check "the run ends well" test "$status" -eq 0
check "the server stays" is MARIADB_HOST database
check "no root password is made" test -z "$(value MARIADB_ROOT_PASSWORD)"

LAYOUT="Traefik without a domain"
folder traefik
refused "COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.development.yaml:compose.traefik.yaml" "DEV_DOMAIN"

LAYOUT="Traefik"
folder traefik-set
printf 'COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.development.yaml:compose.traefik.yaml\nDEV_DOMAIN=tree.example.org\n' >"$dir/.env"
write
check "the run ends well" test "$status" -eq 0
check "HTTPS is enforced" is ENFORCE_HTTPS TRUE
check "the domain stays" is DEV_DOMAIN tree.example.org
check "no hint about HTTPS is given" test -z "$(grep -F ENFORCE_HTTPS "$OUT")"

# There Traefik alone reaches the site, so the setting is right.
LAYOUT="Traefik with a published port"
folder proxy-traefik
printf 'COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.development.yaml:compose.traefik.yaml:compose.publish.yaml\nDEV_DOMAIN=tree.example.org\n' >"$dir/.env"
write
check "the run ends well" test "$status" -eq 0
check "HTTPS is enforced" is ENFORCE_HTTPS TRUE
check "no hint about HTTPS is given" test -z "$(grep -F 'Set it to FALSE' "$OUT")"

LAYOUT="an IPv6 address"
folder ipv6
printf 'DEV_DOMAIN=[::1]:50010\n' >"$dir/.env"
write
check "the certificate names it without brackets" is SELF_SIGNED_HOST ::1

LAYOUT="an own proxy in front"
folder proxy
printf 'COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.development.yaml:compose.publish.yaml\n' >"$dir/.env"
write
check "the run ends well" test "$status" -eq 0
check "HTTPS is not enforced" is ENFORCE_HTTPS FALSE
check "no certificate is asked for" test -z "$(value SELF_SIGNED_HOST)"

LAYOUT="HTTPS without a proxy"
for https in TRUE true; do
    folder "https-$https"
    printf 'COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.development.yaml:compose.publish.yaml\nENFORCE_HTTPS=%s\n' "$https" >"$dir/.env"
    write
    check "$https: the run ends well" test "$status" -eq 0
    check "$https: the setting stays" is ENFORCE_HTTPS "$https"
    check "$https: the user is told" grep -qF -- "ENFORCE_HTTPS" "$OUT"
done

LAYOUT="an own address"
folder own-address
printf 'DEV_DOMAIN=nas.lan:50010\n' >"$dir/.env"
write
check "the certificate takes its name" is SELF_SIGNED_HOST nas.lan

# The project check, with a stand-in for Docker. STUB_NAME is the project name that
# Compose resolves, STUB_FOLDER the folder of a container of the project and
# STUB_APP, STUB_DATABASE and STUB_MEDIA the folders of its volumes and STUB_RESOLVED
# the media folder that Compose resolves. Without the filter on the project the answer holds a foreign container.
cat >"$work/bin/docker" <<'SH'
#!/bin/sh
case "$1 $2" in
    "compose config")
        printf '%s\n' "name: ${STUB_NAME:-demo}" "services:" "  phpfpm:" "volumes:" \
            "  app:" "    driver_opts:" "      device: $PWD/app" \
            "  database:" "    driver_opts:" "      device: $PWD/persistent/database" "  media:" \
            "    driver_opts:" "      device: ${STUB_RESOLVED:-$PWD/persistent/media}" "      o: bind"
        ;;
    "ps --all")
        echo "${STUB_FOLDER:-}"
        case "$*" in
            *"--filter label=com.docker.compose.project=demo "*) ;;
            *) echo /srv/unrelated ;;
        esac
        ;;
    "volume inspect")
        for volume; do :; done
        case "$volume" in
            demo_app) device=${STUB_APP:-} ;;
            demo_database) device=${STUB_DATABASE:-} ;;
            demo_media) device=${STUB_MEDIA:-} ;;
            *) device="" ;;
        esac
        [ -n "$device" ] || exit 1
        echo "$device"
        ;;
esac
SH
chmod +x "$work/bin/docker"

# project_check <folder of a container> <app volume> <database volume> runs the
# check in the folder $from.
project_check() {
    status=0
    (cd "$from" && STUB_FOLDER=$1 STUB_APP=$2 STUB_DATABASE=$3 PATH="$work/bin:$PATH" \
        bash "$repo/scripts/dev/check-project.sh") >"$OUT" 2>&1 || status=$?
}

LAYOUT="project check"
unset COMPOSE_PROJECT_NAME
folder project
from=$dir
project_check "" "" ""
check "a free name passes, whatever other containers run" test "$status" -eq 0
project_check "$dir" "$dir/app" "$dir/persistent/database"
check "the own containers and volumes pass" test "$status" -eq 0
project_check /srv/other "" ""
check "containers of another folder are refused" test "$status" -ne 0
check "no volume removal is advised for containers" test -z "$(grep -F 'docker volume rm' "$OUT")"
project_check "" "<no value>" ""
check "a plain app volume of an installation is refused" test "$status" -ne 0
project_check "" "${dir}2/app" ""
check "an app volume of another folder is refused" test "$status" -ne 0
check "no removal of an app volume is advised" test -z "$(grep -F 'docker volume rm' "$OUT")"
project_check "" "" "<no value>"
check "a plain database volume of an installation is refused" test "$status" -ne 0
project_check "" "" "${dir}2/persistent/database"
check "a volume of a folder with a longer name is refused" test "$status" -ne 0
check "the message names the setting" grep -qF -- COMPOSE_PROJECT_NAME "$OUT"
# The advice is for the media volume of a folder alone.
check "no removal of a database volume is advised" test -z "$(grep -F 'docker volume rm' "$OUT")"
export STUB_NAME='"demo"'
project_check "$dir" "$dir/app" "$dir/persistent/database"
check "a name that Compose quotes is checked without the quotes" test "$status" -eq 0
export STUB_NAME=other
project_check "/srv/other" "" ""
check "the name that Compose resolves is the one that is checked" grep -qF -- "project name other " "$OUT"
unset STUB_NAME
export STUB_MEDIA="${dir}2/persistent/media"
project_check "" "" ""
check "a media volume of another folder is refused" test "$status" -ne 0
export STUB_MEDIA=/srv/photos
project_check "" "" ""
check "a media folder that the setup does not use is refused" test "$status" -ne 0
check "the message says to remove the volume" grep -qF -- "docker volume rm demo_media" "$OUT"
# Containers of the setup hold the volume until they are removed.
# shellcheck disable=SC2016 # The backticks are literal text of the message.
check "the message says to remove the containers first" grep -qF -- 'run `make down` and then `docker volume rm demo_media`' "$OUT"
# Compose resolves the media folder, for example from a variable in .env.
export STUB_RESOLVED=/srv/photos
project_check "" "" ""
check "the media folder that Compose resolves passes" test "$status" -eq 0
# Compose quotes such a folder and writes its dollar sign twice.
export STUB_MEDIA="/srv/it's #2 \$x" STUB_RESOLVED="'/srv/it''s #2 \$\$x'"
project_check "" "" ""
check "a media folder that Compose quotes passes" test "$status" -eq 0
unset STUB_RESOLVED
export STUB_MEDIA="<no value>"
project_check "" "" ""
check "a plain media volume is refused" test "$status" -ne 0
# Removing a volume without a folder deletes the pictures.
check "no removal of a plain media volume is advised" test -z "$(grep -F 'docker volume rm' "$OUT")"
unset STUB_MEDIA

# Compose records the path it was called with, which can be the link or its target.
LAYOUT="project check through a link"
physical=$(cd "$dir" && pwd -P)
from=$work/link
ln -s "$dir" "$from"
project_check "$from" "$from/app" "$from/persistent/database"
check "paths through the link pass" test "$status" -eq 0
project_check "$physical" "$physical/app" "$physical/persistent/database"
check "paths behind the link pass" test "$status" -eq 0

# The Make targets, run dry in a copy. The stand-in for Docker only has to answer
# for Compose.
mkdir "$work/make-bin"
printf '#!/bin/sh\nexit 0\n' >"$work/make-bin/docker"
chmod +x "$work/make-bin/docker"
folder make
cp -R "$repo/Makefile" "$repo/Make" "$dir/"
printf 'COMPOSE_PROJECT_NAME=demo\n' >"$dir/.env"

# dry_run <target> writes the commands of the target into $OUT.
dry_run() {
    status=0
    (cd "$dir" && env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u TERM GITHUB_TOKEN= \
        PATH="$work/make-bin:$PATH" make -n "$1") >"$OUT" 2>&1 || status=$?
}

# line <pattern> prints the number of the first command that matches.
line() {
    grep -n -m 1 -- "$1" "$OUT" | cut -d: -f1
}

LAYOUT="make down"
dry_run down
check "the dry run ends well" test "$status" -eq 0
check "the test browser is stopped too" grep -qx 'docker compose --profile browser down' "$OUT"

LAYOUT="make down-volumes"
dry_run down-volumes
check "the dry run ends well" test "$status" -eq 0
check "the test browser is removed too" grep -qx 'docker compose --profile browser down -v' "$OUT"

LAYOUT="make _install"
dry_run _install
check "the dry run ends well" test "$status" -eq 0
check "the project name is checked" grep -qxF './scripts/dev/check-project.sh' "$OUT"
check "the images are built" grep -qx 'make build' "$OUT"
check "the check runs before the build" test "$(line check-project.sh)" -lt "$(line '^make build$')"
check "the language files are updated" grep -qF ./scripts/build/update-languages.sh "$OUT"

# The real run, up to the check. The stand-in knows one container, of the project
# demo in another folder.
LAYOUT="make _install on a taken name"
folder taken
cp -R "$repo/Makefile" "$repo/Make" "$repo/scripts" "$repo/install" "$dir/"
printf 'COMPOSE_PROJECT_NAME=demo\n' >"$dir/.env"
mkdir "$work/taken-bin"
cat >"$work/taken-bin/docker" <<'SH'
#!/bin/sh
case "$*" in
    "compose config") echo "name: demo" ;;
    "ps --all"*"label=com.docker.compose.project=demo "*) echo /srv/other ;;
    "volume inspect"*) exit 1 ;;
esac
SH
chmod +x "$work/taken-bin/docker"
status=0
(cd "$dir" && env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u TERM -u COMPOSE_PROJECT_NAME GITHUB_TOKEN= \
    PATH="$work/taken-bin:$PATH" make _install) >"$OUT" 2>&1 || status=$?
check "the run stops" test "$status" -ne 0
check "the message names the project" grep -qF -- "project name demo " "$OUT"

exit "$fail"
