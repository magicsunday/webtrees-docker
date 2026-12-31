#!/usr/bin/env bash
#
# Stops `make install` when Docker has containers or volumes of the project name
# that belong to another folder, because Compose would take them over.
#
# Usage, in the folder of the setup:
#   ./scripts/dev/check-project.sh

set -o errexit -o nounset -o pipefail

physical=$(pwd -P)

# The name and the media folder as Compose resolves them from the environment, .env
# and the compose files. The output holds passwords, so it is never printed.
config=$(docker compose config)
media=$(sed -n '/^volumes:$/,$p' <<<"$config" | sed -n '/^  media:$/,/^  [^ ]/s/^      device: //p')
# Compose puts a folder that YAML would read otherwise into single quotes and
# writes a dollar sign twice.
quote="'" dollar='$'
if [[ "$media" == "$quote"*"$quote" ]]; then
    media=${media:1:${#media}-2}
    media=${media//"$quote$quote"/$quote}
fi
media=${media//"$dollar$dollar"/$dollar}
name=$(sed -n 's/^name: //p' <<<"$config")
name=${name:?the project name is missing}
# Compose quotes a name that YAML would read as a number or a boolean.
name=${name//\"/}

# refuse <what> [<further remedy>]
refuse() {
    printf '%s\n' "Docker already has $1 with the project name $name that does not belong to this folder. Set another COMPOSE_PROJECT_NAME in .env.${2:+ $2}" >&2
    exit 1
}

folders=$(docker ps --all --filter "label=com.docker.compose.project=$name" \
    --format '{{.Label "com.docker.compose.project.working_dir"}}')
while IFS= read -r folder; do
    [[ -z "$folder" || "$folder" == "$PWD" || "$folder" == "$physical" ]] || refuse "containers"
done <<<"$folders"

for volume in "${name}_app" "${name}_database" "${name}_media"; do
    docker volume inspect "$volume" >/dev/null 2>&1 || continue
    device=$(docker volume inspect --format '{{index .Options "device"}}' "$volume")
    [[ "$device" != "$PWD"/* && "$device" != "$physical"/* ]] || continue
    [[ "$volume" == "${name}_media" ]] || refuse "the volume $volume"
    # The pictures can lie outside of the folder, in the one that MEDIA_DIR names.
    [[ "$device" == "$media" ]] && continue
    # Only the volume of a folder keeps the pictures when it is removed.
    [[ "$device" == /* ]] || refuse "the volume $volume"
    refuse "the volume $volume" "If you changed MEDIA_DIR, run \`make down\` and then \`docker volume rm $volume\`, which keeps the pictures."
done
