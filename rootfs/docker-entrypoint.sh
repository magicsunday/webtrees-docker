#!/usr/bin/env bash

# Docker entrypoint script for Webtrees
# This script configures the PHP environment and other settings before starting the main process

# Google Shell Style Guide baseline
set -o errexit -o nounset -o pipefail

IFS=$'\n\t'

# Logging utilities
log_success() {
    printf "\033[0;32m ✔\033[0m %s\n" "$1"
}

log_error() {
    printf "\033[0;31m ✘\033[0m %s\n" "$1" >&2
}

log_warn() {
    printf "\033[0;33m ⚠\033[0m %s\n" "$1" >&2
}

# Check if a file exists and is writable
check_file_is_writable() {
    local file="$1"
    if [[ ! -w "$file" ]]; then
        return 1
    fi
    return 0
}

# Validate that a value matches an expected pattern
validate_php_value() {
    local name="$1"
    local value="$2"
    local pattern="$3"

    if [[ ! "$value" =~ $pattern ]]; then
        log_error "Invalid $name value: '$value'"
        return 1
    fi
    return 0
}

# Configure PHP settings based on environment variables
setup_php() {
    local php_config_file="$PHP_INI_DIR/conf.d/webtrees-php.ini"

    log_success "Setting up PHP configuration"

    # Use the default PHP configuration depending on selected environment
    cp "$PHP_INI_DIR/php.ini-${ENVIRONMENT}" "$PHP_INI_DIR/php.ini" || {
        log_error "Failed to copy PHP configuration file"
        return 1
    }

    # Setup max_execution_time
    if [ -z "${PHP_MAX_EXECUTION_TIME:-}" ]; then
        PHP_MAX_EXECUTION_TIME=30
    fi

    # Setup max_input_vars
    if [ -z "${PHP_MAX_INPUT_VARS:-}" ]; then
        PHP_MAX_INPUT_VARS=1000
    fi

    # Setup memory_limit
    if [ -z "${PHP_MEMORY_LIMIT:-}" ]; then
        PHP_MEMORY_LIMIT=128M
    fi

    # Validate PHP settings before applying
    validate_php_value "PHP_MAX_EXECUTION_TIME" "$PHP_MAX_EXECUTION_TIME" '^[0-9]+$' || return 1
    validate_php_value "PHP_MAX_INPUT_VARS" "$PHP_MAX_INPUT_VARS" '^[0-9]+$' || return 1
    validate_php_value "PHP_MEMORY_LIMIT" "$PHP_MEMORY_LIMIT" '^[0-9]+[KMGkmg]?$' || return 1

    if [ -n "${PHP_POST_MAX_SIZE:-}" ]; then
        validate_php_value "PHP_POST_MAX_SIZE" "$PHP_POST_MAX_SIZE" '^[0-9]+[KMGkmg]?$' || return 1
    fi

    if [ -n "${PHP_UPLOAD_MAX_FILESIZE:-}" ]; then
        validate_php_value "PHP_UPLOAD_MAX_FILESIZE" "$PHP_UPLOAD_MAX_FILESIZE" '^[0-9]+[KMGkmg]?$' || return 1
    fi

    # Apply PHP settings
    sed -i "/^max_execution_time =/s/=.*/= $PHP_MAX_EXECUTION_TIME/" "$php_config_file" || {
        log_error "Failed to set max_execution_time"
        return 1
    }

    sed -i "/^max_input_vars =/s/=.*/= $PHP_MAX_INPUT_VARS/" "$php_config_file" || {
        log_error "Failed to set max_input_vars"
        return 1
    }

    sed -i "/^memory_limit =/s/=.*/= $PHP_MEMORY_LIMIT/" "$php_config_file" || {
        log_error "Failed to set memory_limit"
        return 1
    }

    # Setup post_max_size if provided
    if [ -n "${PHP_POST_MAX_SIZE:-}" ]; then
        sed -i "/^post_max_size =/s/=.*/= $PHP_POST_MAX_SIZE/" "$php_config_file" || {
            log_error "Failed to set post_max_size"
            return 1
        }
    fi

    # Setup upload_max_filesize if provided
    if [ -n "${PHP_UPLOAD_MAX_FILESIZE:-}" ]; then
        sed -i "/^upload_max_filesize =/s/=.*/= $PHP_UPLOAD_MAX_FILESIZE/" "$php_config_file" || {
            log_error "Failed to set upload_max_filesize"
            return 1
        }
    fi

    return 0
}

