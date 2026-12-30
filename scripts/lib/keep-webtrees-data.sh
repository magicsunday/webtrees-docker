# shellcheck shell=bash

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

    # A mount below data/ creates the directory before the package is
    # installed, so the parked one can lack the files that webtrees ships.
    local shipped
    for shipped in "${package}/data/"* "${package}/data/".[!.]*; do
        if [[ -f "${shipped}" && ! -e "${parked}/${shipped##*/}" ]]; then
            if ! cp "${shipped}" "${parked}/"; then
                # A part of a file would count as present in the next run.
                [[ -L "${parked}/${shipped##*/}" ]] || rm -f "${parked}/${shipped##*/}"
                printf 'data/ could not be put back, it stays in %s\n' "${parked}" >&2
                return 1
            fi
        fi
    done

    if ! rm -rf "${package}/data" || ! mkdir -p "${package}" || ! mv "${parked}" "${package}/data"; then
        printf 'data/ could not be put back, it stays in %s\n' "${parked}" >&2
        return 1
    fi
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
        printf '%s is left from an interrupted run. Make sure that no Composer runs any more, remove %s if it exists and move the parked folder to that path.\n' \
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

    if ! restore_webtrees_data && [[ "${status}" -eq 0 ]]; then
        status=1
    fi

    return "${status}"
}
