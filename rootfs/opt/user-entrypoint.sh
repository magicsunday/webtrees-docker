#!/usr/bin/env bash

# User entrypoint script for Webtrees
# This script creates a local user and group within the container based on environment variables,
# sets up the user's environment, and executes commands as that user.

# Google Shell Style Guide baseline
set -o errexit -o nounset -o pipefail

# Displays a message when a task completes (job control).
set -m

IFS=$'\n\t'

# Logging utilities
log_success() {
    printf "\033[0;32m ✔\033[0m %s\n" "$1"
}

# Log a warning message to stderr with timestamp and color
log_warning() {
    printf "\033[0;33m ⚠\033[0m %s\n" "$1" >&2
}

log_error() {
    printf "\033[0;31m ✘\033[0m %s\n" "$1" >&2
}

# Set default values for environment variables
set_defaults() {
    if [ -z "${LOCAL_GROUP_NAME:-}" ]; then
        LOCAL_GROUP_NAME='www-data'
        log_success "Using default group name: ${LOCAL_GROUP_NAME}"
    fi

    if [ -z "${LOCAL_GROUP_ID:-}" ]; then
        LOCAL_GROUP_ID=82
        log_success "Using default group ID: ${LOCAL_GROUP_ID}"
    fi

    if [ -z "${LOCAL_USER_NAME:-}" ]; then
        LOCAL_USER_NAME=user
        log_success "Using default user name: ${LOCAL_USER_NAME}"
    fi

    if [ -z "${LOCAL_USER_ID:-}" ]; then
        LOCAL_USER_ID=1001
        log_success "Using default user ID: ${LOCAL_USER_ID}"
    fi

    # Set APP_BIN if APP_DIR is defined. /var/www is the in-container
    # mount of the host's app/ directory; vendor/bin/ contains composer-
    # installed CLI tools (phpunit, phpstan, ...).
    if [ -n "${APP_DIR:-}" ]; then
        APP_BIN="/var/www/vendor/bin"
        log_success "Setting up application binary directory to ${APP_BIN}"
    else
        APP_BIN=""
    fi

    # Set home directory and profile file
    if [ "${LOCAL_USER_ID}" -eq 0 ]; then
        LOCAL_USER_NAME="root"
        HOME_DIR="/root"
    else
        HOME_DIR="/home/${LOCAL_USER_NAME}"
    fi

    FILE_PROFILE="${HOME_DIR}/.bashrc"
}

# Create the user and group. A group with the wanted id is used as it is, whatever its
# name. A user with the wanted id or name is one of the image and stops the start.
setup_user_and_group() {
    local group_name=${LOCAL_GROUP_NAME}

    if getent passwd "${LOCAL_USER_ID}" >/dev/null; then
        log_error "The user id ${LOCAL_USER_ID} belongs to a user of the image. Set another LOCAL_USER_ID in .env."
        return 1
    fi

    if getent passwd "${LOCAL_USER_NAME}" >/dev/null; then
        log_error "The image already has a user ${LOCAL_USER_NAME}. Set another LOCAL_USER_NAME in .env."
        return 1
    fi

    if ! getent group "${LOCAL_GROUP_ID}" >/dev/null; then
        if getent group "${group_name}" >/dev/null; then
            group_name="${group_name}-${LOCAL_GROUP_ID}"
        fi

        if ! groupadd -r -g "${LOCAL_GROUP_ID}" "${group_name}"; then
            log_error "Failed to create the group ${group_name} (${LOCAL_GROUP_ID})"
            return 1
        fi
    fi

    log_success "Setting up user ${LOCAL_USER_NAME} (${LOCAL_USER_ID}) within group ${LOCAL_GROUP_ID}"

    if ! useradd --no-log-init --create-home -u "${LOCAL_USER_ID}" -g "${LOCAL_GROUP_ID}" \
        -s /bin/bash -d "${HOME_DIR}" "${LOCAL_USER_NAME}"; then
        log_error "Failed to create the user ${LOCAL_USER_NAME} (${LOCAL_USER_ID})"
        return 1
    fi
}

# Setup the user's environment
setup_user_environment() {
    log_success "Setting up user environment in ${HOME_DIR}"

    # Copy mounted SSH files if they exist
    if [ -d /root/.ssh ]; then
        if [ "${HOME_DIR}" != "/root" ]; then
            if ! cp -R /root/.ssh "${HOME_DIR}"; then
                log_error "Failed to copy SSH files"
                return 1
            fi

            if ! chown "${LOCAL_USER_NAME}" -R "${HOME_DIR}"/.ssh; then
                log_error "Failed to set ownership of SSH files"
                return 1
            fi
        fi
    fi

    # Copy mounted Git configuration if it exists
    if [ -f /root/.gitconfig ] && [ "${HOME_DIR}" != "/root" ]; then
        cp /root/.gitconfig "${HOME_DIR}/.gitconfig" 2>/dev/null
        chown "${LOCAL_USER_NAME}" "${HOME_DIR}/.gitconfig" 2>/dev/null
    fi

    # Export all environment variables except HOME, otherwise the user would still have /root
    # as their home directory after running su.
    if ! export | grep -v HOME >>"${FILE_PROFILE}"; then
        log_error "Failed to export environment variables to user profile"
        return 1
    fi

    # Set working directory in user profile
    if ! printf "cd %s\n" "$PWD" >>"${FILE_PROFILE}"; then
        log_error "Failed to set working directory in user profile"
        return 1
    fi

    # Set PATH in user profile
    if ! printf "export PATH=\"%s/root/.composer/vendor/bin:\$HOME/.composer/vendor/bin:\$HOME/bin:\$PATH\"\n" "${APP_BIN:+$APP_BIN:}" >>"${FILE_PROFILE}"; then
        log_error "Failed to set PATH in user profile"
        return 1
    fi

    # Set ownership of home directory. The home of root belongs to it already, and it
    # holds mounts that are read-only.
    if [ "${HOME_DIR}" != "/root" ] && ! chown "${LOCAL_USER_ID}:${LOCAL_GROUP_ID}" -R "${HOME_DIR}"; then
        log_error "Failed to set ownership of home directory"
        return 1
    fi

    # Set ownership of current directory
    if ! chown "${LOCAL_USER_NAME}" "$PWD"; then
        log_warning "Failed to set ownership of current directory"
        # Not returning error as this might not be critical
    fi
}

# Execute command as user
execute_as_user() {
    log_success "Executing command as user ${LOCAL_USER_NAME}: $( printf '%s ' "$@" )"

    if ! su "${LOCAL_USER_NAME}" -s /bin/bash -c "$(printf '%q ' "$@")"; then
        log_error "Command execution failed"
        return 1
    fi
}

# Main function
main() {
    printf "\033[0;34m[+] Setting up the user environment\033[0m\n"

    # Set default values
    set_defaults

    # Setup user and group
    if [ "${LOCAL_USER_ID}" -ne 0 ] && ! setup_user_and_group; then
        return 1
    fi

    # Setup user environment
    if ! setup_user_environment; then
        log_error "Failed to setup user environment"
        return 1
    fi

    # Execute command as user
    if [ $# -eq 0 ]; then
        log_error "No command specified"
        return 1
    fi

    execute_as_user "$@"
}

# Run the main function
main "$@"