# The markers live in a volume that www-data can change, so a link there would
# redirect a read or a write. This stops a link that exists at the check.
# write_marker never writes through one that appears later.
# refuse_linked_marker <marker> <what a start does after the link is removed>
refuse_linked_marker() {
    [[ -L "$1" ]] || return 0
    log_error "Marker $1 is a symlink. $2"
    return 1
}

# Publishes a marker by renaming a new file onto it, which replaces a link at the
# marker path. A directory there, linked or not, fails the rename.
# www-data may be able to swap the new file at any time, so nothing opens or
# changes it by name after the write. noclobber refuses a regular file, a link to
# one and a dangling link at that name, but not a FIFO or a device. The random name
# covers those, so no command may get it as an argument before the file exists.
write_marker() (
    set -o noclobber
    staged="$1.$SRANDOM$SRANDOM$SRANDOM"
    if ! printf '%s\n' "$2" > "$staged" || ! mv -fT "$staged" "$1"; then
        rm -f "$staged"
        exit 1
    fi
)

# Copies the bundled defaults that the data directory lacks. Entry by entry,
# because BusyBox `cp -n` does not merge into an existing directory. An owner
# as third argument gets the new entries only.
seed_missing_data() {
    local source_dir="$1" target_dir="$2" owner="${3:-}" default target staging
    mkdir -p "$target_dir" || return 1
    for default in "$source_dir"/* "$source_dir"/.[!.]*; do
        [[ -e "$default" ]] || continue
        target="$target_dir/${default##*/}"
        [[ -e "$target" || -L "$target" ]] && continue
        # A default is copied to a new directory first, so a failed or killed
        # copy never leaves a partial file under the final name.
        staging=$(mktemp -d "$target_dir/.webtrees-seed-staging.XXXXXX") || return 1
        if ! { cp -a "$default" "$staging/" \
            && { [[ -z "$owner" ]] || chown -R "$owner" "$staging"; } \
            && mv "$staging/${default##*/}" "$target"; }; then
            rm -rf "$staging"
            return 1
        fi
        rmdir "$staging" || return 1
    done
}

# Returns whether the volumes keep data/ apart from the code.
uses_separate_data() {
    [[ "${WEBTREES_AUTO_SEED:-false}" == "true" ]] && mountpoint -q /var/www/data
}

# Puts the code of the image in place. Opt-in via WEBTREES_AUTO_SEED=true, which
# compose.development.yaml turns off, so ./app on the host is never touched.
#
# With /var/www/data as a mount of its own the code belongs to the image and
# follows it. Otherwise the volume holds code and data together and is only
# seeded once.
setup_webtrees_code() {
    if uses_separate_data; then
        replace_webtrees_code
    else
        setup_webtrees_dist
    fi
}

