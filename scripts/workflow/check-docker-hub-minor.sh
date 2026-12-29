#!/usr/bin/env bash
# Reads the tag list of Docker Hub's `library/<REPO_NAME>` from the
# registry, filters the tags to a caller-supplied regex shape,
# optionally applies a stable-only post-filter, self-tests that the
# caller's `PINNED_MINOR` appears in the list, and prints the
# sorted-unique candidate minors to stdout.
#
# The registry answers with every tag in one request. The listing API
# of hub.docker.com refuses an anonymous client the later pages of a
# repository with many tags.
#
# Shared by the PHP, MariaDB and nginx checks. Each differs only by
# repo, regex and (optional) stable-minor policy.
#
# Required env vars:
#   REPO_NAME      Docker Hub repo under `library/` (e.g. `mariadb`,
#                  `nginx`, `php`).
#   REGEX          ERE pattern a tag must match (e.g.
#                  `^[0-9]+\.[0-9]+$` for `X.Y` minors). Anchored
#                  matches are highly recommended, an unanchored
#                  pattern would let patch-pinned variants slip
#                  through.
#   PINNED_MINOR   The minor currently pinned by the consumer
#                  (e.g. `11.8` for MariaDB, `1.30` for nginx). The
#                  self-test asserts this value appears in the
#                  filtered + post-filtered listing so a green run
#                  cannot silently scan nothing.
#
# Optional env vars:
#   STRIP_SUFFIX   sed pattern stripped from each tag before
#                  comparison (e.g. `-alpine$` for nginx,
#                  `-fpm-alpine$` for PHP). Applied AFTER the regex
#                  filter so the anchored regex still pins the shape.
#   EVEN_MINORS_ONLY  Set to `1` to retain only even minors (X.0,
#                  X.2, X.4, …). Used by nginx, where odd minors are
#                  the mainline channel and project policy is to
#                  track only the stable even-minor branch.
#   ALLOW_MISSING_PIN  Set to `1` to downgrade the pin self-test
#                  from a hard `::error::` exit-1 to a `::notice::`
#                  exit-0. Use this when the caller's `PINNED_MINOR`
#                  is allowed to LEAD upstream — e.g. the PHP scan
#                  derives it from `max(versions.json)` which can be
#                  seeded ahead of Docker Hub for a planned future
#                  release. Default (unset) keeps the strict
#                  fail-loud behaviour for callers whose pin is
#                  canonical (MariaDB, nginx).
#
# Stdout: sorted-unique list of candidate minors, newline-separated.
# Exit codes:
#   0  Tag list read and pinned minor validated.
#   1  The tag list could not be read to its end, or the pinned minor
#      is not in the filtered list.

set -euo pipefail

: "${REPO_NAME:?REPO_NAME env var is required}"
: "${REGEX:?REGEX env var is required}"
: "${PINNED_MINOR:?PINNED_MINOR env var is required}"

# --max-time caps DNS + TCP + TLS + body per attempt, so a hanging
# registry cannot use up the job's timeout-minutes.
fetch() {
    curl -sf --retry 3 --max-time 60 "$@"
}

token=$(fetch "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/${REPO_NAME}:pull" \
    | jq -r '.token // empty') || token=""
if [ -z "$token" ]; then
    echo "::error::No pull token for library/${REPO_NAME} from auth.docker.io" >&2
    exit 1
fi

headers=$(mktemp)
trap 'rm -f "$headers"' EXIT
listing=$(fetch -D "$headers" -H "Authorization: Bearer ${token}" \
    "https://registry-1.docker.io/v2/library/${REPO_NAME}/tags/list") || {
    echo "::error::The tag list of library/${REPO_NAME} could not be read" >&2
    exit 1
}
# A `link` header announces a further page. A part of the list must not
# count as the list.
if grep -qi '^link:' "$headers"; then
    echo "::error::The tag list of library/${REPO_NAME} is incomplete, the registry split it into pages" >&2
    exit 1
fi
all_tags=$(jq -r '.tags[]?' <<<"$listing")

# Apply the caller's regex shape filter. `|| true` swallows grep's
# no-match exit so `set -e` + `pipefail` don't abort before the
# self-check can fire.
filtered=$(printf '%s' "$all_tags" \
    | { grep -E "$REGEX" || true; })

# Optional suffix strip (e.g. `-alpine` for nginx so the result
# compares directly against `.nginx_base`).
if [ -n "${STRIP_SUFFIX:-}" ]; then
    filtered=$(printf '%s\n' "$filtered" | sed "s/${STRIP_SUFFIX}//")
fi

# Optional even-minors policy filter (nginx stable channel).
if [ "${EVEN_MINORS_ONLY:-0}" = "1" ]; then
    filtered=$(printf '%s\n' "$filtered" | awk -F. '$2 % 2 == 0')
fi

available=$(printf '%s\n' "$filtered" | sort -uV)

# Self-test: the pinned minor MUST appear in the list. If it doesn't,
# the filter or the answer silently dropped it and a green run scanned
# nothing, so fail loud.
# Exception: callers that derive PINNED_MINOR from a forward-looking
# source (e.g. PHP's `max(versions.json)` which is allowed to lead
# upstream during seed-a-future-version workflows) set
# ALLOW_MISSING_PIN=1 and accept a quiet `::notice::` instead. The
# downgrade requires `available` to be NON-empty so it cannot mask
# a filter-regression / empty-listing scenario as a benign
# leading-pin notice — an empty listing is always a strict failure
# because a forward-seeded pin is only legitimately missing from a
# listing that contains at least one other version.
# `grep <<<"$haystack"` (here-string) instead of `printf | grep`
# pipeline so `grep -q` short-circuiting on first match cannot
# SIGPIPE the upstream printf, which would propagate via pipefail
# and be silently swallowed by the `if !` shape. AGENTS.md
# documents this trap.
if ! grep -qFx "$PINNED_MINOR" <<<"$available"; then
    if [ "${ALLOW_MISSING_PIN:-0}" = "1" ] && [ -n "$available" ]; then
        echo "::notice::Pinned ${REPO_NAME} minor ${PINNED_MINOR} not yet in the Docker Hub tag listing (ALLOW_MISSING_PIN=1 — likely a forward-seeded pin awaiting upstream)" >&2
        printf '%s\n' "$available"
        exit 0
    fi
    echo "::error::Pinned ${REPO_NAME} minor ${PINNED_MINOR} not found in the Docker Hub tag listing. Likely causes: the tag shape of REGEX changed or the answer has another schema. If using EVEN_MINORS_ONLY, check the pin is in the stable channel." >&2
    exit 1
fi

printf '%s\n' "$available"
