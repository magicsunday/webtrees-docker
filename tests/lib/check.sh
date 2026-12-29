#!/usr/bin/env bash
# Sourced by the checks that run inside a container.
#
#   check <description> <command> [<argument>...]
#
# Reports whether the command succeeds and remembers a failure in $fail, with
# which the caller ends. $LAYOUT names the case when a test repeats its checks.
# /tmp/out, or the file that $OUT names, holds the output of the program under test,
# if the test keeps it. A test that runs on the host names a file of its own.

fail=0

check() {
    if "${@:2}"; then
        echo "PASS  ${LAYOUT:+$LAYOUT: }$1"
        return
    fi

    echo "FAIL  ${LAYOUT:+$LAYOUT: }$1" >&2
    if [[ -f "${OUT:-/tmp/out}" ]]; then
        head -5 "${OUT:-/tmp/out}" >&2
    fi
    # shellcheck disable=SC2034 # The caller ends with it.
    fail=1
}
