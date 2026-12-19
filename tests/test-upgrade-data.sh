#!/usr/bin/env bash
# Opt-in data-preservation check for a trusted webtrees upgrade launcher.
# Run on a dedicated, disposable Docker daemon, not a live/production daemon.
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: WT_UPGRADE_TEST=1 WT_UPGRADE_TEST_CONTEXT=<disposable-context> \
  tests/test-upgrade-data.sh refusal|preserve LAUNCHER [TARGET_PHP_IMAGE]

Use a trusted launcher that does not publish ports, use external resources
or fetch a remote installer. In preserve mode it receives the explicit
WT_UPGRADE_TARGET_IMAGE to test; a no-op cannot pass. This checks config,
app data, media and SQL in two synthetic webtrees 2.2.6 installations.
HELP
}
if [[ "${1:-}" == --help ]]; then usage; exit 0; fi
if [[ "${WT_UPGRADE_TEST:-}" != 1 || -z "${WT_UPGRADE_TEST_CONTEXT:-}" \
    || "$WT_UPGRADE_TEST_CONTEXT" == default ]]; then
    echo 'Refusing to run without WT_UPGRADE_TEST=1 and an explicit, non-default disposable Docker context.' >&2
    exit 2
fi
mode=${1:-}
launcher=${2:-}
target_image=${3:-}
source_image=ghcr.io/magicsunday/webtrees-php:2.2.6-php8.5
case "$mode" in
    refusal) [[ $# -eq 2 ]] || { usage >&2; exit 2; } ;;
    preserve)
        if [[ $# -ne 3 || -z "$target_image" || "$target_image" == "$source_image" ]]; then
            echo 'Preservation mode needs a target PHP image different from the source image.' >&2
            exit 2
        fi
        ;;
    *) usage >&2; exit 2 ;;
esac
[[ -f "$launcher" && -r "$launcher" ]] || { echo "Launcher is not readable: $launcher" >&2; exit 2; }
launcher="$(cd "$(dirname "$launcher")" && pwd -P)/$(basename "$launcher")"

# Inherited overrides must not redirect either the fixture or launcher.
unset DOCKER_HOST
export DOCKER_CONTEXT="$WT_UPGRADE_TEST_CONTEXT"
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PATH_SEPARATOR COMPOSE_PROFILES
unset COMPOSE_ENV_FILES COMPOSE_DISABLE_ENV_FILE
unset WT_UPGRADE_TARGET_IMAGE
if [[ "$mode" == preserve ]]; then
    export WT_UPGRADE_TARGET_IMAGE="$target_image"
fi
docker context inspect "$DOCKER_CONTEXT" >/dev/null
docker compose version >/dev/null
docker info >/dev/null

run_case() (
    local engine=$1 work project stack pristine before after old_id new_id log
    work=$(mktemp -d)
    project="wt300-$(basename "$work" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')-$engine"
    stack="$work/$project-checkout"
    pristine="$work/fixture.yaml"

    # shellcheck disable=SC2329  # invoked by the EXIT trap in this subshell
    cleanup() {
        local rc=$?
        trap - EXIT
        # A candidate can rewrite compose.yaml. Clean only the original
        # generated project and volumes, never any candidate volume names.
        if [[ -f "$pristine" ]] && ! docker compose --project-name "$project" \
            --project-directory "$stack" --env-file "$work/cleanup.env" \
            --file "$pristine" down --volumes --remove-orphans; then
            echo "Could not clean test project $project" >&2
            rc=1
        fi
        rm -rf -- "$work"
        exit "$rc"
    }
    trap cleanup EXIT
    mkdir "$stack"
    : > "$work/cleanup.env"
    cd "$stack"
    export COMPOSE_PROJECT_NAME="$project"
    printf 'COMPOSE_PROJECT_NAME=%s\n' "$project" > .env

    printf 'services:\n  phpfpm:\n    image: %s\n' "$source_image" > compose.yaml
    cat >> compose.yaml <<'YAML'
    environment:
      WEBTREES_AUTO_SEED: "true"
      WEBTREES_VERSION: "2.2.6"
      ENVIRONMENT: production
      WT_ADMIN_USER: fixture
      WT_ADMIN_EMAIL: fixture@example.invalid
      WT_ADMIN_PASSWORD: fixture-test-only
      PHP_MAX_EXECUTION_TIME: "30"
      PHP_MAX_INPUT_VARS: "1000"
      PHP_MEMORY_LIMIT: "128M"
YAML
    if [[ "$engine" == sqlite ]]; then
        printf '      SQLITE_DBNAME: webtrees\n' >> compose.yaml
    else
        cat >> compose.yaml <<'YAML'
      MARIADB_HOST: db
      MARIADB_PORT: "3306"
      MARIADB_DATABASE: webtrees
      MARIADB_USER: fixture
      MARIADB_PASSWORD: fixture-test-only
    depends_on:
      db:
        condition: service_healthy
YAML
    fi
    cat >> compose.yaml <<'YAML'
    volumes:
      - app:/var/www/html
      - media:/var/www/html/data/media
    healthcheck:
      test: ["CMD-SHELL", "pgrep php-fpm >/dev/null"]
      interval: 3s
      timeout: 3s
      retries: 12
      start_period: 60s
YAML
    if [[ "$engine" == mariadb ]]; then
        cat >> compose.yaml <<'YAML'
  db:
    image: mariadb:11.8
    environment:
      MARIADB_ROOT_PASSWORD: fixture-root-test-only
      MARIADB_DATABASE: webtrees
      MARIADB_USER: fixture
      MARIADB_PASSWORD: fixture-test-only
    volumes:
      - database:/var/lib/mysql
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 3s
      timeout: 3s
      retries: 15
YAML
    fi
    printf 'volumes:\n  app:\n  media:\n' >> compose.yaml
    if [[ "$engine" == mariadb ]]; then printf '  database:\n' >> compose.yaml; fi
    cp compose.yaml "$pristine"

    # Keep an older launcher from fetching or running the real installer.
    printf '#!/usr/bin/env bash\nexit 97\n' > "$work/installer-disabled"
    export INSTALLER_REMOTE="file://$work/installer-disabled"

    compose() {
        docker compose --project-name "$project" "$@"
    }
    sql() {
        if [[ "$engine" == sqlite ]]; then
            # shellcheck disable=SC2016  # this is PHP source, not a shell expansion
            compose exec -T phpfpm php -r '
                $path = "/var/www/html/data/webtrees.sqlite";
                if (!is_file($path)) { exit(1); }
                $db = new PDO("sqlite:" . $path);
                if ($argv[1] === "read") {
                    echo $db->query($argv[2])->fetchColumn(), PHP_EOL;
                } else {
                    $db->exec($argv[2]);
                }
            ' -- "$1" "$2"
        else
            compose exec -T db mariadb --batch --skip-column-names \
                --user=fixture --password=fixture-test-only webtrees -e "$2"
        fi
    }
    snapshot() {
        local files row
        files=$(compose exec -T phpfpm sh -ec '
            cd /var/www/html/data
            test -s config.ini.php
            sha256sum config.ini.php upgrade-fixture-state media/upgrade-fixture-media
        ') || return 1
        row=$(sql read 'SELECT fixture_value FROM upgrade_fixture WHERE id = 1') || return 1
        [[ "$row" == kept ]] || { echo "Unexpected fixture SQL row: $row" >&2; return 1; }
        printf '%s\n%s\n' "$files" "$row"
    }
    if ! compose up -d --wait --wait-timeout 120; then
        compose logs --tail=80 >&2
        exit 1
    fi
    compose exec -T phpfpm sh -ec '
        cd /var/www/html/data
        printf "%s\n" keep-app > upgrade-fixture-state
        printf "%s\n" keep-media > media/upgrade-fixture-media
    '
    sql write 'CREATE TABLE upgrade_fixture (id INT PRIMARY KEY, fixture_value VARCHAR(20))'
    sql write "INSERT INTO upgrade_fixture VALUES (1, 'kept')"
    old_id=$(compose ps -q phpfpm)
    [[ -n "$old_id" ]]
    before=$(snapshot)
    log="$work/launcher.log"

    if [[ "$mode" == refusal ]]; then
        if bash "$launcher" >"$log" 2>&1 || ! grep -Fq 'Upgrades are temporarily disabled.' "$log"; then
            cat "$log" >&2
            echo "$engine: expected the documented safety refusal" >&2
            exit 1
        fi
        new_id=$(compose ps -q phpfpm)
        [[ "$new_id" == "$old_id" ]] || { echo "$engine: launcher changed or stopped the PHP container" >&2; exit 1; }
    else
        if ! bash "$launcher" >"$log" 2>&1; then
            cat "$log" >&2
            exit 1
        fi
        new_id=$(compose ps -q phpfpm)
        if [[ -z "$new_id" || "$new_id" == "$old_id" \
            || "$(docker inspect --format '{{.Config.Image}}' "$new_id")" != "$target_image" ]]; then
            echo "$engine: launcher did not start a new container with the expected target $target_image" >&2
            exit 1
        fi
    fi
    after=$(snapshot)
    [[ "$before" == "$after" ]] || { echo "$engine: app/config/media or fixture SQL changed" >&2; exit 1; }
    printf '%s %s: config, app data, media and SQL preserved\n' "$engine" "$mode"
)

run_case sqlite
run_case mariadb
