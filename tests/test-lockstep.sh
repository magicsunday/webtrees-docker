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

cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null
exec ./tests/lib/run-parallel.sh tests/lockstep/*.sh
