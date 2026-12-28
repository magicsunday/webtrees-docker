#!/usr/bin/env bash
#
# Stops `make install` when Docker has containers or volumes of the project name
# that belong to another folder, because Compose would take them over.
#
# Usage:
#   ./scripts/dev/check-project.sh <project name>

set -o errexit -o nounset -o pipefail

name=${1:?the project name is missing}
physical=$(pwd -P)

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
