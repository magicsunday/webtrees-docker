#!/usr/bin/env bash

# Sourced by the composer entry points of scripts/build, which set APP_DIR
# before they source it.

# A composer run can replace the webtrees package directory, and data/ with
# it. The directory waits in ${APP_DIR}, outside vendor, for the length of the
# run.
restore_webtrees_data() {
    local parked="${APP_DIR}/webtrees-data.kept"
    local package="${APP_DIR}/vendor/fisharebest/webtrees"

    if [[ ! -d "${parked}" ]]; then
        return 0
    fi

    rm -rf "${package}/data"
    mkdir -p "${package}"
    mv "${parked}" "${package}/data"
}

# Runs composer with the given arguments and puts data/ back once composer has
# returned, whether it succeeded or not. A script that is stopped while
# composer still runs leaves data/ parked, because composer can still replace
# the package, and the next run stops until the directory is moved back.
run_composer_keeping_data() {
    local parked="${APP_DIR}/webtrees-data.kept"
    local data_dir="${APP_DIR}/vendor/fisharebest/webtrees/data"
    local status=0

    if [[ -e "${parked}" ]]; then
        printf '%s is left from an interrupted run, replace %s with it first\n' \
            "${parked}" "${data_dir}" >&2
        return 1
    fi

    # Without the program Composer installs webtrees unpatched, and every later
    # run replaces the package again, together with the modules inside it.
    if ! command -v patch >/dev/null; then
        printf 'The program patch is missing in the buildbox, run "make build" first\n' >&2
        return 1
    fi

    if [[ -d "${data_dir}" ]]; then
        mv "${data_dir}" "${parked}"
    fi

    COMPOSER_EXIT_ON_PATCH_FAILURE=1 composer "$@" || status=$?

    restore_webtrees_data

    return "${status}"
}
