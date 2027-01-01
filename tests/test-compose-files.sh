#!/usr/bin/env bash
#
# Checks what Docker Compose makes of the compose files, for each database with each
# access and for the chains of the development setup.
#
# Usage:
#   ./tests/test-compose-files.sh

set -o errexit -o nounset -o pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib/images.env
source "$repo_root/scripts/lib/images.env"

# Compose reads the .env next to the files, so copies keep the one of the checkout out.
project=$(mktemp -d)
trap 'rm -rf -- "$project"' EXIT
cp "$repo_root"/compose*.yaml "$project/"
rm -f "$project/compose.override.yaml"

failed=0

pass() { echo "PASS  $1"; }

fail() {
    echo "FAIL  $1"
    failed=1
}

# merge <chain> [<name>=<value> ...] prints the merged configuration as JSON.
merge() {
    local chain=$1
    shift
    : >"$project/.env"
    [[ $# -eq 0 ]] || printf '%s\n' "$@" >"$project/.env"
    (cd "$project" && env -i PATH="$PATH" HOME="$project" COMPOSE_FILE="$chain" \
        docker compose config --format json)
}

# oldest_accepts <name> <chain> hands the files and the .env of the last merge to
# the oldest Compose that install accepts.
oldest_accepts() {
    if docker run --rm --network none -v "$project:/project:ro" -w /project -e COMPOSE_FILE="$2" \
        --entrypoint /docker-compose "$CI_IMAGE_COMPOSE_OLDEST" config --quiet; then
        pass "$1: the oldest Compose accepts $2"
    else
        fail "$1: the oldest Compose accepts $2"
    fi
}

# check <name> <jq condition> notes a check of the configuration in $merged.
names=()
conditions=""
check() {
    names+=("$1")
    conditions+="${conditions:+,} ([try ($2) catch false] == [true])"
}

# run_checks evaluates them in one container, because its start takes most of the time.
run_checks() {
    local result index=0
    result=$(docker run --rm -i --network none "$CI_IMAGE_JQ" "$conditions" <<<"$merged") || result=""
    while [[ "$index" -lt "${#names[@]}" ]]; do
        if [[ "$(sed -n "$((index + 1))p" <<<"$result")" == true ]]; then
            pass "${names[index]}"
        else
            fail "${names[index]}"
        fi
        index=$((index + 1))
    done
    names=()
    conditions=""
}

# installation <name> <chain> [<name>=<value> ...] merges a chain and checks what
# all installations have in common.
installation() {
    local name=$1 chain=$2
    shift 2
    if ! merged=$(merge "$chain" "$@"); then
        fail "$name: Compose accepts $chain"
        merged=null
        return
    fi
    pass "$name: Compose accepts $chain"
    oldest_accepts "$name" "$chain"

    check "$name: code, data and modules are mounts of their own" '
        [.services.phpfpm.volumes[].target] | contains(["/var/www/html", "/var/www/data", "/var/www/modules"])'
    check "$name: nginx sees the code only, and only reads it" '
        [.services.nginx.volumes[] | select(.target != "/etc/nginx/tls" and .target != "/var/lib/nginx-acme")]
        | length == 1 and .[0].target == "/var/www/html" and .[0].read_only'
    check "$name: the code follows the image" '.services.phpfpm.environment.WEBTREES_AUTO_SEED == "true"'
    check "$name: only nginx knows the HTTPS switch" '.services.phpfpm.environment | has("ENFORCE_HTTPS") | not'
    check "$name: nginx waits for php-fpm and restarts with it" '
        .services.nginx.depends_on.phpfpm | .condition == "service_healthy" and .restart'
    check "$name: no development service" '
        .services | has("pma") or has("buildbox") or has("browser") | not'
}

oldest=${CI_IMAGE_COMPOSE_OLDEST#*:v}
if grep -qF "Docker Compose ${oldest%.*} or later" "$repo_root/install"; then
    pass "the oldest Compose is the one that install asks for"
else
    fail "the oldest Compose is the one that install asks for"
fi

database=(MARIADB_PASSWORD=made-up MARIADB_ROOT_PASSWORD=made-up)
external=(MARIADB_HOST=192.0.2.7 MARIADB_PASSWORD=made-up)
domain=(DOMAIN=tree.example.org)

installation "the client for an external database" compose.yaml:compose.external-db.yaml:compose.publish.yaml \
    "${external[@]}" COMPOSE_PROFILES=tools WEBTREES_DATA_DIR=/srv/data
check "the client gets the address and the password" '
    .services["db-client"].environment | .MARIADB_HOST == "192.0.2.7" and .MARIADB_PORT == "3306" and .MYSQL_PWD == "made-up"'
check "the client can read the TLS files in the data folder" '
    .services["db-client"].volumes | length == 1
        and (.[0] | .source == "/srv/data" and .target == "/data" and .read_only)'
run_checks

for access in publish traefik selfsigned https; do
    installation "MariaDB, $access" "compose.yaml:compose.mariadb.yaml:compose.$access.yaml" \
        "${database[@]}" "${domain[@]}"
    check "MariaDB, $access: php-fpm waits for the database" \
        '.services.phpfpm.depends_on.db.condition == "service_healthy"'
    check "MariaDB, $access: the database lies in the volume of the project" '
        .services.db.volumes[] | select(.target == "/var/lib/mysql") | .type == "volume" and .source == "database"'
    run_checks

    installation "external database, $access" "compose.yaml:compose.external-db.yaml:compose.$access.yaml" \
        "${external[@]}" "${domain[@]}"
    check "external database, $access: no database of its own, the client only on request" '
        .services | has("db") or has("db-client") | not'
    check "external database, $access: php-fpm connects to the given server" \
        '.services.phpfpm.environment.MARIADB_HOST == "192.0.2.7"'
    check "external database, $access: the health check asks the server" \
        '.services.phpfpm.healthcheck.test[1] | contains("new PDO(")'
    run_checks

    installation "SQLite, $access" "compose.yaml:compose.sqlite.yaml:compose.$access.yaml" "${domain[@]}"
    check "SQLite, $access: no database of its own" '.services | has("db") | not'
    check "SQLite, $access: the name of the file has a default" \
        '.services.phpfpm.environment.SQLITE_DBNAME == "webtrees"'
    run_checks
done

if merged=$(merge compose.yaml:compose.sqlite.yaml:compose.publish.yaml); then
    check "publish: the port has a default" '.services.nginx.ports[0] | .published == "28080" and .target == 80'
    check "publish: http stays possible" '.services.nginx.environment.ENFORCE_HTTPS == "FALSE"'
    check "data and modules lie next to the compose files" '
        [.services.phpfpm.volumes[] | select(.type == "bind") | .source | split("/") | last] | sort == ["data", "modules"]'
    run_checks
else
    fail "defaults: Compose accepts the files"
fi

if merged=$(merge compose.yaml:compose.sqlite.yaml:compose.selfsigned.yaml); then
    check "own certificate: only https is open, on a port with a default" '
        .services.nginx.ports | length == 1 and (.[0] | .published == "28443" and .target == 443)'
    check "own certificate: it names this computer without a setting" \
        '.services.nginx.environment.SELF_SIGNED_HOST == "localhost"'
    check "own certificate: it stays in a volume" '
        .services.nginx.volumes[] | select(.target == "/etc/nginx/tls") | .type == "volume" and .source == "tls"'
    run_checks
else
    fail "own certificate: Compose accepts the files"
fi

if merged=$(merge compose.yaml:compose.sqlite.yaml:compose.selfsigned.yaml APP_PORT=8443 SELF_SIGNED_HOST=192.0.2.9); then
    check "own certificate: the port and the address arrive" '
        .services.nginx | .ports[0].published == "8443" and .environment.SELF_SIGNED_HOST == "192.0.2.9"'
    run_checks
else
    fail "own certificate: Compose accepts the settings"
fi

if merged=$(merge compose.yaml:compose.sqlite.yaml:compose.https.yaml "${domain[@]}"); then
    check "own domain: nginx has http and https, and nothing else runs in front" '
        ([.services.nginx.ports[] | "\(.published):\(.target)/\(.protocol)"] | sort) == ["443:443/tcp", "80:80/tcp"]
        and (.services | has("https") | not)'
    check "own domain: nginx is set to get the certificate of the domain from the default authority" '
        .services.nginx.environment | .ACME_DOMAIN == "tree.example.org" and .ACME_DIRECTORY == ""'
    check "own domain: the certificates stay in a volume, nginx comes back after a reboot" '
        .services.nginx | .restart == "unless-stopped"
        and (.volumes[] | select(.target == "/var/lib/nginx-acme") | .type == "volume" and .source == "acme")'
    check "own domain: nginx enforces https and trusts no further network" '
        .services.nginx.environment | .ENFORCE_HTTPS == "TRUE" and .NGINX_TRUSTED_PROXIES == ""'
    check "own domain: links in mails use the domain" \
        '.services.phpfpm.environment.WEBTREES_BASE_URL == "https://tree.example.org"'
    run_checks
else
    fail "own domain: Compose accepts the files"
fi

if merged=$(merge compose.yaml:compose.sqlite.yaml:compose.https.yaml "${domain[@]}" ENFORCE_HTTPS=FALSE \
    ACME_DIRECTORY=https://example.org/dir); then
    check "own domain: .env cannot switch https off" '.services.nginx.environment.ENFORCE_HTTPS == "TRUE"'
    check "own domain: another authority in .env arrives" \
        '.services.nginx.environment.ACME_DIRECTORY == "https://example.org/dir"'
    run_checks
else
    fail "own domain: Compose accepts the lines of .env"
fi

if merged=$(merge compose.yaml:compose.sqlite.yaml:compose.publish.yaml APP_PORT=8080 \
    WEBTREES_IMAGE=example.invalid/webtrees WEBTREES_TAG=made-up WEBTREES_TABLE_PREFIX=own_ \
    WT_SMTP_HOST=mail.example.org LOCAL_USER_ID=1026 LOCAL_GROUP_ID=100); then
    check "settings: the port arrives" '.services.nginx.ports[0].published == "8080"'
    check "settings: the image arrives" '.services.phpfpm.image == "example.invalid/webtrees:made-up"'
    check "settings: prefix, mail server and ids arrive" '
        .services.phpfpm.environment | .WEBTREES_TABLE_PREFIX == "own_" and .WT_SMTP_HOST == "mail.example.org"
            and .LOCAL_USER_ID == "1026" and .LOCAL_GROUP_ID == "100"'
    run_checks
else
    fail "settings: Compose accepts the files"
fi

if merged=$(merge compose.yaml:compose.sqlite.yaml:compose.traefik.yaml "${domain[@]}" TRAEFIK_NETWORK=proxy \
    TRAEFIK_CERTRESOLVER=made-up); then
    check "Traefik: the router takes the resolver for certificates" '
        .services.nginx.labels["traefik.http.routers.webtrees.tls.certresolver"] == "made-up"'
    check "Traefik: https is enforced" '.services.nginx.environment.ENFORCE_HTTPS == "TRUE"'
    # shellcheck disable=SC2016  # the backticks belong to the rule of Traefik
    check "Traefik: the router uses the domain and TLS" '
        .services.nginx.labels | .["traefik.http.routers.webtrees.rule"] == "Host(`tree.example.org`)"
        and .["traefik.http.routers.webtrees.entrypoints"] == "websecure"
        and .["traefik.http.routers.webtrees.tls"] == "true"
        and .["traefik.docker.network"] == "proxy"'
    check "Traefik: nginx trusts the networks that Docker gives" \
        '.services.nginx.environment.NGINX_TRUSTED_PROXIES == "192.168.0.0/16"'
    check "Traefik: links in mails use the domain" '
        .services.phpfpm.environment.WEBTREES_BASE_URL == "https://tree.example.org"'
    check "Traefik: nginx joins its network, no port is open" '
        .networks.traefik.name == "proxy" and .networks.traefik.external
        and (.services.nginx.networks | has("traefik")) and (.services.nginx | has("ports") | not)'
    run_checks
else
    fail "Traefik: Compose accepts another network"
fi

if merged=$(merge compose.yaml:compose.mariadb.yaml:compose.publish.yaml:compose.media.yaml "${database[@]}" \
    WEBTREES_MEDIA_DIR=/srv/pictures WEBTREES_DATA_DIR=/srv/data WEBTREES_MODULES_DIR=/srv/modules \
    WEBTREES_DATABASE_DIR=/srv/database); then
    oldest_accepts "own folders" compose.yaml:compose.mariadb.yaml:compose.publish.yaml:compose.media.yaml
    check "own folders replace the defaults" '
        [.services[].volumes[] | select(.type == "bind") | .source] | sort
        == ["/srv/data", "/srv/database", "/srv/modules", "/srv/pictures"]'
    check "a missing folder for pictures is an error" '
        .services.phpfpm.volumes[] | select(.target == "/var/www/data/media") | .bind.create_host_path == false'
    run_checks
else
    fail "own folders: Compose accepts the files"
fi

# refused <name> <text of the message> <chain> [<name>=<value> ...]
refused() {
    local name=$1 text=$2 output
    shift 2
    if output=$(merge "$@" 2>&1); then
        fail "$name"
    elif [[ "$output" == *"$text"* ]]; then
        pass "$name"
    else
        fail "$name, message: $output"
    fi
}

refused "own HTTPS without a domain is refused" "Set DOMAIN in .env" \
    compose.yaml:compose.sqlite.yaml:compose.https.yaml
refused "MariaDB without a password is refused" "Set MARIADB_PASSWORD in .env" \
    compose.yaml:compose.mariadb.yaml MARIADB_ROOT_PASSWORD=made-up
refused "MariaDB without a root password is refused" "Set MARIADB_ROOT_PASSWORD in .env" \
    compose.yaml:compose.mariadb.yaml MARIADB_PASSWORD=made-up
refused "an external database without a host is refused" "Set MARIADB_HOST in .env" \
    compose.yaml:compose.external-db.yaml MARIADB_PASSWORD=made-up
refused "an external database without a password is refused" "Set MARIADB_PASSWORD in .env" \
    compose.yaml:compose.external-db.yaml MARIADB_HOST=192.0.2.7

# A .env can name external last, and development last as well.
development=(PHP_VERSION=8.5 WEBTREES_VERSION=2.2.7 WEBTREES_NGINX_VERSION=1.30-r1
    DOCKER_SERVER=example.invalid/ns DEV_DOMAIN=tree.example.org
    MARIADB_USER=webtrees MARIADB_DATABASE=webtrees "${database[@]}")
for chain in \
    compose.yaml:compose.mariadb.yaml:compose.pma.yaml:compose.development.yaml:compose.publish.yaml \
    compose.yaml:compose.mariadb.yaml:compose.pma.yaml:compose.development.yaml:compose.traefik.yaml \
    compose.yaml:compose.mariadb.yaml:compose.pma.yaml:compose.development.yaml:compose.selfsigned.yaml \
    compose.yaml:compose.pma.yaml:compose.development.yaml:compose.publish.yaml:compose.external.yaml \
    compose.yaml:compose.pma.yaml:compose.development.yaml:compose.traefik.yaml:compose.external.yaml \
    compose.yaml:compose.pma.yaml:compose.traefik.yaml:compose.external.yaml:compose.publish.yaml:compose.development.yaml; do
    host=""
    [[ "$chain" != *compose.external.yaml* ]] || host=database.example.org
    if ! merged=$(merge "$chain" "${development[@]}" MARIADB_HOST="$host"); then
        fail "development: Compose accepts $chain"
        continue
    fi
    pass "development: Compose accepts $chain"
    check "development: the code is the folder app of the checkout" '
        [.services.phpfpm, .services.nginx | .volumes[] | select(.target == "/var/www/html") | .source] == ["app", "app"]'
    check "development: phpMyAdmin listens on this computer only" '.services.pma.ports[0].host_ip == "127.0.0.1"'
    check "development: no test browser without its profile" '.services | has("browser") | not'
    check "development: without settings no SSH key and no Git setting is mounted" '
        [.services.buildbox.volumes[] | select(.target == "/root/.ssh" or .target == "/root/.gitconfig") | .source]
        == ["/dev/null", "/dev/null"]'
    check "development: the code of the image stays out" '.services.phpfpm.environment.WEBTREES_AUTO_SEED == "false"'
    check "development: no folder data or modules appears in the checkout" '
        [.services.phpfpm.volumes[] | select(.target == "/var/www/data" or .target == "/var/www/modules") | .type]
        == ["tmpfs", "tmpfs"]'
    check "development: php-fpm and nginx see the pictures" '
        [.services.phpfpm, .services.nginx | .volumes[] | select(.target == "/var/www/html/data/media") | .source]
        == ["media", "media"]'
    check "development: webtrees stores the pictures in the media folder" '
        [.services.phpfpm.volumes[] | select(.target == "/var/www/html/vendor/fisharebest/webtrees/data/media") | .source]
        == ["media"]'
    check "development: the images are the ones that make build creates" '
        .services.phpfpm.image == "example.invalid/ns/webtrees-php:8.5"
        and .services.nginx.image == "example.invalid/ns/webtrees-nginx:1.30-r1"'
    if [[ -n "$host" ]]; then
        check "development: every service that needs it is in the network of the database" '
            .networks.database.name == "database.example.org" and .networks.database.external
            and ([.services.phpfpm, .services.pma, .services.buildbox, .services["buildbox-root"]
                | .networks | has("database")] | all)'
        check "development: the health check asks the external server" \
            '.services.phpfpm.healthcheck.test[1] | contains("new PDO(")'
        check "development: no database of its own with an external one" '.services | has("db") | not'
    fi
    if [[ "$chain" == *compose.traefik.yaml* ]]; then
        # shellcheck disable=SC2016  # the backticks belong to the rule of Traefik
        check "development: phpMyAdmin is reachable through Traefik" '
            .networks.traefik.external and (.services.pma.networks | has("traefik"))
            and ([.services.pma.labels[]] | contains(["Host(`pma-tree.example.org`)"]))'
    fi
    run_checks
done

if merged=$(merge compose.yaml:compose.mariadb.yaml:compose.pma.yaml:compose.development.yaml:compose.publish.yaml \
    "${development[@]}" COMPOSE_PROFILES=browser); then
    check "test browser: it listens on this computer only and stays stopped after a reboot" '
        .services.browser | .ports[0].host_ip == "127.0.0.1" and (has("restart") | not)'
    run_checks
else
    fail "test browser: Compose accepts the profile"
fi

exit "$failed"
