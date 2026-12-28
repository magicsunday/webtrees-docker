#!/usr/bin/env bash
#
# Tests scripts/dev/write-env.sh, which completes the .env of a development setup.
# Each case runs a copy of the script in a folder of its own, without Docker.

set -o errexit -o nounset -o pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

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

# write [<home>] runs the script in $dir. Output in /tmp/out, status in $status.
write() {
    status=0
    env -u DOCKER_HOST -u SUDO_UID -u SUDO_GID HOME="${1:-$work/home}" PATH="$work/bin:$PATH" \
        bash "$dir/scripts/dev/write-env.sh" >/tmp/out 2>&1 || status=$?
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
check "the chain is the development one" is COMPOSE_FILE compose.yaml:compose.mariadb.yaml:compose.pma.yaml:compose.development.yaml:compose.publish.yaml
check "the project is named after the folder" is COMPOSE_PROJECT_NAME myfamily2
check "the user id is the caller's" is LOCAL_USER_ID "$(id -u)"
check "the database is the one in the stack" is MARIADB_HOST db
check "a password is made" test "$(value MARIADB_PASSWORD | wc -c)" -ge 32
check "both passwords differ" test "$(value MARIADB_PASSWORD)" != "$(value MARIADB_ROOT_PASSWORD)"
check "the address is the one in the home network" is DEV_DOMAIN 192.168.1.50:50010
check "HTTPS is not enforced" is ENFORCE_HTTPS FALSE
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
check "no password is printed" test -z "$(grep -F -- "$(value MARIADB_PASSWORD)" /tmp/out)"
check "the build scripts accept the settings" valid_for_scripts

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
check "an empty chain is filled" is COMPOSE_FILE compose.yaml:compose.mariadb.yaml:compose.pma.yaml:compose.development.yaml:compose.publish.yaml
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

LAYOUT="webtrees 2.1"
folder old-line
printf 'WEBTREES_VERSION=%s\n' "$(sed -n 's/.*"webtrees": "\(2\.1\.[0-9]*\)".*/\1/p' "$repo/dev/versions.json" | head -n 1)" >"$dir/.env"
write
check "the PHP version fits that line" is PHP_VERSION 8.4

LAYOUT="folder named webtrees"
folder webtrees
write
check "the name differs from an installation" is COMPOSE_PROJECT_NAME webtrees-dev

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
    check "the message names $2" grep -qF -- "$2" /tmp/out
    check ".env stays as it is" cmp -s "$work/before" "$dir/.env"
}

LAYOUT="an installation in the folder"
folder installed
refused "COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.publish.yaml" "compose.development.yaml"

LAYOUT="external database without its settings"
folder external
refused "COMPOSE_FILE=compose.yaml:compose.pma.yaml:compose.development.yaml:compose.external.yaml" "MARIADB_HOST"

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

LAYOUT="HTTPS without a proxy"
folder https
printf 'ENFORCE_HTTPS=TRUE\n' >"$dir/.env"
write
check "the run ends well" test "$status" -eq 0
check "the setting stays" is ENFORCE_HTTPS TRUE
check "the user is told" grep -qF -- "ENFORCE_HTTPS" /tmp/out

# The project check, with a stand-in for Docker. STUB_FOLDER is the folder of a
# container, STUB_DEVICE the folder of a volume.
cat >"$work/bin/docker" <<'SH'
#!/bin/sh
case "$1 $2" in
    "ps --all") echo "${STUB_FOLDER:-}" ;;
    "volume inspect")
        [ -n "${STUB_DEVICE:-}" ] || exit 1
        echo "$STUB_DEVICE"
        ;;
esac
SH
chmod +x "$work/bin/docker"

# project_check <folder of a container> <device of a volume>
project_check() {
    status=0
    (cd "$dir" && STUB_FOLDER=$1 STUB_DEVICE=$2 PATH="$work/bin:$PATH" \
        bash "$repo/scripts/dev/check-project.sh" demo) >/tmp/out 2>&1 || status=$?
}

LAYOUT="project check"
folder project
project_check "" ""
check "a free name passes" test "$status" -eq 0
project_check "$dir" "$dir/persistent/database"
check "the own containers and volumes pass" test "$status" -eq 0
project_check /srv/other ""
check "containers of another folder are refused" test "$status" -ne 0
project_check "" "<no value>"
check "a plain volume of an installation is refused" test "$status" -ne 0
project_check "" "${dir}2/persistent/database"
check "a volume of a folder with a longer name is refused" test "$status" -ne 0
check "the message names the setting" grep -qF -- COMPOSE_PROJECT_NAME /tmp/out

rm -f /tmp/out
exit "$fail"
