#!/usr/bin/env bash
# Stands in for `date` in the tests of the script `webtrees`. A stand-in for docker
# answers so fast that the real time would give two backups the same name, so each
# call counts one second further. With SAME_SECOND set the clock stands still.

if [[ $# -ne 1 || "$1" != +%Y-%m-%d-%H%M%S ]]; then
    echo "date stand-in: unsupported arguments: $*" >&2
    exit 1
fi

[[ -n "${SAME_SECOND:-}" ]] || echo $(($(cat /tmp/clock 2>/dev/null || echo 100000) + 1)) > /tmp/clock
echo "2026-01-01-$(cat /tmp/clock)"
