#!/usr/bin/env bash
# Validate the documented Compose chains without creating containers.
set -o errexit -o nounset -o pipefail

root=${1:?expected repository root}
cd "$root"
if ! docker compose version >/dev/null 2>&1; then
    echo "::error::Docker Compose v2 is required to validate the documented Compose chains" >&2
    exit 1
fi

# The development service has an explicit env_file: .env. Keep its
# sample in an isolated project, never alongside a user's real .env.
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cp compose*.yaml .env.dist "$fixture/"
cp "$fixture/.env.dist" "$fixture/.env"
cd "$fixture"

check_chain() {
    local chain=$1 file host=""
    local -a files compose_args=()

    if [[ ! "$chain" =~ ^[^:[:space:]]+(:[^:[:space:]]+)*$ ]]; then
        echo "::error::Invalid documented COMPOSE_FILE chain: $chain" >&2
        return 1
    fi

    IFS=: read -r -a files <<< "$chain"
    for file in "${files[@]}"; do
        compose_args+=(--file "$file")
        if [[ "$file" == compose.external.yaml ]]; then
            host=webtrees-config-test-db
        fi
    done

    # These fixture values make the examples complete without a live DB,
    # actual Traefik domain, local .env, or currently selected project.
    if ! DEV_DOMAIN=webtrees.example.invalid MARIADB_HOST="$host" \
        LOCAL_USER_ID=1000 LOCAL_USER_NAME=developer \
        docker compose --env-file .env.dist --project-name webtrees-config-test \
            "${compose_args[@]}" config -q; then
        echo "::error::Invalid documented COMPOSE_FILE chain: $chain" >&2
        return 1
    fi
}

count=0
while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:blank:]]*#[[:blank:]]*COMPOSE_FILE=(.*)$ ]]; then
        chain=${BASH_REMATCH[1]}
        check_chain "$chain"
        count=$((count + 1))

        if [[ ":$chain:" == *:compose.development.yaml:* \
            && ":$chain:" != *:compose.external.yaml:* ]]; then
            check_chain "$chain:compose.external.yaml"
        fi
    fi
done < .env.dist

if [[ "$count" -eq 0 ]]; then
    echo "::error::No documented COMPOSE_FILE chains found in .env.dist" >&2
    exit 1
fi
printf 'Validated %s documented Compose chains and their external DB variants\n' "$count"
