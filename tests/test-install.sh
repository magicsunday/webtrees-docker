#!/usr/bin/env bash
#
# Tests the installer with a stand-in for docker, under the Bash of macOS and piped in
# as `curl | bash` does.
#
# Usage:
#   ./tests/test-install.sh

set -o errexit -o nounset -o pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)
# shellcheck source=scripts/lib/images.env
source "$repo/scripts/lib/images.env"

status=0
docker run --rm -i --network none \
    -v "$repo:/repo:ro" \
    -v "$repo/tests/lib/check.sh:/check.sh:ro" \
    "$CI_IMAGE_BASH_MACOS" bash -s <<'CHECKS' || status=1
set -o nounset
# shellcheck source=/dev/null
source /check.sh

mkdir /stand-in /image
cp /repo/webtrees /repo/compose.*.yaml /repo/compose.yaml /image/
cat > /stand-in/docker <<'DOCKER'
#!/usr/local/bin/bash
# The input belongs to the installer, so a call that reads it breaks the test.
cat > /dev/null
echo "$*" >> /tmp/calls
[[ -z "${COMPOSE_FILE:-}${APP_PORT:-}${MARIADB_HOST:-}${WEBTREES_TAG:-}${SELF_SIGNED_HOST:-}${ENFORCE_HTTPS:-}${NGINX_TRUSTED_PROXIES:-}${ACME_DIRECTORY:-}${ENVIRONMENT:-}${DEV_DOMAIN:-}${UPLOAD_LIMIT:-}${!PHP_@}${!WT_SMTP_@}" || "$1" != compose || "$2" == version ]] \
    || { echo "made-up other installation" >&2; exit 1; }
[[ -z "${QUERY_FAILS:-}" || "$*" != "$QUERY_FAILS"* ]] || exit 1
echo "$* ${WT_ADMIN_USER:-} ${WT_ADMIN_EMAIL:-} ${WT_ADMIN_PASSWORD-unset}" >> /tmp/passed
[[ -z "${FAIL_ON:-}" || "$*" != *"$FAIL_ON"* ]] || { echo "${MESSAGE:-made-up failure}" >&2; exit 1; }
case "$*" in
    "compose version"*) echo "${VERSION:-v2.17.0}" ;;
    "ps --all"*) echo "${CONTAINERS:-}" ;;
    "volume ls"*) echo "${VOLUMES:-}" ;;
    *webtrees-stack*) tar -C /image -cf - . ;;
    *WT_ADMIN_USER*) echo "${SETUP:-Created the administrator}"; exit "${SETUP_STATUS:-0}" ;;
esac
DOCKER
# A default route, so that the address does not depend on the test container.
cat > /stand-in/ip <<'IP'
#!/usr/local/bin/bash
case "$*" in
    *route*) echo "default via 192.168.1.1 dev eth0" ;;
    *) echo "2: eth0    inet 192.168.1.50/24 scope global eth0" ;;
