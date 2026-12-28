#!/usr/bin/env bash
#
# Stops `make install` when Docker has containers or volumes of the project name
# that belong to another folder, because Compose would take them over.
#
# Usage, in the folder of the setup:
#   ./scripts/dev/check-project.sh

set -o errexit -o nounset -o pipefail

physical=$(pwd -P)

# The name as Docker Compose reads it: the one of the environment, else the one of
# .env. Make would keep quotes and a trailing comment.
definition=$(sed -n '/^setting() {$/,/^}$/p' "$(dirname "${BASH_SOURCE[0]}")/../../install")
eval "$definition"
name=${COMPOSE_PROJECT_NAME:-$(setting COMPOSE_PROJECT_NAME)}
name=${name:?the project name is missing}

refuse() {
    printf '%s\n' "Docker already has $1 with the project name $name that does not belong to this folder. Set another COMPOSE_PROJECT_NAME in .env." >&2
    exit 1
}

folders=$(docker ps --all --filter "label=com.docker.compose.project=$name" \
    --format '{{.Label "com.docker.compose.project.working_dir"}}')
while IFS= read -r folder; do
    [[ -z "$folder" || "$folder" == "$PWD" || "$folder" == "$physical" ]] || refuse "containers"
done <<<"$folders"

for volume in "${name}_app" "${name}_database"; do
    docker volume inspect "$volume" >/dev/null 2>&1 || continue
    device=$(docker volume inspect --format '{{index .Options "device"}}' "$volume")
    [[ "$device" == "$PWD"/* || "$device" == "$physical"/* ]] || refuse "the volume $volume"
done
