#!/usr/bin/env bash
#
# Completes the .env of a development setup in this folder. A setting that .env
# already has stays, an empty one counts as missing. Called by `make install`.

set -o errexit -o nounset -o pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

readonly DEVELOPMENT_CHAIN=compose.yaml:compose.mariadb.yaml:compose.pma.yaml:compose.development.yaml:compose.publish.yaml

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

# The address of this computer in the home network, the same way `install` finds it.
for name in _filter_lan_ipv4 _default_route_ipv4 _macos_lan_ipv4 lan_address; do
    definition=$(sed -n "/^$name() {\$/,/^}\$/p" install)
    [[ -n "$definition" ]] || fail "install does not define $name"
    eval "$definition"
done

# The value that Docker Compose takes from .env for a name.
setting() {
    [[ -f .env ]] || return 0
    sed -nE "s/^[[:space:]]*(export[[:space:]]+)?$1[[:space:]]*=[[:space:]]*//p" .env | tail -n 1 \
        | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e "s/^'\(.*\)'\$/\1/" -e 's/^"\(.*\)"$/\1/'
}

lines=""

# add <name> <value> adds a setting that .env does not have.
add() {
    [[ -n "$(setting "$1")" ]] || lines+="$1=$2"$'\n'
}

# The folder name in the form that Docker Compose accepts. An installation is
# named `webtrees`, so the development setup gets another name.
project_name() {
    local name
    name=$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-' | sed 's/^[_-]*//')
    [[ -n "$name" && "$name" != webtrees ]] || name="webtrees-dev"
    printf '%s' "$name"
}

random() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }

chain=$(setting COMPOSE_FILE)
chain=${chain:-$DEVELOPMENT_CHAIN}
[[ ":$chain:" == *:compose.development.yaml:* ]] \
    || fail "COMPOSE_FILE in .env does not name compose.development.yaml, so this folder holds another setup. Use a folder of its own for development."

external=""
[[ ":$chain:" != *:compose.external.yaml:* ]] || external=1
traefik=""
[[ ":$chain:" != *:compose.traefik.yaml:* ]] || traefik=1

[[ -z "$external" || (-n "$(setting MARIADB_HOST)" && -n "$(setting MARIADB_PASSWORD)") ]] \
    || fail "Write MARIADB_HOST and MARIADB_PASSWORD of your database server into .env first."
[[ -z "$traefik" || -n "$(setting DEV_DOMAIN)" ]] \
    || fail "Write DEV_DOMAIN=<your domain> into .env first."

add ENVIRONMENT development
add COMPOSE_FILE "$chain"
add COMPOSE_PROJECT_NAME "$(project_name)"

# The value that .env.dist gives a name.
default() { sed -n "s/^$1=//p" .env.dist; }

for key in WEBTREES_VERSION WEBTREES_NGINX_VERSION NGINX_CONFIG_REVISION NGINX_BASE DOCKER_SERVER; do
    add "$key" "$(default "$key")"
done

# The newest PHP version that the images of this webtrees version are built with.
# The rows of that version stand in dev/versions.json with the newest one first.
webtrees=$(setting WEBTREES_VERSION)
webtrees=${webtrees:-$(default WEBTREES_VERSION)}
php=$(sed -n "s/.*\"webtrees\": *\"${webtrees//./\\.}\", *\"php\": *\"\([0-9.]*\)\".*/\1/p" dev/versions.json | head -n 1)
add PHP_VERSION "${php:-$(default PHP_VERSION)}"

add LOCAL_USER_ID "${SUDO_UID:-$(id -u)}"
add LOCAL_USER_NAME developer
# The group of the web server in the images.
add LOCAL_GROUP_ID 82
add LOCAL_GROUP_NAME www-data

if [[ -z "$external" ]]; then
    add MARIADB_HOST db
    add MARIADB_PASSWORD "$(random)"
    add MARIADB_ROOT_PASSWORD "$(random)"
fi
add MARIADB_PORT 3306
add MARIADB_DATABASE webtrees
add MARIADB_USER webtrees
add USE_EXISTING_DB 0

add APP_DIR ./app
add APP_PORT 50010
add PMA_PORT 50011

if [[ -n "$traefik" ]]; then
    add ENFORCE_HTTPS TRUE
else
    port=$(setting APP_PORT)
    address=$(lan_address)
    add DEV_DOMAIN "${address:-localhost}:${port:-50010}"
    add ENFORCE_HTTPS FALSE
fi

add WEBTREES_TABLE_PREFIX wt_
add WEBTREES_REWRITE_URLS 0
add PHP_MAX_EXECUTION_TIME 30
add PHP_MAX_INPUT_VARS 1000
add PHP_MEMORY_LIMIT 256M
add PHP_POST_MAX_SIZE 128M
add PHP_UPLOAD_MAX_FILESIZE 128M
add UPLOAD_LIMIT 32M

# The buildbox reads the keys and the Git settings of the caller. Docker would
# create a missing source as a folder of root, so /dev/null stands in for it.
ssh_dir=/dev/null
[[ ! -d "${HOME:-}/.ssh" ]] || ssh_dir=$HOME/.ssh
git_config=/dev/null
[[ ! -f "${HOME:-}/.gitconfig" ]] || git_config=$HOME/.gitconfig
add HOST_SSH_DIR "'$ssh_dir'"
add HOST_GITCONFIG "'$git_config'"

umask 077
touch .env
chmod 600 .env
if [[ -n "$lines" ]]; then
    [[ -z "$(tail -c 1 .env)" ]] || printf '\n' >>.env
    printf '%s' "$lines" >>.env
    echo "Wrote the missing settings into .env"
fi

# webtrees and the database write into these folders.
umask 022
created=()
for folder in persistent persistent/database persistent/media app; do
    [[ -d "$folder" ]] || { mkdir "$folder"; created+=("$folder"); }
done

# With sudo the files belong to the user who called it.
if [[ -n "${SUDO_UID:-}" ]]; then
    chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" .env ${created[@]+"${created[@]}"}
fi

if [[ -z "$traefik" && "$(setting ENFORCE_HTTPS)" == [Tt][Rr][Uu][Ee] ]]; then
    echo "ENFORCE_HTTPS=TRUE is set in .env, so the pages are only reachable over HTTPS. Set it to FALSE for a setup without a reverse proxy."
fi