esac
IP
chmod +x /stand-in/*
PATH="/stand-in:$PATH"
echo 'umask() { :; }' > /no-umask

# folder [<line of .env>...] makes a new empty folder and goes there.
folder() {
    rm -rf /home/tree
    mkdir -p /home/tree
    cd /home/tree || exit 1
    [[ $# -eq 0 ]] || printf '%s\n' "$@" > .env
}
# run [<VARIABLE=value>...] <option>..., the output lies in /tmp/out
run() {
    local settings=()
    while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do
        settings[${#settings[@]}]=$1
        shift
    done
    : > /tmp/calls
    : > /tmp/passed
    env COMPOSE_FILE=other.yaml APP_PORT=1 MARIADB_HOST=other WEBTREES_TAG=other SELF_SIGNED_HOST=other ENFORCE_HTTPS=other NGINX_TRUSTED_PROXIES=other ACME_DIRECTORY=other ENVIRONMENT=other DEV_DOMAIN=other UPLOAD_LIMIT=other PHP_MEMORY_LIMIT=other PHP_MAX_EXECUTION_TIME=other WT_SMTP_HOST=other WT_SMTP_PORT=other ${settings[@]+"${settings[@]}"} bash -s -- "$@" < /repo/install > /tmp/out 2>&1
}
refused() { ! run "$@"; }
says() { grep -qF -- "$1" /tmp/out; }
called() { grep -qF -- "$1" /tmp/calls; }
never() { ! called "$1"; }
value() { sed -n "s/^$1=//p" .env | tail -n 1; }
nothing_there() { [[ -z "$(ls -A)" ]]; }

folder
check "an installation ends well" run --yes
check "the address is shown" says "https://192.168.1.50:28443"
check "the certificate names it" test "$(value SELF_SIGNED_HOST)" = 192.168.1.50
check "the warning of the browser is announced" says "warns"
check "only the user can read .env" test "$(stat -c %a .env)" = 600
check "the variant is MariaDB with an own certificate" test "$(value COMPOSE_FILE)" \
    = compose.yaml:compose.mariadb.yaml:compose.selfsigned.yaml:compose.override.yaml
check "the project has the name of the folder" test "$(value COMPOSE_PROJECT_NAME)" = tree
check "the line is written down" test "$(value WEBTREES_TAG)" = 2.2
check "every file of the chain is there" test -f compose.yaml -a -f compose.mariadb.yaml -a -f compose.selfsigned.yaml -a -f compose.override.yaml
check "the folders are there" test -d data -a -d modules -a -d backup
check "the script for updates runs" test -x webtrees
check "no temporary folder stays" test -z "$(ls -d .webtrees-new.* 2>/dev/null)"
check "both passwords are random" test "$(value MARIADB_PASSWORD | wc -c)" -eq 33 -a "$(value MARIADB_ROOT_PASSWORD | wc -c)" -eq 33 \
    -a "$(value MARIADB_PASSWORD)" != "$(value MARIADB_ROOT_PASSWORD)"
password=$(sed -n 's/^Password:  //p' /tmp/out)
check "the password of the administrator is shown" test "${#password}" -eq 20
check "the setup gets it with the defaults" grep -q "phpfpm true admin admin@example.org $password" /tmp/passed
check "it is in no argument" never "$password"
check "the containers that stay do not get it" grep -qx "compose up --detach --wait   unset" /tmp/passed
check "it is not stored" bash -c "! grep -rq '$password' /home/tree"
check "the image is loaded before the port is checked" test "$(grep -oE '^pull|-p 28443:80' /tmp/calls | tr '\n' ' ')" = "pull -p 28443:80 "
check "webtrees starts" called "compose up --detach --wait"
first=$(cat .env)

echo "services: {nginx: {}}" > compose.override.yaml
check "a second run ends well" run --yes
check "it keeps own changes to the services" grep -q nginx compose.override.yaml
check "it changes no setting" test "$(cat .env)" = "$first"
check "it loads no newer image" never "pull"
check "it shows the address again" says "https://192.168.1.50:28443"
check "it creates no other administrator" never WT_ADMIN_USER
check "it shows no password" bash -c "! grep -q Password: /tmp/out"
check "a run after a break creates the administrator" run "FAIL_ON=-T phpfpm true" --yes --admin-user eva
check "it takes the name" grep -q "phpfpm true eva" /tmp/passed
check "another port is added" run --yes --port 8080
check "it counts" test "$(value APP_PORT)" = 8080

folder
check "a known address goes first" run HOST_LAN_IP=192.168.9.9 --yes
check "it is shown" says "https://192.168.9.9:28443"

# The setup can fail after it created the account, at a wrong mail setting for example.
folder
check "a setup that fails after the account ends with an error" refused SETUP_STATUS=1 --yes
password=$(sed -n 's/^Password:  //p' /tmp/out)
check "the password is shown all the same" test "${#password}" -eq 20
check "it is the one of the account" grep -q "phpfpm true admin admin@example.org $password" /tmp/passed
check "the message says how to go on" says "Start the installer again"
folder
check "a setup that fails before the account ends with an error" refused SETUP="made-up failure" SETUP_STATUS=1 --yes
check "no password is shown for it" bash -c "! grep -q Password: /tmp/out"

# A volume of a NAS can ignore the umask, so the modes are set on their own.
folder
check "an installation without a working umask ends well" run "BASH_ENV=/no-umask" --yes
check "only the user can read .env there" test "$(stat -c %a .env)" = 600

# The image of an earlier version has no compose files.
folder
check "an image without the files is refused" refused "FAIL_ON=webtrees-stack" --yes
check "the message says why" says "too old"
check "the next run ends well" run --yes
check "it loads the image again" called "pull"
check "a run after that loads nothing" run --yes
check "the image stays" never "pull"

# Docker Compose reads these forms as well. The values of the shell are empty here, so
# only the lines of .env are at work.
folder "APP_PORT = 8099" "export MARIADB_HOST=db.example.org" "  export  WEBTREES_TAG = '2.1'"
check "other forms of a line are read" run COMPOSE_FILE= APP_PORT= MARIADB_HOST= WEBTREES_TAG= --yes
check "the port of the line is checked" called "-p 8099:80"
check "no other port is added" test "$(grep -c APP_PORT .env)" -eq 1
check "the own server is" grep -q "^COMPOSE_FILE=.*compose.external-db.yaml" .env
check "the version of the line is loaded" called "webtrees-php-full:2.1"

for query in "ps --all" "volume ls"; do
    folder
    check "a failed '$query' ends the installation" refused "QUERY_FAILS=$query" --yes
    check "nothing is written after a failed '$query'" nothing_there
done

folder
check "all options are taken" run --port 8080 --admin-user eva --admin-email eva@example.org --yes
check "the port is" test "$(value APP_PORT)" = 8080
check "the port is checked" called "-p 8080:80"
check "the administrator is" grep -q "phpfpm true eva eva@example.org" /tmp/passed
folder
check "the highest port is taken" run --port 65535 --yes
folder
run --port
check "an option without its value says so" says "--port needs a value"
for wrong in "--port" "--port 0" "--port 65536" "--port x" "--edition full" "--mode standalone"; do
    folder
    # shellcheck disable=SC2086 # The words are the arguments.
    check "'$wrong' is refused" refused $wrong
    check "'$wrong' calls no Docker" test ! -s /tmp/calls
done

# A prepared .env, the last line without its end.
folder "MARIADB_PASSWORD='a \$b #c'" "WEBTREES_TAG=2.1" "COMPOSE_PROJECT_NAME='other'"
printf 'PHP_MEMORY_LIMIT=1G' >> .env
prepared=$(cat .env)
check "a prepared .env ends well" run --yes
check "its lines stay" bash -c 'grep -qxF "$1" .env && [[ "$(cat .env)" == *"$2"* ]]' - "PHP_MEMORY_LIMIT=1G" "$prepared"
check "nothing is there twice" test -z "$(cut -d= -f1 .env | sort | uniq -d)"
check "only the user can read it now" test "$(stat -c %a .env)" = 600
check "its version is loaded" called "pull ghcr.io/magicsunday/webtrees-php-full:2.1"
check "its project name is checked" called "label=com.docker.compose.project=other"

chain() {
    folder "${@:3}"
    check "$1: the installation ends well" run --yes
    check "$1: the variant" test "$(value COMPOSE_FILE)" = "compose.yaml:$2:compose.override.yaml"
}
chain "a database server" compose.external-db.yaml:compose.selfsigned.yaml MARIADB_HOST=192.168.1.9 MARIADB_PASSWORD=x
check "it gets no other password" test "$(value MARIADB_PASSWORD)" = x
chain "SQLite" compose.sqlite.yaml:compose.selfsigned.yaml SQLITE_DBNAME=webtrees
check "SQLite: no password for a server" test -z "$(value MARIADB_ROOT_PASSWORD)"
chain "a folder for pictures" compose.mariadb.yaml:compose.selfsigned.yaml:compose.media.yaml WEBTREES_MEDIA_DIR=/photos
chain "a domain" compose.mariadb.yaml:compose.https.yaml DOMAIN=tree.example.org
check "the domain is the address" says "https://tree.example.org"
check "http and https are checked" called "-p 80:80"
check "and https" called "-p 443:80"
check "no port is written down" test -z "$(value APP_PORT)"
check "no own certificate is asked for" test -z "$(value SELF_SIGNED_HOST)"
check "the user is told what the certificate needs" says "docker compose logs nginx"
chain "a domain in quotes" compose.mariadb.yaml:compose.https.yaml 'DOMAIN="tree.example.org" # mine'
check "the address has no quotes" says "https://tree.example.org"
for setting in TRAEFIK_NETWORK=proxy TRAEFIK_CERTRESOLVER=made-up; do
    chain "a domain with $setting" compose.mariadb.yaml:compose.traefik.yaml DOMAIN=tree.example.org "$setting"
    check "$setting: Traefik holds the ports" never "-p 443:80"
done

folder
check "the domain can be an option" run --domain tree.example.org --yes
check "it is written down" test "$(value DOMAIN)" = tree.example.org
check "it takes the file for a public site" grep -q "^COMPOSE_FILE=.*compose.https.yaml" .env
folder
check "an address in place of a domain is taken apart" run --domain https://tree.example.org/ --yes
check "only the name is written" test "$(value DOMAIN)" = tree.example.org
for wrong in "tree.example.org/path" "tree example.org" "a;b"; do
    folder
    check "the domain '$wrong' is refused" refused --domain "$wrong" --yes
    check "nothing is written for '$wrong'" nothing_there
done
folder DOMAIN=https://tree.example.org
check "a wrong domain in .env is refused" refused --yes
check "the .env stays" test "$(cat .env)" = DOMAIN=https://tree.example.org

folder "COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.publish.yaml"
check "a chain for an own proxy stays" run --yes
check "it keeps http and its port" says "http://192.168.1.50:28080"
check "the port is written" test "$(value APP_PORT)" = 28080
check "no certificate is asked for it" test -z "$(value SELF_SIGNED_HOST)"
check "a domain for an own proxy is refused" refused --domain tree.example.org --yes
check "no domain is written for it" test -z "$(value DOMAIN)"
folder "COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.publish.yaml" APP_PORT=8080
check "a prepared port for an own proxy ends well" run --yes
check "it keeps that port" test "$(value APP_PORT)" = 8080
check "it shows that port" says "http://192.168.1.50:8080"
folder
run --yes
check "a domain for an installation in the home network is refused" refused --domain tree.example.org --yes
check "the message names COMPOSE_FILE" says "COMPOSE_FILE"
check "no domain is written" test -z "$(value DOMAIN)"
folder WT_ADMIN_USER=eva WT_ADMIN_PASSWORD=made-up
check "a prepared administrator ends well" run --yes
check "the password comes from .env" grep -q "phpfpm true eva admin@example.org unset" /tmp/passed
check "it is not shown" bash -c "! grep -q made-up /tmp/out"
check "the user is told to remove it" says "remove it there"
folder
check "an account that was there ends well" run "SETUP=The administrator already exists" --yes
check "no password is shown for it" bash -c "! grep -q Password: /tmp/out"

# The certificate name of .env counts, not the present address of the computer.
folder SELF_SIGNED_HOST=nas.lan
check "a stored certificate name ends well" run --yes
check "it stays" test "$(value SELF_SIGNED_HOST)" = nas.lan
check "it is the address" says "https://nas.lan:28443"
folder SELF_SIGNED_HOST=fd00::5
check "an IPv6 address ends well" run --yes
check "it is shown in brackets" says "https://[fd00::5]:28443"
folder DOMAIN=old.example.org
check "another domain ends well" run --domain tree.example.org --yes
check "it counts" test "$(value DOMAIN)" = tree.example.org
check "it is the address" says "https://tree.example.org"
folder "COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.https.yaml" DOMAIN=tree.example.org
check "a prepared chain for a public site ends well" run --yes
check "it stays" test "$(value COMPOSE_FILE)" = compose.yaml:compose.mariadb.yaml:compose.https.yaml
check "its ports are checked" called "-p 443:80"
folder "COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.traefik.yaml" DOMAIN=tree.example.org
check "a prepared chain with Traefik ends well" run --yes
check "it stays" test "$(value COMPOSE_FILE)" = compose.yaml:compose.mariadb.yaml:compose.traefik.yaml
check "Traefik holds its ports" never "-p 443:80"
folder
check "a port for a domain is refused" refused --domain tree.example.org --port 8080 --yes
check "the message names the option" says "--port"
check "nothing is written" nothing_there
folder "COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.override.yaml"
check "a chain without an access file ends well" run --yes
check "no half address is shown" bash -c "! grep -qE 'https?://( |$)' /tmp/out"
check "the missing file is named" says "names no access file"
folder "COMPOSE_FILE=compose.yaml:compose.mariadb.yaml:compose.traefik.yaml:compose.override.yaml"
check "a chain for Traefik without a domain ends well" run --yes
check "the missing domain is named" says "unknown, because .env names no DOMAIN"

# The project takes the name that Docker Compose accepts.
rm -rf /home/_My.Tree
mkdir /home/_My.Tree
cd /home/_My.Tree || exit 1
check "a folder with capitals, a dot and an underscore ends well" run --yes
check "the project name is normalised" test "$(value COMPOSE_PROJECT_NAME)" = mytree

# The folder.
folder
touch photo.jpg
check "a folder with other files ends well" run --yes
check "the installation has a folder of its own" test -f webtrees/.env -a ! -e .env
check "a second run there finds it" run --yes
check "it loads nothing" never "pull"
folder
touch .photo
check "a hidden file counts as well" run --yes
check "the installation has its own folder there" test -f webtrees/.env -a ! -e .env
folder
mkdir webtrees
touch webtrees/photo.jpg
check "two folders with other files are refused" refused --yes
folder
touch install
check "a folder with only the installer counts as empty" run --yes
check "it is used" test -f .env
folder A=1
touch Dockerfile
check "the source code is refused" refused --yes
check "the message names the way for development" says "make install"
check "the .env there stays" test "$(cat .env)" = A=1
folder A=1
echo "- app:/var/www/html" > compose.yaml
check "an earlier layout is refused" refused --yes
check "the message says to install anew" says "Install webtrees anew"
check "the .env there stays too" test "$(cat .env)" = A=1

# Nothing stays behind when a check fails.
before() {
    folder
    check "$1 is refused" refused "${@:3}" --yes
    check "$1: the message" says "$2"
    check "$1: the folder stays empty" nothing_there
}
before "a missing Docker" "Docker does not answer" FAIL_ON=info
before "a user without the right" "sudo" FAIL_ON=info "MESSAGE=permission denied"
before "an old Compose" "2.17 or later" VERSION=2.16.0
before "a missing Compose" "2.17 or later" "FAIL_ON=compose version"
before "a name in use by containers" "COMPOSE_PROJECT_NAME" CONTAINERS=abc
before "a name in use by volumes" "COMPOSE_PROJECT_NAME" VOLUMES=tree_database
before "an image that cannot be loaded" "could not be loaded" FAIL_ON=webtrees-php-full:2.2
before "a port in use" "--port" "FAIL_ON=-p 28443:80"
folder
check "a port for the domain in use is refused" refused "FAIL_ON=-p 443:80" --domain tree.example.org --yes
check "the message names the other ways" says "compose.publish.yaml"
check "the folder stays empty" nothing_there
folder
touch photo.jpg
check "a check that fails in a new folder is refused" refused CONTAINERS=abc --yes
check "the new folder goes" test ! -e webtrees
folder
check "an image that is only here ends well" run "FAIL_ON=pull" --yes
check "Compose 5 is new enough" run VERSION=5.1.0 --yes

# A break after that is repaired by the next run.
for broken in webtrees-stack "phpfpm true" "compose up"; do
    folder
    check "$broken fails: the installation ends with an error" refused "FAIL_ON=$broken" --yes
    check "$broken fails: the message says how to go on" says "Start the installer again"
    first=$(value MARIADB_PASSWORD)
    check "$broken fails: the next run ends well" run CONTAINERS=abc VOLUMES=abc --yes
    check "$broken fails: the password of the database stays" test "$(value MARIADB_PASSWORD)" = "$first"
done
folder
refused FAIL_ON=webtrees-stack --yes
check "an image without the files is named as too old" says "too old for this installer"
folder
refused "FAIL_ON=compose up" --yes
check "the password is shown when the start fails" says "Password:"

folder
check "sudo ends well" run SUDO_UID=1026 SUDO_GID=100 --yes
check "webtrees writes as the user" test "$(value LOCAL_USER_ID):$(value LOCAL_GROUP_ID)" = 1026:100
check "the files belong to the user" test "$(stat -c %u:%g .env webtrees compose.yaml compose.override.yaml data modules backup .webtrees-files | sort -u)" = 1026:100
check "a folder that was there keeps its owner" test "$(stat -c %u .)" = 0
check "the command for updates has sudo" says "sudo ./webtrees update"
folder
touch photo.jpg
run SUDO_UID=1026 SUDO_GID=100 --yes
check "a new folder belongs to the user" test "$(stat -c %u:%g webtrees)" = 1026:100
folder
run --yes
check "root alone sets no user" test -z "$(value LOCAL_USER_ID)"
folder
run DOCKER_HOST=ssh://other --yes
check "another computer has no address here" says "Address:   https://localhost:28443"
check "the text says what to do" says "address of this computer"

folder
check "the development mode is gone" refused --mode dev
check "the message names the option" says "Unknown option --mode"
check "nothing is installed by it" nothing_there
folder
head -c 9000 /repo/install | bash > /tmp/out 2>&1
check "a download that breaks off does nothing" nothing_there

exit "$fail"
CHECKS

# The questions need a terminal, which the program `script` of this image provides.
docker run --rm -i --network none \
    -v "$repo:/repo:ro" \
    -v "$repo/tests/lib/check.sh:/check.sh:ro" \
    "$CI_IMAGE_PYTHON" bash -s <<'CHECKS' || status=1
set -o nounset
# shellcheck source=/dev/null
source /check.sh

mkdir /stand-in
cat > /stand-in/docker <<'DOCKER'
#!/usr/bin/env bash
echo "$* ${WT_ADMIN_USER:-} ${WT_ADMIN_EMAIL:-}" >> /tmp/calls
case "$*" in
    "compose version"*) echo 2.30.0 ;;
    *webtrees-stack*) tar -C /repo -cf - webtrees compose.yaml compose.mariadb.yaml compose.selfsigned.yaml compose.https.yaml ;;
    *WT_ADMIN_USER*) echo "Created the administrator" ;;
esac
DOCKER
chmod +x /stand-in/docker
export PATH="/stand-in:$PATH"

# answers <text> <option>... types the text and runs the installer behind a pipe.
answers() {
    rm -rf /tree /tmp/calls
    mkdir /tree
    cd /tree || exit 1
    printf '%b' "$1" | timeout 60 script -q -e -c "cat /repo/install | bash -s -- ${*:2}" /dev/null > /tmp/out 2>&1
}
says() { grep -qF -- "$1" /tmp/out; }

check "the answers are taken" answers '1\neva\neva@example.org\n'
check "the first question names both ways" says "2) on the internet"
check "the administrator has the answers" grep -q "phpfpm true eva eva@example.org" /tmp/calls
check "an empty answer takes the default" answers '\n\n\n'
check "the administrator has the defaults" grep -q "phpfpm true admin admin@example.org" /tmp/calls
check "an option needs no question" answers '1\n' --admin-user eva --admin-email eva@example.org
check "--yes asks nothing" answers '' --yes
check "no question is shown" bash -c "! grep -q 'Where should' /tmp/out"
check "the way to the internet ends well" answers '2\ntree.example.org\neva\neva@example.org\n'
check "the domain is asked for and written" grep -qx "DOMAIN=tree.example.org" /tree/.env
check "with the file for a public site" grep -q "^COMPOSE_FILE=.*compose.https.yaml" /tree/.env
refused_answers() { ! answers "$@"; }
check "no domain is refused" refused_answers "2\\n\\n"
check "it writes nothing then" test -z "$(ls -A /tree)"
check "a domain with a port is refused" refused_answers "2\\ntree.example.org:8443\\neva\\neva@example.org\\n"
check "the message says what a domain looks like" says "That is no name"
check "a closed terminal ends with an error" bash -c '! "$@"' - timeout 60 script -q -e -c "bash /repo/install </dev/null" /dev/null </dev/null

exit "$fail"
CHECKS

exit "$status"
