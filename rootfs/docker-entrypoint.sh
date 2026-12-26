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
refuse_linked_marker() {
    [[ -L "$1" ]] || return 0
    log_error "Marker $1 is a symlink. Remove the link and start again."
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

# Puts the code of the image in place. Opt-in via WEBTREES_AUTO_SEED=true, which
# compose.development.yaml turns off, so ./app on the host is never touched.
#
# With /var/www/data as a mount of its own the code belongs to the image and
# follows it. Otherwise the volume holds code and data together and is only
# seeded once.
setup_webtrees_code() {
    if [[ "${WEBTREES_AUTO_SEED:-false}" == "true" ]] && mountpoint -q /var/www/data; then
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

    refuse_linked_marker "$id_file" || return 1

    if [[ -f "$id_file" ]]; then
        installed_id=$(cat "$id_file") || return 1
    elif [[ -n "$(ls -A "$code_dir" 2>/dev/null)" ]]; then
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

    refuse_linked_marker "$marker" || return 1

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
    # write config.ini.php, cache and updates. chown -h leaves symlinks'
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

# The headless bootstrap and the SMTP setup use webtrees' command line, which
# the 2.1 line does not have. The seed marker names the installed line and wins
# over WEBTREES_VERSION, which only names the line of the image.
installed_webtrees_lacks_cli() {
    local version
    version=$(cat /var/www/html/.webtrees-bundled-version 2>/dev/null || printf '%s' "${WEBTREES_VERSION:-}")

    [[ "$version" == 2.1.* ]]
}

# Headless bootstrap: when WT_ADMIN_USER is set, write config.ini.php,
# trigger DB schema migration, create the admin user, and grant admin role.
# Idempotent via /var/www/html/.webtrees-bootstrapped (marker lives inside the
# persistent volume so container recreate doesn't replay the admin-create step).
# Without WT_ADMIN_USER the function is a no-op and the browser-side setup
# wizard handles things.
#
# Inputs (env vars; *_FILE indirection already resolved by expand_file_secrets):
#   WT_ADMIN_USER          username for the admin account
#   WT_ADMIN_PASSWORD      password (typically from WT_ADMIN_PASSWORD_FILE)
#   WT_ADMIN_EMAIL         email (default: admin@example.org)
#   WT_ADMIN_REAL_NAME     real name (default: same as username)
#   MARIADB_HOST/PORT/USER/PASSWORD/DATABASE for the DB connection
#   WEBTREES_TABLE_PREFIX  table prefix (default: wt_)
#   WEBTREES_BASE_URL      public base URL for absolute links, http(s) only
#                          (default: unset, config-ini keeps its own default)
#
# Schema migration: no CLI command exists; the canonical path is the HTTP
# UpdateDatabaseSchema middleware, which calls MigrationService::updateSchema
# only. The same php -r process then calls MigrationService::seedDatabase so
# the default user row (user_id -1) exists before the first authenticated
# page inserts blocks. php -r avoids waiting for nginx.
setup_webtrees_bootstrap() {
    if [[ -z "${WT_ADMIN_USER:-}" ]]; then
        return 0
    fi

    if [[ -z "${WT_ADMIN_PASSWORD:-}" ]]; then
        log_error "WT_ADMIN_USER set but WT_ADMIN_PASSWORD is empty (forgot WT_ADMIN_PASSWORD_FILE?)"
        return 1
    fi

    # #144 SQLite branch: SQLITE_DBNAME presence chooses dbtype=sqlite
    # over the MariaDB default. MARIADB_PASSWORD is not required in
    # the sqlite branch (no auth on a local file).
    if [[ -z "${SQLITE_DBNAME:-}" ]] && [[ -z "${MARIADB_PASSWORD:-}" ]]; then
        log_error "MARIADB_PASSWORD is empty (forgot MARIADB_PASSWORD_FILE? or --db sqlite?)"
        return 1
    fi

    local marker="/var/www/html/.webtrees-bootstrapped"
    local launcher="/var/www/html/public/index.php"

    refuse_linked_marker "$marker" || return 1
    if [[ -f "$marker" ]]; then
        return 0
    fi

    if [[ ! -f "$launcher" ]]; then
        log_error "Bootstrap requested but launcher missing at ${launcher} — webtrees not seeded yet"
        return 1
    fi

    if installed_webtrees_lacks_cli; then
        log_error "The headless bootstrap needs webtrees 2.2 or later. Unset WT_ADMIN_USER and finish the setup in the browser."
        return 1
    fi

    # Pretty-URL toggle (rewrite_urls in config.ini.php). The webtrees
    # config-ini CLI accepts `--rewrite-urls` / `--no-rewrite-urls` as a
    # negatable option; when absent it defaults to the existing on-disk
    # value (or 0 on a fresh write). We only pass an explicit flag when
    # the operator has set WEBTREES_REWRITE_URLS — leaving the env var
    # unset keeps the core default behaviour.
    #
    # Encode the choice as a bare token (rewrite/norewrite/empty) here
    # rather than the literal `--rewrite-urls` / `--no-rewrite-urls`.
    # BusyBox `su` (Alpine, including arm64 builds) parses any positional
    # arg starting with `--` as one of its own options and aborts with
    # "su: unrecognized option: rewrite-urls" before exec'ing the inner
    # sh. Coreutils `su` on amd64 GHA runners doesn't share that quirk,
    # so the bug only surfaced on platforms running BusyBox su as the
    # default. The inner shell translates the token back to the literal
    # config-ini flag, so the on-disk behaviour stays identical.
    local rewrite_urls_token=""
    case "${WEBTREES_REWRITE_URLS:-}" in
        1|true|TRUE) rewrite_urls_token="rewrite" ;;
        0|false|FALSE) rewrite_urls_token="norewrite" ;;
    esac

    # Base URL: webtrees builds absolute links from it, in mails for example.
    # Only an http(s) URL without whitespace is accepted, so the value reaches
    # the config file as one clean token. Unset keeps the config-ini default.
    local base_url="${WEBTREES_BASE_URL:-}"
    if [[ -n "$base_url" ]] && [[ ! "$base_url" =~ ^https?://[^[:space:]]+$ ]]; then
        log_error "WEBTREES_BASE_URL must start with http:// or https:// and contain no whitespace"
        return 1
    fi

    log_success "Writing config.ini.php via webtrees config-ini"
    # Values pass to the inner shell as positional args rather
    # than being string-substituted into the -c body. A literal `'` or
    # any shell metacharacter in MARIADB_PASSWORD, table prefix, etc.
    # is therefore safe — the inner shell receives the value as a
    # discrete argv entry, not as part of the command source. The
    # outer `-c` body is single-quoted so $vars stay symbolic until
    # the inner shell expands them from its own argv. $rewrite_flag is
    # set inside the inner shell from the token $8 carries so empty
    # input drops the flag entirely.
    #
    # #144 SQLite branch: SQLITE_DBNAME presence flips dbtype to sqlite.
    # The dbname value is a basename (NOT a path); webtrees DB::connect
    # resolves it to `data/<dbname>.sqlite` under its hardcoded
    # ROOT_DIR (vendor/fisharebest/webtrees/, redirected to
    # /var/www/html/data via the image-build-time symlink). Passing
    # an absolute path would be double-prefixed and the resulting
    # nested directory would not exist. Both branches share the same
    # inner-shell shape (single-quoted -c body, positional args), so
    # the shellcheck disable on SC2016 applies to both invocations.
    local config_ini_rc=0
    if [[ -n "${SQLITE_DBNAME:-}" ]]; then
        # A path would leave data/, and public/ next to it is served to anyone.
        if [[ ! "${SQLITE_DBNAME}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; then
            log_error "SQLITE_DBNAME must be a file name of letters, digits, dot, underscore or hyphen, not a path"
            return 1
        fi

        # webtrees cannot connect to a database file that does not exist yet.
        # shellcheck disable=SC2016  # inner shell expands $1 from positional args
        if ! su www-data -s /bin/sh -c 'touch "/var/www/html/data/$1.sqlite"' \
            webtrees-cli "${SQLITE_DBNAME}"; then
            log_error "Cannot create the SQLite database file data/${SQLITE_DBNAME}.sqlite"
            return 1
        fi

        # shellcheck disable=SC2016
        su www-data -s /bin/sh -c '
            case "$4" in
                rewrite)   rewrite_flag=--rewrite-urls ;;
                norewrite) rewrite_flag=--no-rewrite-urls ;;
                *)         rewrite_flag= ;;
            esac
            php "$1" config-ini \
                --dbtype=sqlite \
                --dbname="$2" \
                --tblpfx="$3" \
                $rewrite_flag \
                ${5:+"--base-url=$5"}
        ' webtrees-cli \
            "${launcher}" \
            "${SQLITE_DBNAME}" \
            "${WEBTREES_TABLE_PREFIX:-wt_}" \
            "${rewrite_urls_token}" \
            "${base_url}" || config_ini_rc=$?
    else
        # shellcheck disable=SC2016
        su www-data -s /bin/sh -c '
            case "$8" in
                rewrite)   rewrite_flag=--rewrite-urls ;;
                norewrite) rewrite_flag=--no-rewrite-urls ;;
                *)         rewrite_flag= ;;
            esac
            php "$1" config-ini \
                --dbtype=mysql \
                --dbhost="$2" \
                --dbport="$3" \
                --dbname="$4" \
                --dbuser="$5" \
                --dbpass="$6" \
                --tblpfx="$7" \
                $rewrite_flag \
                ${9:+"--base-url=$9"}
        ' webtrees-cli \
            "${launcher}" \
            "${MARIADB_HOST:-db}" \
            "${MARIADB_PORT:-3306}" \
            "${MARIADB_DATABASE:-webtrees}" \
            "${MARIADB_USER:-webtrees}" \
            "${MARIADB_PASSWORD}" \
            "${WEBTREES_TABLE_PREFIX:-wt_}" \
            "${rewrite_urls_token}" \
            "${base_url}" || config_ini_rc=$?
    fi
    if [[ $config_ini_rc -ne 0 ]]; then
        log_error "webtrees config-ini failed (rc=$config_ini_rc) — marker not set, will retry on next start"
        return 1
    fi

    # The migration runs MigrationService::updateSchema(...) directly — the
    # same call the HTTP UpdateDatabaseSchema middleware makes on every request —
    # then MigrationService::seedDatabase() on a fresh lookup. updateSchema
    # returns a bool, so the seed is a separate statement. The seeders use
    # updateOrInsert, so a retry after a later step fails does not insert duplicates.
    # Order matters: Webtrees::bootstrap() wires the Registry container and
    # all factories; Console::bootstrap() then reads config.ini.php and opens
    # the DB connection. Without the Webtrees::bootstrap() prefix
    # Registry::container() throws "must not be accessed before initialization".
    # 60s upper bound + 5s SIGKILL grace: an empty-DB migration completes in
    # seconds, but PDO's default read timeout is unbounded — a network blip
    # would leave the entrypoint hanging until docker/orchestrator kills the
    # container. 60 covers PDO connect-warmup on a cold runner plus the
    # actual migration; -k 5 forces SIGKILL if SIGTERM does not propagate
    # through future su variants. busybox timeout exits 143 on SIGTERM /
    # 137 on SIGKILL; GNU timeout uses 124 — distinguish from real failure.
    log_success "Running webtrees DB schema migration"
    set +e
    timeout -k 5 60 su www-data -s /bin/sh -c '
        php -d display_errors=0 -r "
            require \"/var/www/html/vendor/autoload.php\";
            Fisharebest\\Webtrees\\Webtrees::new()->bootstrap();
            (new Fisharebest\\Webtrees\\Cli\\Console())->bootstrap();
            Fisharebest\\Webtrees\\Registry::container()
                ->get(Fisharebest\\Webtrees\\Services\\MigrationService::class)
                ->updateSchema(
                    \"\\\\Fisharebest\\\\Webtrees\\\\Schema\",
                    \"WT_SCHEMA_VERSION\",
                    Fisharebest\\Webtrees\\Webtrees::SCHEMA_VERSION
                );
            Fisharebest\\Webtrees\\Registry::container()
                ->get(Fisharebest\\Webtrees\\Services\\MigrationService::class)
                ->seedDatabase();
            echo \"schema ok\n\";
        "
    '
    migration_rc=$?
    set -e
    case "$migration_rc" in
        0) ;;
        124|137|143)
            log_error "Webtrees DB schema migration timed out after 60s (exit $migration_rc)"
            return 1
            ;;
        *)
            log_error "Webtrees DB schema migration failed (exit $migration_rc)"
            return 1
            ;;
    esac

    # 0 is an admin already, 3 no such user, 4 any other account, 5 the account of a
    # start that broke off, 6 no such user but a taken email. Any other code is a failed
    # lookup, which must never lead to user --create.
    #
    # A broken start leaves only settings that user --create writes, with its values.
    # Everything a person does with an account adds a setting or changes one.
    local admin_email="${WT_ADMIN_EMAIL:-admin@example.org}"
    local lookup_rc=0
    # shellcheck disable=SC2016  # inner shell and PHP receive username and email as arguments
    su www-data -s /bin/sh -c '
        php -d display_errors=0 -r "
            require \"/var/www/html/vendor/autoload.php\";
            Fisharebest\\Webtrees\\Webtrees::new()->bootstrap();
            (new Fisharebest\\Webtrees\\Cli\\Console())->bootstrap();
            \$users = Fisharebest\\Webtrees\\Registry::container()
                ->get(Fisharebest\\Webtrees\\Services\\UserService::class);
            \$user = \$users->findByUserName(\$argv[1]);
            if (\$user === null) {
                exit(\$users->findByEmail(\$argv[2]) === null ? 3 : 6);
            }
            if (\$user->getPreference(\"canadmin\") === \"1\") {
                exit(0);
            }
            \$settings = Fisharebest\\Webtrees\\DB::table(\"user_setting\")
                ->where(\"user_id\", \"=\", \$user->id())
                ->whereNotIn(\"setting_name\", [\"language\", \"TIMEZONE\"])
                ->pluck(\"setting_value\", \"setting_name\")
                ->all();
            \$created = [
                \"verified\"          => \"1\",
                \"verified_by_admin\" => \"1\",
                \"contactmethod\"     => \"messaging2\",
                \"visibleonline\"     => \"1\",
            ];
            \$unused = array_diff_assoc(\$settings, \$created) === []
                && Fisharebest\\Webtrees\\DB::table(\"user_gedcom_setting\")
                    ->where(\"user_id\", \"=\", \$user->id())
                    ->doesntExist();
            exit(\$unused && \$user->checkPassword((string) getenv(\"WT_ADMIN_PASSWORD\")) ? 5 : 4);
        " -- "$1" "$2"
    ' webtrees-cli "${WT_ADMIN_USER}" "${admin_email}" || lookup_rc=$?

    local setting admin_settings=()
    case "$lookup_rc" in
        0)
            log_warn "Admin '${WT_ADMIN_USER}' already exists, the account stays unchanged"
            ;;
        3)
            log_success "Creating admin user: ${WT_ADMIN_USER}"
            # webtrees prints a failed insert together with the password hash.
            # shellcheck disable=SC2016  # inner shell expands $1..$5 from positional args
            if ! su www-data -s /bin/sh -c '
                php "$1" user --create "$2" \
                    --real-name="$3" \
                    --email="$4" \
                    --password="$5"
            ' webtrees-cli \
                "${launcher}" \
                "${WT_ADMIN_USER}" \
                "${WT_ADMIN_REAL_NAME:-${WT_ADMIN_USER}}" \
                "${admin_email}" \
                "${WT_ADMIN_PASSWORD}" >/dev/null 2>&1; then
                log_error "user --create failed. webtrees allows 32 characters in WT_ADMIN_USER and 64 in WT_ADMIN_REAL_NAME and WT_ADMIN_EMAIL."
                return 1
            fi
            admin_settings=(canadmin=1)
            ;;
        4)
            log_error "The name '${WT_ADMIN_USER}' belongs to an account that is no admin and is in use or has another password than WT_ADMIN_PASSWORD. If a first start broke off and the password was changed since, restore the earlier one. Otherwise choose another WT_ADMIN_USER and a WT_ADMIN_EMAIL that no account uses. Names that differ only in case can count as the same."
            return 1
            ;;
        5)
            # user --create stores the account before its settings. webtrees refuses the
            # sign-in without verified and verified_by_admin and drops messages to the
            # admin without contactmethod. canadmin stays last, see the lookup.
            log_warn "User '${WT_ADMIN_USER}' already exists, completing the admin account"
            admin_settings=(verified=1 verified_by_admin=1 contactmethod=messaging2 visibleonline=1 canadmin=1)
            ;;
        6)
            log_error "Cannot create the admin '${WT_ADMIN_USER}', another account has the email address. Set WT_ADMIN_EMAIL to an address that no account uses."
            return 1
            ;;
        *)
            log_error "Could not check the existing webtrees admin (exit $lookup_rc)"
            return 1
            ;;
    esac

    for setting in "${admin_settings[@]}"; do
        log_success "Setting ${setting%%=*} for: ${WT_ADMIN_USER}"
        # shellcheck disable=SC2016  # inner shell expands $1..$4 from positional args
        if ! su www-data -s /bin/sh -c '
            php "$1" user-setting "$2" "$3" "$4"
        ' webtrees-cli "${launcher}" "${WT_ADMIN_USER}" "${setting%%=*}" "${setting#*=}"; then
            log_error "user-setting ${setting%%=*} failed"
            return 1
        fi
    done

    if ! write_marker "$marker" ""; then
        log_error "Cannot create marker ${marker} — bootstrap would re-run on every start"
        return 1
    fi

    log_success "Webtrees bootstrap complete"
    return 0
}

# Adds the default rows of webtrees to an installation whose bootstrap can have
# left them out. Such a bootstrap left an empty marker. The line that write_marker
# leaves in it keeps this to one time. The seeders update rows that exist.
# A failure does not stop the start. The marker stays empty then, so the next
# start tries again.
seed_bootstrapped_webtrees() {
    local marker="/var/www/html/.webtrees-bootstrapped"

    [[ -f "$marker" && ! -s "$marker" ]] || return 0

    # 3 reports a tree without a rule for SSN. The default rules give one to each new
    # tree, so its absence can mean that the tree was created without them. A rule with
    # an xref covers a single record only.
    local seed_rc=0
    # shellcheck disable=SC2016  # the escaped dollars belong to the PHP code
    timeout -k 5 60 su www-data -s /bin/sh -c '
        exec php -d display_errors=0 -r "
            require \"/var/www/html/vendor/autoload.php\";
            Fisharebest\\Webtrees\\Webtrees::new()->bootstrap();
            (new Fisharebest\\Webtrees\\Cli\\Console())->bootstrap();
            Fisharebest\\Webtrees\\Registry::container()
                ->get(Fisharebest\\Webtrees\\Services\\MigrationService::class)
                ->seedDatabase();
            \$protected = Fisharebest\\Webtrees\\DB::table(\"default_resn\")
                ->where(\"tag_type\", \"=\", \"SSN\")
                ->whereNull(\"xref\")
                ->select([\"gedcom_id\"]);
            exit(Fisharebest\\Webtrees\\DB::table(\"gedcom\")
                ->where(\"gedcom_id\", \">\", 0)
                ->whereNotIn(\"gedcom_id\", \$protected)
                ->exists() ? 3 : 0);
        "
    ' || seed_rc=$?

    case "$seed_rc" in
        0) ;;
        3)
            log_warn "At least one tree has no privacy rule for SSN. A tree from before the default rules can also lack those for SOUR, REPO, SUBM and SUBN, so check the privacy page of each tree."
            ;;
        *)
            log_warn "Could not add the default rows of webtrees (exit $seed_rc), the next start tries again. Until then the home page of a tree or user can fail."
            return 0
            ;;
    esac

    write_marker "$marker" "" || log_warn "Cannot write marker ${marker}, the next start adds the default rows again"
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

    # Configure HTTPS enforcement
    if [[ -n "${ENFORCE_HTTPS:-}" ]] && [[ "${ENFORCE_HTTPS^^}" == "TRUE" ]]; then
        log_success "HTTPS enforcement is enabled"
    else
        if [[ -f "/etc/nginx/includes/enforce-https.conf" ]]; then
            log_success "Disabling HTTPS enforcement"
            : > /etc/nginx/includes/enforce-https.conf || {
                log_error "Failed to disable HTTPS enforcement"
                return 1
            }
        fi
    fi

    return 0
}


# Render webtrees' built-in SMTP transport settings into the
# site_setting database table via webtrees' own `site-setting` CLI
# command (#43). webtrees' EmailService loads these settings on every
# transactional mail send and reaches the operator-supplied relay via
# Symfony Mailer (TLS / STARTTLS / auth all supported). This covers
# every Core mail surface: registration verification, password reset,
# contact form, watch-list notifications, manager-approval notices.
#
# Trigger: WT_SMTP_HOST set. When unset, the function leaves the existing
# site_setting rows alone — operators who configured SMTP via the UI on
# a previous boot don't have their config silently wiped.
#
# Env → site_setting mapping:
#   WT_SMTP_HOST            → SMTP_HOST    (relay hostname)
#   WT_SMTP_PORT            → SMTP_PORT    (numeric; default 25)
#   WT_SMTP_HELO            → SMTP_HELO    (HELO identity; empty → container hostname)
#   WT_SMTP_FROM_NAME       → SMTP_FROM_NAME (visible-name in From: header)
#   WT_SMTP_AUTH_USER       → SMTP_AUTH_USER + SMTP_AUTH=1 when set
#   WT_SMTP_AUTH_PASSWORD   → SMTP_AUTH_PASS (prefer *_FILE; expand_file_secrets resolves it)
#   WT_SMTP_SSL             → SMTP_SSL     (none|tls|ssl; webtrees treats anything ≠ "ssl" as STARTTLS)
#   Activation: SMTP_ACTIVE=external is set unconditionally when WT_SMTP_HOST is non-empty.
#
# Input validation:
#   * Numeric port; refuse out-of-range / non-numeric values.
#   * WT_SMTP_SSL must be one of: none, tls, ssl. Anything else refuses.
#   * Reject control chars in any value before passing to webtrees CLI.
setup_smtp_prefs() {
    if [ -z "${WT_SMTP_HOST:-}" ]; then
        # set→unset transition cleanup: if a prior boot wrote SMTP_ACTIVE
        # = external, flip it back to internal so clearing the env var
        # actually disables outbound SMTP rather than leaving the old
        # relay live. Best-effort: requires the launcher + DB to be up.
        # When they're not (fresh container, browser-setup install),
        # there's nothing to clean up anyway, so silently skip.
        local launcher="/var/www/html/public/index.php"
        local config_ini="/var/www/html/data/config.ini.php"
        if [ -f "$launcher" ] && [ -f "$config_ini" ]; then
            # shellcheck disable=SC2016  # inner shell expands $1 from positional args
            su www-data -s /bin/sh -c '
                php "$1" site-setting SMTP_ACTIVE internal >/dev/null 2>&1 || true
            ' webtrees-cli "${launcher}"
        fi
        return 0
    fi

    # Validate every operator-supplied value FIRST — before any
    # downstream check (launcher presence, CLI exec) so the failure
    # mode is "your env vars are malformed" instead of the more
    # confusing "webtrees not seeded yet". The validators reject loud
    # at boot rather than letting a bad value reach the database.

    # Reject control chars in every operator-supplied value. NL/CR/TAB
    # literal-var pattern dodges the $(printf '\n') command-substitution
    # trim trap; injection here would land in the database via
    # `webtrees site-setting`, not in a config file, but the validation
    # discipline is the same shape as the trust-proxy-extra gate in
    # docker-entrypoint.d/35-trust-proxy-extra.sh.
    local _NL _CR _TAB
    _NL='
'
    _CR=$(printf '\r')
    _TAB=$(printf '\t')
    _setup_smtp_reject_control() {
        case "$1" in
            *"$_NL"*|*"$_CR"*|*"$_TAB"*)
                log_error "WT_SMTP_$2 contains control characters; refusing to write site_setting"
                return 1 ;;
        esac
        return 0
    }
    _setup_smtp_reject_control "${WT_SMTP_HOST:-}"          "HOST"          || return 1
    _setup_smtp_reject_control "${WT_SMTP_PORT:-}"          "PORT"          || return 1
    _setup_smtp_reject_control "${WT_SMTP_HELO:-}"          "HELO"          || return 1
    _setup_smtp_reject_control "${WT_SMTP_FROM_NAME:-}"     "FROM_NAME"     || return 1
    _setup_smtp_reject_control "${WT_SMTP_AUTH_USER:-}"     "AUTH_USER"     || return 1
    _setup_smtp_reject_control "${WT_SMTP_AUTH_PASSWORD:-}" "AUTH_PASSWORD" || return 1

    # Reject whitespace-only / non-graphical WT_SMTP_HOST values
    # AFTER the control-char gate (otherwise a multi-line injection
    # value gets flagged here with a misleading "whitespace-only"
    # message instead of the real "control characters" one).
    case "${WT_SMTP_HOST}" in
        *[![:graph:]]*|'')
            log_error "WT_SMTP_HOST '${WT_SMTP_HOST}' is empty or whitespace-only; refusing to write site_setting"
            return 1 ;;
    esac

    # Numeric port; webtrees' EmailService casts to (int) but we
    # refuse loud at boot rather than letting an "abc" value silently
    # become 0 in the DB.
    local port="${WT_SMTP_PORT:-25}"
    case "$port" in
        ''|*[!0-9]*)
            log_error "WT_SMTP_PORT '${port}' is not numeric; refusing to write site_setting"
            return 1 ;;
    esac

    # Strip leading zeros, which the arithmetic would read as octal, and
    # bound the digit count, because a longer number overflows it.
    port="${port#"${port%%[!0]*}"}"
    if [[ -z "$port" || "${#port}" -gt 5 ]] || (( port > 65535 )); then
        log_error "WT_SMTP_PORT must be between 1 and 65535; refusing to write site_setting"
        return 1
    fi

    # A user without a password would keep the password of an earlier start,
    # and the login at the relay would fail only when a mail is sent.
    if [[ -n "${WT_SMTP_AUTH_USER:-}" && -z "${WT_SMTP_AUTH_PASSWORD:-}" ]]; then
        log_error "WT_SMTP_AUTH_USER set but WT_SMTP_AUTH_PASSWORD is empty; refusing to write a half-configured SMTP auth"
        return 1
    fi

    # SSL mode validation. Webtrees stores "ssl" (full TLS), "tls"
    # (STARTTLS), or "none" (cleartext). EmailService compares strictly
    # to "ssl"; anything else falls through to STARTTLS-if-available.
    local ssl="${WT_SMTP_SSL:-none}"
    case "$ssl" in
        none|tls|ssl) ;;
        *)
            log_error "WT_SMTP_SSL '${ssl}' must be one of: none, tls, ssl"
            return 1 ;;
    esac

    if installed_webtrees_lacks_cli; then
        log_error "WT_SMTP_HOST needs webtrees 2.2 or later. Unset it and configure mail in the control panel."
        return 1
    fi

    # Launcher + config.ini.php checks come AFTER validation so a
    # malformed env var fails with its specific error rather than a
    # generic "not seeded yet" / "DB not initialised" that obscures
    # the real problem.
    #
    # config.ini.php is the DB-connection-config file webtrees writes
    # during its setup flow. Without it the `site-setting` CLI fatals
    # because there's no DB to write to. This happens on browser-setup
    # installs (operator sets WT_SMTP_HOST in compose but plans to
    # finish via the webtrees first-run wizard). Skip with a warning
    # rather than crash the boot — the operator can re-trigger setup
    # by restarting the container after the wizard completes.
    local launcher="/var/www/html/public/index.php"
    if [ ! -f "$launcher" ]; then
        log_error "WT_SMTP_HOST set but launcher missing at ${launcher} — webtrees not seeded yet"
        return 1
    fi
    local config_ini="/var/www/html/data/config.ini.php"
    if [ ! -f "$config_ini" ]; then
        log_warn "WT_SMTP_HOST set but ${config_ini} is missing — webtrees DB not initialised yet. SMTP will be applied on the next restart after first-run setup completes."
        return 0
    fi

    log_success "Configuring webtrees SMTP transport via site_setting"

    # Helper that runs `webtrees site-setting NAME VALUE` as www-data.
    # The values reach the inner shell as positional args ($2..) — same
    # safety pattern as setup_webtrees_bootstrap — so apostrophes and
    # shell metacharacters in passwords are passed verbatim.
    _wt_site_setting() {
        local name="$1" value="$2"
        local cli_stderr
        cli_stderr=$(mktemp)
        # Capture stderr so the operator sees the actual failure cause
        # (DB connection drop, schema not migrated, CLI signature drift)
        # instead of a bare "Failed to write site_setting ${name}".
        # stdout stays redirected to /dev/null — the CLI's success
        # message echoes the value, which is the wrong thing to keep
        # for SMTP_AUTH_PASS.
        # shellcheck disable=SC2016  # inner shell expands $1..$3 from positional args
        if ! su www-data -s /bin/sh -c '
            php "$1" site-setting "$2" "$3" >/dev/null
        ' webtrees-cli "${launcher}" "${name}" "${value}" 2>"$cli_stderr"; then
            local detail
            detail=$(head -5 "$cli_stderr" 2>/dev/null | tr '\n' ' ' || true)
            rm -f "$cli_stderr"
            log_error "Failed to write site_setting ${name}: ${detail:-(no stderr captured)}"
            return 1
        fi
        rm -f "$cli_stderr"
    }

    _wt_site_setting "SMTP_ACTIVE"    "external"             || return 1
    _wt_site_setting "SMTP_HOST"      "${WT_SMTP_HOST}"      || return 1
    _wt_site_setting "SMTP_PORT"      "${port}"              || return 1
    _wt_site_setting "SMTP_SSL"       "${ssl}"               || return 1

    # HELO + FROM_NAME: always write — empty value clears the row.
    # Without the cleanup write a stale HELO from a prior boot survives
    # against a new relay whose strict-HELO policy then rejects every
    # message; FROM_NAME has the same shape but the failure mode is
    # cosmetic.
    _wt_site_setting "SMTP_HELO"      "${WT_SMTP_HELO:-}"      || return 1
    _wt_site_setting "SMTP_FROM_NAME" "${WT_SMTP_FROM_NAME:-}" || return 1

    # Auth: when WT_SMTP_AUTH_USER is set, also flip SMTP_AUTH=1 and
    # store the password. expand_file_secrets has already resolved
    # WT_SMTP_AUTH_PASSWORD_FILE → WT_SMTP_AUTH_PASSWORD upstream.
    if [ -n "${WT_SMTP_AUTH_USER:-}" ]; then
        _wt_site_setting "SMTP_AUTH"      "1"                          || return 1
        _wt_site_setting "SMTP_AUTH_USER" "${WT_SMTP_AUTH_USER}"       || return 1
        _wt_site_setting "SMTP_AUTH_PASS" "${WT_SMTP_AUTH_PASSWORD}"   || return 1
    else
        # Operator cleared (or never set) the auth user. Flip the
        # three auth-related rows to safe defaults so stale credentials
        # from a prior boot can't be reactivated by toggling
        # SMTP_AUTH from the admin UI.
        _wt_site_setting "SMTP_AUTH"      "0" || return 1
        _wt_site_setting "SMTP_AUTH_USER" ""  || return 1
        _wt_site_setting "SMTP_AUTH_PASS" ""  || return 1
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

    if [[ ! "$user_id" =~ ^[0-9]+$ || ! "$group_id" =~ ^[0-9]+$ ]]; then
        log_error "LOCAL_USER_ID and LOCAL_GROUP_ID must be numbers, see the output of the command id on the host"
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
    printf "\033[0;34m[+] Setting up NGINX, PHP and Mail configuration\033[0m\n"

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

    # Seed bundled webtrees into the app volume when configured to (production
    # mode, first run). Fail fast on copy errors so php-fpm does not start
    # against a broken tree.
    if ! setup_webtrees_code; then
        log_error "Webtrees first-run initialisation failed — refusing to start"
        exit 1
    fi

    # Opt-in headless bootstrap: writes config.ini.php + migrates DB schema +
    # creates admin user when WT_ADMIN_USER is set. No-op otherwise.
    if ! setup_webtrees_bootstrap; then
        log_error "Webtrees bootstrap failed — refusing to start"
        exit 1
    fi

    seed_bootstrapped_webtrees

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

    # Configure webtrees' built-in SMTP transport via the site_setting
    # table (#43). No-op when WT_SMTP_HOST is unset (operators who
    # configured SMTP via the Control panel UI on a previous boot keep
    # their settings untouched). Fail fast on malformed WT_SMTP_* input
    # — a silent boot with a broken SMTP config produces opaque
    # "password reset never arrived" reports at 3am; a refused boot
    # surfaces the misconfiguration immediately.
    if ! setup_smtp_prefs; then
        log_error "SMTP configuration failed — refusing to start"
        exit 1
    fi

    # Execute the main command
    exec "$@"
}

# Do not start the container process when the functions are sourced by tests.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
