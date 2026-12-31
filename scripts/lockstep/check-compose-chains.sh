#!/usr/bin/env bash
# Asserts that Docker Compose accepts every COMPOSE_FILE chain that .env.dist
# documents. Invoked by `make ci-compose-chains-lockstep`.
#
# Each commented `#COMPOSE_FILE=` line is one chain. An `Add :<overlay>` note
# above it documents a variant of that chain, which is checked as well.

# shellcheck source=scripts/lib/lockstep.sh
source "$(dirname "$0")/../lib/lockstep.sh"
lockstep_init "$@"

# Settings of the caller, for example a profile or an env file, would decide
# what Compose accepts.
unset "${!COMPOSE_@}"

# Compose reads the .env next to the compose files, so the check runs on
# copies and never sees the .env of the checkout. .env.dist leaves the passwords
# empty, which the files refuse, so the check supplies them.
project=$(mktemp -d)
trap 'rm -rf -- "$project"' EXIT
cp compose*.yaml "$project/"
cp .env.dist "$project/.env"

check_chain() {
    local chain=$1 database_host=""

    # Only the external overlay may need a database host.
    if [[ ":$chain:" == *:compose.external.yaml:* ]]; then
        database_host=external-db
    fi

    if ! (cd "$project" \
        && COMPOSE_FILE="$chain" MARIADB_HOST="$database_host" \
            MARIADB_PASSWORD=made-up MARIADB_ROOT_PASSWORD=made-up \
            docker compose config -q); then
        echo "::error::Docker Compose rejects the chain documented in .env.dist: $chain" >&2
        exit 1
    fi
}

chains=0
overlays=()
while IFS= read -r line; do
    if [[ "$line" =~ Add\ :(compose\.[^[:space:]]+\.yaml) ]]; then
        overlays+=("${BASH_REMATCH[1]}")
    elif [[ "$line" =~ ^#[[:blank:]]*COMPOSE_FILE=(.+)$ ]]; then
        chain=${BASH_REMATCH[1]}
        check_chain "$chain"
        for overlay in "${overlays[@]}"; do
            check_chain "$chain:$overlay"
        done
        chains=$((chains + 1))
        overlays=()
    fi
done <.env.dist

if [ "$chains" -eq 0 ]; then
    echo "::error::.env.dist documents no COMPOSE_FILE chain" >&2
    exit 1
fi
