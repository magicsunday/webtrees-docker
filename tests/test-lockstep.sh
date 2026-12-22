#!/usr/bin/env bash
#
# Failure-path tests for the Make `ci-*-lockstep` drift checks. Each case
# changes a file in a throwaway checkout to inject a known violation, then
# asserts that the relevant make target exits non-zero with the expected
# `::error::` annotation.
#
# The cases are in tests/lockstep/. The files run at the same time, each in
# a checkout of its own, and can also be started alone.
#
# Usage:
#   ./tests/test-lockstep.sh
#
# Exit codes:
#   0  all tests passed
#   1  at least one test failed

set -o errexit -o nounset -o pipefail

case_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null && pwd)/lockstep"
logs=$(mktemp -d)

# Stop the case files of an aborted suite together with the checks they run.
# A case file can end at the same moment, so a failed kill is no error.
cleanup() {
    local pid
    for pid in $(jobs -pr); do
        kill -- "-$pid" 2>/dev/null || true
    done
    wait
    rm -rf -- "$logs"
}
trap cleanup EXIT

case_files=("$case_dir"/*.sh)
pids=()
# Job control gives each case file a process group that cleanup can signal.
set -o monitor
for case_file in "${case_files[@]}"; do
    "$case_file" </dev/null >"$logs/$(basename "$case_file").log" 2>&1 &
    pids+=("$!")
done
set +o monitor

failed=()
for i in "${!case_files[@]}"; do
    name=$(basename "${case_files[$i]}")
    wait "${pids[$i]}" || failed+=("$name")
    echo "── $name"
    cat "$logs/$name.log"
done

if [ "${#failed[@]}" -gt 0 ]; then
    echo "FAILED: ${failed[*]}"
    exit 1
fi