# Replaces <www>/html by the code of the image when its id differs, and links
# data/ and the modules directory to the mounts next to it. The id file says
# "replacing" during the work, so a start after a break repeats all of it.
replace_webtrees_code() {
    local www_dir="${1:-/var/www}" dist_dir="${2:-/opt/webtrees-dist}"
    local code_dir="$www_dir/html" id_file="$www_dir/html/.webtrees-code-id"
    local bundled_id installed_id="" mounted entry
    local modules_link="$code_dir/vendor/fisharebest/webtrees/modules_v4"

    if ! bundled_id=$(cat "$dist_dir/code-id" 2>/dev/null) || [[ -z "$bundled_id" ]]; then
        log_error "The image holds no webtrees code with an id"
        return 1
    fi

    if ! mountpoint -q "$www_dir/modules"; then
        log_error "$www_dir/data is a mount but $www_dir/modules is not. Mount both, otherwise your modules get lost with the container."
        return 1
    fi

    mounted=$(awk -v prefix="$code_dir/" 'index($5, prefix) == 1 { print $5 }' /proc/self/mountinfo) || return 1
    if [[ -n "$mounted" ]]; then
        log_error "The code directory is replaced with each image, so nothing may be mounted in it: $mounted"
        return 1
    fi

    refuse_linked_marker "$id_file" \
        "It holds the id of the code. Remove the link and use an empty code volume, because without the id the next start refuses the files there." || return 1

    if [[ -f "$id_file" ]]; then
        installed_id=$(cat "$id_file") || return 1
    # A first start that was killed can leave a new id file under its random name.
    elif [[ -n "$(find "$code_dir" -mindepth 1 -maxdepth 1 ! \( -type f -name '.webtrees-code-id.[0-9]*' \) 2>/dev/null)" ]]; then
        log_error "$code_dir holds files that this image did not put there, for example an older installation with its data. Nothing was changed. Use an empty volume for the code."
        return 1
    fi

    if [[ "$installed_id" != "$bundled_id" ]]; then
        log_success "Installing the webtrees code of the image"
        # A new volume takes the open rights of the directory in the PHP image.
        if ! { mkdir -p "$code_dir" \
            && chown root:root "$code_dir" \
            && chmod 0755 "$code_dir" \
            && write_marker "$id_file" replacing \
            && find "$code_dir" -mindepth 1 -maxdepth 1 ! -path "$id_file" -exec rm -rf {} + \
            && ln -s "$www_dir/data" "$code_dir/data"; }; then
            log_error "Failed to clear $code_dir"
            return 1
        fi

        for entry in "$dist_dir"/html/*; do
            [[ "${entry##*/}" != data ]] || continue
            cp -a "$entry" "$code_dir/" || {
                log_error "Failed to copy $entry to $code_dir. Check the free space. The next start tries again."
                return 1
            }
        done

        if ! { rm -rf "$modules_link" \
            && ln -s "$www_dir/modules" "$modules_link" \
            && write_marker "$id_file" "$bundled_id"; }; then
            log_error "Failed to finish the code in $code_dir. The next start tries again."
            return 1
        fi
    fi

    prepare_mounts "$www_dir" "$dist_dir"
}

# Runs a shell command as the user of php-fpm. The further arguments are its
# $1, $2 and so on.
as_www_data() {
    su -s /bin/sh -c "$1" www-data sh "${@:2}"
}

# Gives www-data the mounts that nobody owns yet, and adds the default files.
# An owner that somebody has set is kept, because it is the one of a user on
# the host, who would lose the access to the own files.
prepare_mounts() {
    local www_dir="$1" dist_dir="$2" owner entries
    owner="$(id -u www-data):$(id -g www-data)" || return 1

    if [[ "$(stat -c %u "$www_dir/data")" == 0 ]]; then
        chown "$owner" "$www_dir/data" || return 1
    fi
    # Docker creates the folder for pictures as root when only a folder below is a mount.
    if [[ -d "$www_dir/data/media" && ! -L "$www_dir/data/media" && "$(stat -c %u "$www_dir/data/media")" == 0 ]] \
        && ! awk -v folder="$www_dir/data/media" '$5 == folder { found = 1 } END { exit !found }' /proc/self/mountinfo; then
        chown "$owner" "$www_dir/data/media" 2>/dev/null || true
    fi

    # shellcheck disable=SC2016 # The inner shell expands the variable.
    if ! as_www_data 'test -w "$1" && test -x "$1"' "$www_dir/data"; then
        log_error "webtrees (user id ${owner%:*}) cannot write its data directory. Set LOCAL_USER_ID and LOCAL_GROUP_ID to the owner of the directory on the host, or run there: chown -R $owner <data directory>"
        return 1
    fi

    seed_missing_data "$dist_dir/html/data" "$www_dir/data" "$owner" || {
        log_error "Failed to add the default files to $www_dir/data"
        return 1
    }

    # shellcheck disable=SC2016 # The inner shell expands the variables.
    entries=$(as_www_data 'for entry in "$1"/*; do test -w "$entry" || echo "$entry"; done' "$www_dir/data")
    [[ -z "$entries" ]] \
        || log_warn "webtrees (user id ${owner%:*}) cannot write: ${entries//$'\n'/, }. If this is not intended, run on the host: chown -R $owner <data directory>"

    # A module directory only needs to be readable. The new one of a volume
    # still belongs to root.
    if [[ "$(stat -c %u "$www_dir/modules")" == 0 && -z "$(ls -A "$www_dir/modules")" ]]; then
        chown "$owner" "$www_dir/modules" 2>/dev/null || true
    fi
    # shellcheck disable=SC2016 # The inner shell expands the variable.
    as_www_data 'test -r "$1" && test -x "$1"' "$www_dir/modules" \
        || log_warn "webtrees (user id ${owner%:*}) cannot read $www_dir/modules, so your modules are missing. Run on the host: chmod -R a+rX <modules directory>"

    return 0
}

