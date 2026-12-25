#!/usr/bin/env bash

# Google Shell Style Guide baseline
set -o errexit -o nounset -o pipefail

IFS=$'\n\t'

# shellcheck source=scripts/configuration
source scripts/configuration
# shellcheck source=scripts/lib/keep-webtrees-data.sh
source scripts/lib/keep-webtrees-data.sh

# Configuration
readonly WEBTREES_BASE="${APP_DIR}/vendor/fisharebest/webtrees"

# Required directories array
readonly REQUIRED_DIRS=(
    "data/media"
    "data/cache"
)

# Stops while app/ is still untouched when Composer refuses the lock file of an
# earlier install. The patch plugin removes the webtrees package before the real
# run gets to that check.
check_lock_file() {
    local manifest=$1
    local lock="${APP_DIR}/composer.lock"
    local probe output status=0

    if [[ ! -f "${lock}" ]]; then
        return 0
    fi

    probe=$(mktemp -d)
    cp "${manifest}" "${probe}/composer.json"
    cp "${lock}" "${probe}/composer.lock"
    output=$(composer install -d "${probe}" --dry-run --no-plugins --no-ansi --no-interaction 2>&1) || status=$?
    rm -rf "${probe}"

    if [[ "${status}" -ne 0 ]]; then
        printf '%s\n' "${output}" >&2
        log_error "Composer cannot install ${lock} with ${manifest##*/}. Nothing was changed. Follow \"Updating an older instance\" in docs/developing.md."
        exit 1
    fi
}

# File operations
copy_application_files() {
    if [[ ! -d "${APP_DIR}" ]]; then
        log_error "Application directory does not exist"
        exit 1
    fi

    # Pick the composer manifest matching the env's WEBTREES_VERSION
    # major.minor — same shape as the Dockerfile (webtrees-build /
    # webtrees-build-full stages) so the dev install and the image
    # install resolve the same manifest.
    local major_minor=${WEBTREES_VERSION%.*}
    local manifest="${APP_DIR}/../setup/composer-core-${major_minor}.json"
    if [[ ! -f "${manifest}" ]]; then
        log_error "no composer manifest for WEBTREES_VERSION=${WEBTREES_VERSION} (expected ${manifest})"
        exit 1
    fi
    check_lock_file "${manifest}"

    # Without the folder cp would write the front controller to a file named
    # public, and the web server would not find it.
    [[ -d "${APP_DIR}/public" ]] || rm -f "${APP_DIR}/public"
    mkdir -p "${APP_DIR}/public"
    cp -R "${APP_DIR}"/../setup/public/* "${APP_DIR}"/public
    cp -R "${manifest}" "${APP_DIR}/composer.json"

    # Patches consumed by cweagans/composer-patches must sit next to
    # composer.json — paths in composer.json's extra.patches are relative to it.
    # Removed first, because cp would nest into an existing directory.
    rm -rf "${APP_DIR:?}"/patches
    cp -R "${APP_DIR}"/../setup/patches "${APP_DIR}"/patches
}

# Application installation
install_application() {
    log_success "Installing webtrees"

    run_composer_keeping_data install -d "${APP_DIR}" --no-ansi --no-interaction
}

# Directory management
setup_directories() {
    log_success "Setting up directory structure"

    rm -rf "${WEBTREES_BASE}/data/cache"

    local dir
    for dir in "${REQUIRED_DIRS[@]}"; do
        mkdir -p "${WEBTREES_BASE}/${dir}"
    done
}

# Permission management
setup_directory_permissions() {
    log_success "Setting up directory permissions"

    local target_dirs=("${WEBTREES_BASE}/data/media" "${WEBTREES_BASE}/data/cache")

    chown "${LOCAL_USER_ID}:${LOCAL_GROUP_ID}" "${target_dirs[@]}"
    chmod -R ug+rw "${target_dirs[@]}"
}

# Main execution
main() {
    validate_environment
    copy_application_files
    install_application

    # Conditionally set up configuration if using an existing database
    if [[ "${USE_EXISTING_DB:-1}" == "1" ]]; then
        setup_configuration
    else
        log_warning "Skipping initial configuration because no existing database will be used."
    fi

    setup_directories
    setup_directory_permissions

    log_success "Application installed successfully"
}

main
