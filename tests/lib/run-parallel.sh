#!/usr/bin/env bash
#
# Runs commands at the same time. Prints the output of each command in one
# piece, in the order of the arguments.
#
# Usage:
#   ./tests/lib/run-parallel.sh <command>...
#
# Exit codes:
#   0  all commands succeeded
#   1  at least one command failed
#   143  the run was aborted by HUP, INT or TERM

set -o errexit -o nounset -o pipefail

logs=""
BASH_ENV="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null && pwd)/exit-on-interrupt.sh"
export BASH_ENV

# Stop the commands of an aborted run together with the processes they
# started. A command can end at the same moment, so a failed kill is no error.
# INT lets a script wait for its container before it cleans up. make would
# pass TERM on, and a second signal ends a script in its own clean-up.
cleanup() {
    local pid
    for pid in $(jobs -pr); do
        kill -INT -- "-$pid" 2>/dev/null || true
    done
    wait
    [[ -z "$logs" ]] || rm -rf -- "$logs"
}
trap cleanup EXIT
# A runner below make can get the signal of an abort twice as well.
trap 'trap "" HUP INT TERM; cleanup; trap - EXIT; exit 143' HUP INT TERM
# After the traps, so that no signal finds a directory that nothing removes.
logs=$(mktemp -d)

commands=("$@")
pids=()
# Job control gives each command a process group that cleanup can signal.
set -o monitor
for i in "${!commands[@]}"; do
    # A script starts `make ci-test &` with INT ignored, and bash cannot undo
    # that for its children. perl can, and unlike `env --default-signal` it
    # needs no GNU env. PERL_BADLANG keeps its locale warning out of the log.
    PERL_BADLANG=0 perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV or die "exec: $!\n"' \
        bash -c "${commands[$i]}" </dev/null >"$logs/$i.log" 2>&1 &
    pids+=("$!")
done
set +o monitor

failed=()
for i in "${!commands[@]}"; do
    wait "${pids[$i]}" || failed+=("${commands[$i]}")
    echo "── ${commands[$i]}"
    cat "$logs/$i.log"
done

if [ "${#failed[@]}" -gt 0 ]; then
    printf 'FAILED: %s\n' "${failed[@]}"
    exit 1
fi