# Seed /var/www from the bundled webtrees release on first run.
#
# Opt-in via WEBTREES_AUTO_SEED=true (the base compose.yaml sets it; the dev
# overlay compose.development.yaml sets it to false so host bind-mounts of
# ./app are never touched).
#
# State machine, gated on the marker file /var/www/html/.webtrees-bundled-version
# and a sanity check that the bootstrap wrapper at /var/www/html/public/index.php
# exists. The marker MUST live inside the persistent volume so a container
# recreate doesn't trigger a re-seed against an already-populated volume:
#
#   marker absent + tree absent  → seed, then write marker
#   marker absent + tree present → refuse (pre-existing install, no version info)
#   marker present + matches     → verify tree intact, then skip
#   marker present + mismatch    → log warning (upgrade pending), skip
#   marker present + tree broken → fail fast (volume needs operator attention)
#   marker is a symlink          → fail fast, nothing is read or written
#
# Upgrades (WEBTREES_VERSION bump on the image) are NOT auto-applied: the
# function logs a warning and leaves the volume untouched so user data,
# installed modules and theme tweaks survive. The volume is never to be
# wiped to re-seed, because it also holds data/ with config.ini.php and,
# for a SQLite installation, the database (issue 300).
setup_webtrees_dist() {
    local app_dir="${1:-/var/www/html}"
    local dist_dir="${2:-/opt/webtrees-dist}"
    if [[ "${WEBTREES_AUTO_SEED:-false}" != "true" ]]; then
        return 0
    fi

    if [[ -z "${WEBTREES_VERSION:-}" ]]; then
        log_error "WEBTREES_AUTO_SEED=true but WEBTREES_VERSION is empty — refusing to seed without a version identifier"
        return 1
    fi

    if [[ ! -d "$dist_dir" ]]; then
        log_error "WEBTREES_AUTO_SEED=true but /opt/webtrees-dist is missing from the image"
        return 1
    fi

    local marker="$app_dir/.webtrees-bundled-version"
    local bundled_version="$WEBTREES_VERSION"
    local front_controller="$app_dir/public/index.php"

    refuse_linked_marker "$marker" \
        "Remove the link and start again. Until then the installed version of webtrees is unknown." || return 1

    if [[ -f "$marker" ]]; then
        local installed_version
        if ! installed_version=$(cat "$marker" 2>/dev/null); then
            log_error "Seed marker exists but cannot be read — volume may be corrupt"
            return 1
        fi
        if [[ -z "$installed_version" ]]; then
            log_error "Seed marker is empty — volume in inconsistent state"
            return 1
        fi

        if [[ "$installed_version" != "$bundled_version" ]]; then
            log_warn "Bundled webtrees ${bundled_version} differs from installed ${installed_version}. The on-disk vendor/ is the source of truth and is running with the patches it was seeded with. Do not remove the app volume. See https://github.com/magicsunday/webtrees-docker/issues/300."
        fi

        if [[ ! -f "$front_controller" ]]; then
            log_error "Marker says ${installed_version} but ${front_controller} is missing — volume needs operator attention"
            return 1
        fi

        return 0
    fi

    # No marker. If the volume already contains a webtrees install we don't
    # know about (e.g. seeded by an older image without marker support, or
    # installed manually), do not clobber it.
    if [[ -f "$front_controller" ]]; then
        log_warn "Volume holds an unmarked webtrees install, leaving it alone. Do not remove the app volume. It may hold the configuration and SQLite database."
        return 0
    fi

    log_success "Seeding /var/www/html from bundled webtrees ${bundled_version}"

    # data/ may already contain the config, SQLite, or mounted media.
    # Seed missing defaults without replacing any existing data, and
    # keep data/ even if this or a later copy fails.
    if [[ -L "$app_dir/data" || ( -e "$app_dir/data" && ! -d "$app_dir/data" ) ]]; then
        log_error "Seed destination data/ is not a real directory"
        return 1
    fi

    # The front controller tells the next start that the tree is complete, so it
    # comes last, by a rename. Until then every start seeds again. The trees of a
    # failed seed are kept, because user modules can be mounted below them.
    local entry staged_controller="$app_dir/.webtrees-front-controller"
    for entry in "$dist_dir"/html/* "$dist_dir"/html/public/*; do
        case "${entry#"$dist_dir"/html/}" in
            data) seed_missing_data "$entry" "$app_dir/data" ;;
            public) mkdir -p "$app_dir/public" ;;
            public/index.php) rm -rf "$staged_controller" && cp -a "$entry" "$staged_controller" ;;
            public/*) cp -a "$entry" "$app_dir/public/" ;;
            *) cp -a "$entry" "$app_dir/" ;;
        esac && continue
        log_error "Failed to copy $entry into /var/www/html. The next start tries again."
        return 1
    done

    # Hand ownership of the freshly-seeded tree to www-data so PHP-FPM can
    # write config.ini.php and the cache. chown -h leaves symlinks'
    # targets untouched (the vendor/.../data → ../../../data symlink).
    # The media bind-mount path is pruned so host UIDs there are preserved.
    if ! find "$app_dir" -mindepth 1 \
            -path "$app_dir/data/media" -prune -o \
            -exec chown -h www-data:www-data {} +; then
        log_error "chown of /var/www/html failed. The next start tries again."
        return 1
    fi

    if ! mv -f "$staged_controller" "$front_controller"; then
        log_error "Failed to put $front_controller in place. The next start tries again."
        return 1
    fi

    # The marker comes after the complete tree. When it cannot be written, the
    # front controller goes again, so the next start repeats the seed.
    if ! write_marker "$marker" "$bundled_version"; then
        log_error "Failed to write seed marker. Check app volume permissions and free space. Do not remove the volume."
        # A link that is still there would stop the next start.
        rm -f "$marker" "$front_controller"
        return 1
    fi

    return 0
}

# Runs steps of the setup script as the user of php-fpm. The values come from the
# environment, so no secret appears in the list of processes.
run_webtrees_setup() {
    if [[ ! -f /var/www/html/vendor/autoload.php ]]; then
        log_error "The code of webtrees is missing in /var/www/html, so it cannot be set up"
        return 1
    fi

    # shellcheck disable=SC2016 # The inner shell expands the arguments.
    as_www_data 'exec php /opt/webtrees-setup/setup.php "$@"' "$@"
}

# Sets up configuration, tables, administrator and mail from the environment.
#
# With data/ as a mount of its own all steps run at every start. Otherwise the first
# start with WT_ADMIN_USER sets up configuration, tables and administrator, and a
# marker in the volume keeps it to that one. Without WT_ADMIN_USER the setup page of
# webtrees in the browser does it. The mail server is stored at every start that has
# WT_SMTP_HOST.
setup_webtrees() {
    local marker="/var/www/html/.webtrees-bootstrapped"

    if uses_separate_data; then
        run_webtrees_setup config database admin mail
        return
    fi

    if [[ -n "${WT_ADMIN_USER:-}" ]]; then
        refuse_linked_marker "$marker" \
            "Remove the link and start again. The start then sets webtrees up again." || return 1

        if [[ ! -f "$marker" ]]; then
            run_webtrees_setup config database named-admin || return 1

            if ! write_marker "$marker" ""; then
                log_error "Cannot create marker ${marker}, so the next start would set webtrees up again"
                return 1
            fi
        fi
    fi

    # An empty marker asks for the default rows. An early image left one, and the
    # restore guide empties it. The line that write_marker leaves in it keeps the
    # repair to one time.
    if [[ -f "$marker" && ! -s "$marker" ]]; then
        if run_webtrees_setup defaults; then
            write_marker "$marker" "" || log_warn "Cannot write marker ${marker}, the next start adds the default rows again"
        else
            log_warn "Could not add the default rows of webtrees, the next start tries again. Until then the home page of a tree or user can fail."
        fi
    fi

    if [[ -n "${WT_SMTP_HOST:-}" ]]; then
        run_webtrees_setup mail
    fi
}

# Resolve any *_FILE env vars by reading their referenced file and exporting
# the corresponding non-_FILE variable. Standard Docker secret pattern from
# the official database images and the container-secret mount conventions:
#   MARIADB_PASSWORD_FILE=/run/secrets/db_password → MARIADB_PASSWORD=$(cat ...)
#
# References:
#   https://hub.docker.com/_/mariadb       (see "Docker Secrets" section)
#   https://hub.docker.com/_/mysql         ("As an alternative … _FILE may be appended")
#   https://hub.docker.com/_/postgres      (POSTGRES_PASSWORD_FILE)
#   https://docs.docker.com/engine/swarm/secrets/
#   https://kubernetes.io/docs/concepts/configuration/secret/
#
# After resolution the *_FILE variable is unset so downstream code sees the
# expanded value only.
#
# Two guards keep us from misinterpreting unrelated vars that happen to end
# in _FILE:
#   1. Hard skip-list (COMPOSE_FILE is a Docker Compose meta-var holding a
#      colon-separated chain of compose filenames, not a single path).
#   2. The value must look like an absolute path. Secret-mount paths from
#      Swarm/Kubernetes are always absolute (/run/secrets/…); a non-absolute
#      value indicates the variable is not following the secret-mount
#      convention and we leave it alone.
expand_file_secrets() {
    local var target_var file_path content
    while IFS= read -r var; do
        # Hard skip Docker/Compose meta-vars that legitimately end in _FILE.
        case "$var" in
            COMPOSE_FILE) continue ;;
        esac

        target_var="${var%_FILE}"
        file_path="$(printenv "$var" 2>/dev/null || true)"

        if [[ -z "$file_path" ]]; then
            continue
        fi

        # Only treat absolute paths as secret-mount references.
        if [[ "$file_path" != /* ]]; then
            continue
        fi

        if [[ ! -e "$file_path" ]]; then
            log_error "${var}=${file_path} but the file does not exist"
            return 1
        fi

        if [[ ! -f "$file_path" ]]; then
            log_error "${var}=${file_path} is not a regular file"
            return 1
        fi

        if [[ ! -r "$file_path" ]]; then
            log_error "${var}=${file_path} but the file is not readable"
            return 1
        fi

        # A failed read must not end up as an empty secret. The command
        # substitution strips trailing newlines and keeps embedded ones.
        if ! content=$(cat -- "$file_path"); then
            log_error "Failed to read the file referenced by ${var}"
            return 1
        fi
        export "${target_var}=${content}"
        unset "$var"
    done < <(env | awk -F= '$1 ~ /_FILE$/ {print $1}')

    return 0
}

# Configure environment-specific settings
setup_environment() {
    log_success "Setting up environment: ${ENVIRONMENT}"

    # Disable xdebug in production
    if [[ "${ENVIRONMENT}" == "production" ]]; then
        if [[ -f "$PHP_INI_DIR/conf.d/webtrees-xdebug.ini" ]]; then
            mv "$PHP_INI_DIR/conf.d/webtrees-xdebug.ini" "$PHP_INI_DIR/conf.d/webtrees-xdebug.disabled" || {
                log_error "Failed to disable XDEBUG in production"
                return 1
            }
            log_success "Disabled XDEBUG in production environment"
        fi
    fi

    return 0
}

# Gives www-data the ids of LOCAL_USER_ID and LOCAL_GROUP_ID, so that files in
# directories of the host belong to the user there. The account files are written
# directly, because addgroup refuses an id that a group of the image has already,
# for example 100, which many NAS systems use.
remap_www_data() {
    local user_id="${LOCAL_USER_ID:-}" group_id="${LOCAL_GROUP_ID:-82}"

    [[ -n "$user_id" && "$user_id" != 0 ]] || return 0

    # Linux keeps ids in 32 bits, a larger one becomes another id, for example that of root.
    if [[ ! "$user_id" =~ ^[1-9][0-9]{0,9}$ || "$user_id" -gt 4294967294 \
        || ! "$group_id" =~ ^[1-9][0-9]{0,9}$ || "$group_id" -gt 4294967294 ]]; then
        log_error "LOCAL_USER_ID and LOCAL_GROUP_ID must be numbers from 1 to 4294967294, see the output of the command id on the host"
        return 1
    fi

    [[ "$(id -u www-data 2>/dev/null):$(id -g www-data 2>/dev/null)" != "$user_id:$group_id" ]] || return 0

    if ! { sed -i '/^www-data:/d' /etc/passwd /etc/group \
        && echo "www-data:x:$user_id:$group_id::/home/www-data:/sbin/nologin" >> /etc/passwd \
        && echo "www-data:x:$group_id:www-data" >> /etc/group; }; then
        log_error "Failed to give www-data the ids $user_id:$group_id"
        return 1
    fi

    log_success "Remapped www-data to UID:GID $user_id:$group_id"
}

# Main function
main() {
    printf "\033[0;34m[+] Setting up webtrees and PHP\033[0m\n"

    # Resolve any *_FILE secret references first so downstream env reads see
    # the expanded values (Docker Swarm / Kubernetes secret-mount pattern).
    if ! expand_file_secrets; then
        log_error "Failed to resolve *_FILE secret references — refusing to start"
        exit 1
    fi

    # Set default ENVIRONMENT if not provided
    if [[ -z "${ENVIRONMENT:-}" ]]; then
        ENVIRONMENT="production"
        log_success "No ENVIRONMENT specified, defaulting to production"
    fi

    # Skip when user-entrypoint.sh follows (buildbox) to avoid UID collision.
    if [[ "${1:-}" != */user-entrypoint.sh ]] && ! remap_www_data; then
        exit 1
    fi

    # Put the code of the image in place when WEBTREES_AUTO_SEED is true. A failure
    # stops the start, so php-fpm never runs against a broken tree.
    if ! setup_webtrees_code; then
        log_error "The code of webtrees could not be put in place. The container does not start."
        exit 1
    fi

    if ! setup_webtrees; then
        log_error "The setup of webtrees failed. The container does not start."
        exit 1
    fi

    # Check if we have write permissions to PHP configuration directories
    if ! check_file_is_writable "$PHP_INI_DIR/conf.d"; then
        log_error "No write permission to PHP configuration directory. Skipping PHP configuration."
        exec "$@"
        return 0
    fi

    # Configure the environment
    setup_environment || log_error "Environment configuration failed"

    # Configure PHP settings
    setup_php || log_error "PHP configuration failed"

    # Execute the main command
    exec "$@"
}

# Do not start the container process when the functions are sourced by tests.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
