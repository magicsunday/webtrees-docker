#!/usr/bin/env bash
#
# Failure-path cases for the remaining drift checks and their parsers.
# tests/test-lockstep.sh runs it together with the other case files.

set -o errexit -o nounset -o pipefail

# shellcheck source=tests/lib/lockstep.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/lockstep.sh"

# ──────────────────────────────────────────────────────────────────────
# ci-alpine-lockstep — stray reference drift
# ──────────────────────────────────────────────────────────────────────
# `alpine:9.99` is guaranteed to differ from any real canonical pin so
# the test stays decoupled from the current ALPINE_BASE_IMAGE value.
echo "Setting up: stray alpine:9.99 reference in docs/customizing.md"
printf '\nalpine:9.99\n' >> "$worktree/docs/customizing.md"
assert_lockstep_fails \
    "ci-alpine-lockstep: stray alpine:9.99 reference fails the drift scan" \
    ci-alpine-lockstep \
    "Alpine pin drift detected"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-alpine-lockstep — malformed pin shape (X.Y.Z patch suffix)
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: ALPINE_BASE_IMAGE bumped to a patch-pinned alpine:3.23.4"
sed -i 's|^ALPINE_BASE_IMAGE.*$|ALPINE_BASE_IMAGE = "alpine:3.23.4"|' \
    "$worktree/installer/webtrees_installer/_alpine.py"
assert_lockstep_fails \
    "ci-alpine-lockstep: ALPINE_BASE_IMAGE='alpine:3.23.4' violates the minor-only pin policy" \
    ci-alpine-lockstep \
    "violates the minor-only pin policy"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-healthcheck-lockstep — start_period drift between root + installer template
# ──────────────────────────────────────────────────────────────────────
# Helper: rewrite a `start_period:` line that lives AFTER `nginx:` to a
# specified value (or blank it). The two-step (grep -n + sed range)
# anchors the substitution to the nginx-or-later region of the file so
# db/phpfpm start_period lines above it cannot be mutated even if a
# future canonical value collides with theirs.
#
# The pre/post-mutation hash assertion guards against the canonical
# value ever leaving the `[0-9]+s` shape (e.g. someone bumping to `1m`):
# the sed pattern would no-op silently and the failure-path test would
# falsely succeed via assert_lockstep_fails seeing no drift. Fail loud
# so the helper itself trips before the recipe is even invoked.
#
# Issue #141: the installer templates now consume a shared
# `nginx_healthcheck()` macro from `_compose_macros.j2`. Drift fixtures
# that previously mutated the template's inline `start_period:` now
# target the macro file via mutate_nginx_macro_start_period.
mutate_nginx_start_period() {
    local file=$1 new_value=$2
    local nginx_line
    nginx_line=$(grep -n '^    nginx:' "$file" | head -1 | cut -d: -f1)
    [ -n "$nginx_line" ] || {
        echo "FAIL: $file has no '    nginx:' anchor (indent changed?)"
        return 1
    }
    local before_hash after_hash
    before_hash=$(md5sum "$file" | awk '{print $1}')
    sed -i "${nginx_line},\$ s|\\(start_period:\\) [0-9]*s|\\1 ${new_value}|" "$file"
    after_hash=$(md5sum "$file" | awk '{print $1}')
    if [ "$before_hash" = "$after_hash" ]; then
        echo "FAIL: mutate_nginx_start_period made no change to $file" \
             "— canonical start_period value may have left the [0-9]+s shape;" \
             "update the sed pattern in this helper"
        return 1
    fi
}

# Counterpart for the shared installer-side macro. Walks from the
# `nginx_healthcheck` macro header to its `endmacro` terminator and
# replaces the start_period literal — the macro file carries one
# start_period that BOTH rendered templates inherit.
mutate_nginx_macro_start_period() {
    local file=$1 new_value=$2
    local before_hash after_hash
    before_hash=$(md5sum "$file" | awk '{print $1}')
    # Same anchored sed range the production lockstep uses
    # (`{%- macro nginx_healthcheck(` … `{%- endmacro -%}`) so a
    # stray comment containing the substring `macro nginx_healthcheck`
    # cannot shift either surface's range.
    sed -i "/{%- macro nginx_healthcheck(/,/{%- endmacro -%}/{s|\\(start_period:\\) [0-9]*s|\\1 ${new_value}|;}" "$file"
    after_hash=$(md5sum "$file" | awk '{print $1}')
    if [ "$before_hash" = "$after_hash" ]; then
        echo "FAIL: mutate_nginx_macro_start_period made no change to $file" \
             "— nginx_healthcheck macro may have moved or the value left the [0-9]+s shape"
        return 1
    fi
}

echo "Setting up: compose.yaml nginx start_period mutated to 99s"
mutate_nginx_start_period "$worktree/compose.yaml" "99s"
assert_lockstep_fails \
    "ci-healthcheck-lockstep: compose.yaml drift surfaces a clear error" \
    ci-healthcheck-lockstep \
    "start_period drift"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-healthcheck-lockstep — macro-side drift (both rendered templates
# inherit the same start_period, so a single mutation covers both)
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: _compose_macros.j2 nginx start_period mutated to 99s"
mutate_nginx_macro_start_period \
    "$worktree/installer/webtrees_installer/templates/_compose_macros.j2" "99s"
assert_lockstep_fails \
    "ci-healthcheck-lockstep: installer macro drift surfaces a clear error" \
    ci-healthcheck-lockstep \
    "start_period drift"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-healthcheck-lockstep — start_period missing entirely on one side
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: installer macro nginx start_period blanked"
# Blank the value (keep the key) so the file shape stays parseable and
# the failure is "not found", not a Jinja syntax error.
mutate_nginx_macro_start_period \
    "$worktree/installer/webtrees_installer/templates/_compose_macros.j2" ""
assert_lockstep_fails \
    "ci-healthcheck-lockstep: blank start_period in macro fails the lookup" \
    ci-healthcheck-lockstep \
    "start_period not found"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-healthcheck-lockstep — entire start_period line deleted from macro
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: installer macro nginx start_period line deleted entirely"
# A future refactor that drops the start_period: key altogether (vs the
# blanked-value case above) must still surface as `::error::start_period
# not found`, not a bash-pipefail abort with no annotation.
sed -i '/{%- macro nginx_healthcheck(/,/{%- endmacro -%}/{/start_period:/d;}' \
    "$worktree/installer/webtrees_installer/templates/_compose_macros.j2"
assert_lockstep_fails \
    "ci-healthcheck-lockstep: deleted start_period line in template fails the lookup" \
    ci-healthcheck-lockstep \
    "start_period not found"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-port-default-lockstep — default port drift in a mirror site
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: docs/env-vars.md APP_PORT default mutated from 28080 to 80"
# docs/env-vars.md is the exact site that drifted historically (see the
# recipe comment) — re-create the regression so the lockstep target
# proves it catches it now.
# shellcheck disable=SC2016  # markdown backticks are literal in the sed pattern
sed -i 's|compose default `28080`|compose default `80`|' \
    "$worktree/docs/env-vars.md"
assert_lockstep_fails \
    "ci-port-default-lockstep: docs/env-vars.md drift surfaces a clear error" \
    ci-port-default-lockstep \
    "docs/env-vars.md(default)"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-port-default-lockstep — fallback port drift in README
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: README.md fallback 28081 mutated"
# README is the only site that mentions both the default and the
# fallback port, so it is the canonical fallback mirror.
sed -i 's|28081|99999|g' "$worktree/README.md"
assert_lockstep_fails \
    "ci-port-default-lockstep: README.md fallback drift surfaces a clear error" \
    ci-port-default-lockstep \
    "README.md(fallback)"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-port-default-lockstep — parser fails when _DEFAULT_PORT is missing
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: flow.py _DEFAULT_PORT line stripped"
# Bypass the literal so the parser returns empty and trips its own
# `::error::` annotation rather than silently emitting empty values
# that would then make every mirror site falsely look drift-free.
sed -i 's|^_DEFAULT_PORT = 28080$|# _DEFAULT_PORT removed for test|' \
    "$worktree/installer/webtrees_installer/flow.py"
assert_lockstep_fails \
    "ci-port-default-lockstep: parser fails loud when _DEFAULT_PORT is missing" \
    ci-port-default-lockstep \
    "Could not parse _DEFAULT_PORT"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-port-default-lockstep — parser fails when _FALLBACK_PORT is missing
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: flow.py _FALLBACK_PORT line stripped"
# Parity with the _DEFAULT_PORT case — both error branches in
# scripts/lockstep/parse-port-defaults.sh must trip on a missing constant.
sed -i 's|^_FALLBACK_PORT = 28081$|# _FALLBACK_PORT removed for test|' \
    "$worktree/installer/webtrees_installer/flow.py"
assert_lockstep_fails \
    "ci-port-default-lockstep: parser fails loud when _FALLBACK_PORT is missing" \
    ci-port-default-lockstep \
    "Could not parse _FALLBACK_PORT"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-port-default-lockstep — default == fallback collapses semantics
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: flow.py _FALLBACK_PORT mutated to equal _DEFAULT_PORT"
# When the two constants share a value, flow.py:_resolve_port's
# `if port == _FALLBACK_PORT` branch silently never fires — the
# wizard would think it has a fallback when it doesn't. The parser
# now asserts they differ.
sed -i 's|^_FALLBACK_PORT = 28081$|_FALLBACK_PORT = 28080|' \
    "$worktree/installer/webtrees_installer/flow.py"
assert_lockstep_fails \
    "ci-port-default-lockstep: parser rejects _DEFAULT_PORT == _FALLBACK_PORT" \
    ci-port-default-lockstep \
    "_DEFAULT_PORT and _FALLBACK_PORT must differ"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# scripts/lockstep/parse-alpine-pin.sh — happy-path variants
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: parser fixture (canonical assignment)"
assert_parser_outputs \
    "parse-alpine-pin: canonical 'KEY = \"alpine:3.23\"'" \
    'ALPINE_BASE_IMAGE = "alpine:3.23"' \
    "alpine:3.23"
restore_worktree

echo "Setting up: parser fixture (Final[str] type annotation)"
assert_parser_outputs \
    "parse-alpine-pin: 'KEY: Final[str] = \"alpine:3.23\"'" \
    'ALPINE_BASE_IMAGE: Final[str] = "alpine:3.23"' \
    "alpine:3.23"
restore_worktree

echo "Setting up: parser fixture (indented + single quotes)"
assert_parser_outputs \
    "parse-alpine-pin: indented + single-quoted" \
    "    ALPINE_BASE_IMAGE = 'alpine:3.23'" \
    "alpine:3.23"
restore_worktree

echo "Setting up: parser fixture (inline comment with another alpine literal)"
# Verifies the sed extractor anchors on the RHS after `=`, not on any
# alpine literal that happens to appear later on the line (e.g. in a
# bump-history comment).
assert_parser_outputs \
    "parse-alpine-pin: inline comment with stray alpine literal is ignored" \
    'ALPINE_BASE_IMAGE = "alpine:3.23"  # was "alpine:9.99" before bump' \
    "alpine:3.23"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# scripts/lockstep/parse-alpine-pin.sh — parse-failure path
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: parser fixture (no ALPINE_BASE_IMAGE assignment)"
assert_parser_fails \
    "parse-alpine-pin: empty file fails with parse error" \
    "# no pin defined here" \
    "Could not parse ALPINE_BASE_IMAGE"
restore_worktree

echo "Setting up: parser fixture (unquoted RHS)"
assert_parser_fails \
    "parse-alpine-pin: unquoted RHS fails with parse error" \
    'ALPINE_BASE_IMAGE = alpine:3.23' \
    "Could not parse ALPINE_BASE_IMAGE"
restore_worktree

echo "Setting up: parser fixture (non-alpine quoted RHS)"
assert_parser_fails \
    "parse-alpine-pin: non-alpine image rejected" \
    'ALPINE_BASE_IMAGE = "debian:bookworm"' \
    "Could not parse ALPINE_BASE_IMAGE"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# scripts/lockstep/parse-mariadb-pin.sh — relative repo_root contract
# ──────────────────────────────────────────────────────────────────────
# scripts/lib/lockstep.sh — lockstep_init canonicalises repo_root
# ──────────────────────────────────────────────────────────────────────
# GH-151: lockstep_init cd's into repo_root and re-reads it via pwd so the
# global `repo_root` is ABSOLUTE. This is load-bearing for a RELATIVE `$1`,
# because consumers use `$repo_root` in two cwd-sensitive ways that a bare
# `cd` does NOT cover:
#   (a) `${repo_root}/…` file reads after the cd (e.g. parse-mariadb-pin.sh),
#   (b) docker bind mounts `-v ${repo_root}/dev` inside ci_run_jq, whose
#       source path docker resolves against the ORIGINAL cwd, not the cd'd one.
# Every production caller (the Make `lockstep` macro, check-mariadb.yml) passes
# an absolute root, so the bug is invisible there; these two cases pin the
# relative-arg contract by invoking from a different CWD with a relative root.
# Both go RED if the canonicalising `repo_root=$(pwd)` is dropped from
# lockstep_init.

# (a) file-read path — parse-mariadb-pin.sh reads `${repo_root}/installer/…`.
echo "Setting up: parse-mariadb-pin with a relative repo_root arg from a different CWD"
mariadb_name="lockstep_init: relative root resolves a \${repo_root}/… file read (parse-mariadb-pin)"
mariadb_abs=$(cd "$worktree" && ./scripts/lockstep/parse-mariadb-pin.sh 2>/dev/null) || true
mariadb_rel=$(cd "$worktree_parent" && ./lockstep/scripts/lockstep/parse-mariadb-pin.sh lockstep 2>/dev/null) || true
if [ -n "$mariadb_abs" ] && [ "$mariadb_rel" = "$mariadb_abs" ]; then
    echo "PASS  $mariadb_name"
    pass=$((pass + 1))
    results+=("PASS  $mariadb_name")
else
    echo "FAIL  $mariadb_name: absolute='$mariadb_abs' relative='$mariadb_rel' (expected equal and non-empty)"
    fail=$((fail + 1))
    results+=("FAIL  $mariadb_name")
fi
restore_worktree

# (a') CDPATH hardening — lockstep_init does `cd "$repo_root" >/dev/null`, so an
# exported CDPATH that resolves the relative arg cannot echo the resolved path
# onto a parser's single-value stdout. Exporting `CDPATH=.` makes `cd lockstep`
# resolve via CDPATH (and, without the redirect, print the path). RED if the
# `>/dev/null` is dropped: stdout would carry the echoed path before the pin.
echo "Setting up: parse-mariadb-pin with CDPATH exported (stdout must stay clean)"
cdpath_name="lockstep_init: exported CDPATH does not pollute a parser's stdout (parse-mariadb-pin)"
cdpath_ref=$(cd "$worktree" && ./scripts/lockstep/parse-mariadb-pin.sh 2>/dev/null) || true
cdpath_out=$(cd "$worktree_parent" && CDPATH=. ./lockstep/scripts/lockstep/parse-mariadb-pin.sh lockstep 2>/dev/null) || true
if [ -n "$cdpath_ref" ] && [ "$cdpath_out" = "$cdpath_ref" ]; then
    echo "PASS  $cdpath_name"
    pass=$((pass + 1))
    results+=("PASS  $cdpath_name")
else
    echo "FAIL  $cdpath_name: clean='$cdpath_ref' with-CDPATH='$cdpath_out' (expected equal, single value)"
    fail=$((fail + 1))
    results+=("FAIL  $cdpath_name")
fi
restore_worktree

# (b) docker-mount path — a jq consumer mounts `-v ${repo_root}/dev`.
# check-versions-latest-semver-max.sh is the cheapest jq consumer (no clone,
# no render). Run it with a relative root from the parent dir; without
# canonicalisation the docker mount source resolves to <parent>/lockstep/dev
# from the cd'd cwd, fails, and the recipe exits non-zero.
echo "Setting up: jq-consumer (ci-versions-latest-semver-max) with a relative repo_root arg from a different CWD"
jqroot_name="lockstep_init: relative root resolves the ci_run_jq docker mount (jq consumer)"
set +e
jqroot_out=$(cd "$worktree_parent" && ./lockstep/scripts/lockstep/check-versions-latest-semver-max.sh lockstep 2>&1)
jqroot_code=$?
set -e
if [ "$jqroot_code" -eq 0 ]; then
    echo "PASS  $jqroot_name"
    pass=$((pass + 1))
    results+=("PASS  $jqroot_name")
else
    echo "FAIL  $jqroot_name: exited $jqroot_code (expected 0)"
    printf '%s\n' "$jqroot_out" | tail -5 | sed 's/^/        /'
    fail=$((fail + 1))
    results+=("FAIL  $jqroot_name")
fi
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-tls-verify-lockstep (issue #128)
# ──────────────────────────────────────────────────────────────────────

# Inject a representative TLS bypass into a real executable file and
# assert the lockstep flags it. scripts/build/install-application.sh is
# chosen as the injection target because it already shells out — a
# bypass landing there in a real refactor is the exact scenario the
# lockstep guards against.
echo "Setting up: inject 'curl --insecure' into scripts/build/install-application.sh"
printf '\n# pretend bypass injected by ci-tls-verify-lockstep failure-path test\ncurl --insecure https://example.com\n' \
    >> "$worktree/scripts/build/install-application.sh"
assert_lockstep_fails \
    "ci-tls-verify-lockstep: curl --insecure flagged" \
    "ci-tls-verify-lockstep" \
    "TLS-verify bypass detected"
restore_worktree

# verify=False (Python requests / urllib3 idiom).
echo "Setting up: inject 'verify=False' into a Python module"
printf '\n# pretend bypass\n_resp = requests.get("https://example.com", verify=False)\n' \
    >> "$worktree/installer/webtrees_installer/_progress.py"
assert_lockstep_fails \
    "ci-tls-verify-lockstep: verify=False flagged" \
    "ci-tls-verify-lockstep" \
    "TLS-verify bypass detected"
restore_worktree

# composer secure-http false.
echo "Setting up: inject 'composer config secure-http false'"
printf '\n# pretend bypass\ncomposer config secure-http false\n' \
    >> "$worktree/scripts/build/install-application.sh"
assert_lockstep_fails \
    "ci-tls-verify-lockstep: composer secure-http false flagged" \
    "ci-tls-verify-lockstep" \
    "TLS-verify bypass detected"
restore_worktree

# curl short alias `-k` (and combined flags like -kfsSL). The short
# form is what hand-typed troubleshooting most often produces.
echo "Setting up: inject 'curl -kfsSL' combined-flags form"
printf '\n# pretend bypass\ncurl -kfsSL https://example.com\n' \
    >> "$worktree/scripts/build/install-application.sh"
assert_lockstep_fails \
    "ci-tls-verify-lockstep: curl -kfsSL combined-flags flagged" \
    "ci-tls-verify-lockstep" \
    "TLS-verify bypass detected"
restore_worktree

# git -c http.sslVerify=false (the form git docs treat as equivalent
# to GIT_SSL_NO_VERIFY=1).
echo "Setting up: inject 'git -c http.sslVerify=false'"
printf '\n# pretend bypass\ngit -c http.sslVerify=false clone https://example.com\n' \
    >> "$worktree/scripts/build/install-application.sh"
assert_lockstep_fails \
    "ci-tls-verify-lockstep: http.sslVerify=false flagged" \
    "ci-tls-verify-lockstep" \
    "TLS-verify bypass detected"
restore_worktree

# Node.js env-var bypass (workflows that publish to npm registries
# under self-signed CAs occasionally reach for this).
echo "Setting up: inject 'NODE_TLS_REJECT_UNAUTHORIZED=0'"
printf '\nNODE_TLS_REJECT_UNAUTHORIZED=0\n' \
    >> "$worktree/scripts/build/install-application.sh"
assert_lockstep_fails \
    "ci-tls-verify-lockstep: NODE_TLS_REJECT_UNAUTHORIZED=0 flagged" \
    "ci-tls-verify-lockstep" \
    "TLS-verify bypass detected"
restore_worktree

# YAML/JSON-quoted form: `args: ["--insecure"]`. The boundary set
# must accept `"` adjacent to the flag.
echo "Setting up: inject YAML-quoted '--insecure' in a workflow"
printf '\n# pretend workflow step\nargs: ["--insecure"]\n' \
    >> "$worktree/.github/workflows/build.yml"
assert_lockstep_fails \
    "ci-tls-verify-lockstep: YAML-quoted --insecure flagged" \
    "ci-tls-verify-lockstep" \
    "TLS-verify bypass detected"
restore_worktree

# Shell statement-separator boundary: `curl -k;next` or
# `curl --insecure|tee` must flag. A scripting habit of compressing
# one-liners is the realistic regression vector.
echo "Setting up: inject 'curl -k;next' shell-separator form"
printf '\n# pretend bypass\ncurl -k;tee /tmp/x\n' \
    >> "$worktree/scripts/build/install-application.sh"
assert_lockstep_fails \
    "ci-tls-verify-lockstep: curl -k;next (semicolon boundary) flagged" \
    "ci-tls-verify-lockstep" \
    "TLS-verify bypass detected"
restore_worktree

# Negative control: near-miss strings (`--insecure-flag-help`,
# `verify_email_address`, `fsSL` without `-k`) must NOT flag. Catches
# a future regex broadening that drops the boundary anchor.
echo "Setting up: inject near-miss strings that must NOT flag"
printf '\n# Documentation: handles --insecure-related corner cases\nverify_email_address = True\ncurl -fsSL https://example.com\n' \
    >> "$worktree/scripts/build/install-application.sh"
assert_lockstep_passes \
    "ci-tls-verify-lockstep: near-miss strings pass cleanly" \
    "ci-tls-verify-lockstep"
restore_worktree

# Negative control: word-boundary on `\bcurl`. `mycurl -k` /
# `_curl -k` / `xcurl -k` must NOT flag — they are not invocations of
# curl, only identifier substrings.
echo "Setting up: inject 'mycurl -k' word-boundary near-miss"
printf '\n# pretend a wrapper script is named mycurl\nmycurl -k https://example.com\nxcurl -kfsSL https://example.com\n' \
    >> "$worktree/scripts/build/install-application.sh"
assert_lockstep_passes \
    "ci-tls-verify-lockstep: mycurl/xcurl prefix-substring passes cleanly" \
    "ci-tls-verify-lockstep"
restore_worktree

# Negative control: `curl -K config.txt` (curl's --config short alias,
# uppercase K) must NOT flag — the deny-pattern requires lowercase k.
echo "Setting up: inject 'curl -K' (curl --config uppercase alias)"
printf '\ncurl -K /tmp/curl.config\ncurl -K config.txt https://example.com\n' \
    >> "$worktree/scripts/build/install-application.sh"
assert_lockstep_passes \
    "ci-tls-verify-lockstep: curl -K (uppercase, --config alias) passes" \
    "ci-tls-verify-lockstep"
restore_worktree

# Positive control: HEAD's lockstep state passes cleanly with no
# injection. Catches a future deny-list overhaul that accidentally
# matches the unchanged executable corpus.
assert_lockstep_passes \
    "ci-tls-verify-lockstep: clean tree passes" \
    "ci-tls-verify-lockstep"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-diy-env-vars-lockstep (issue #126)
# ──────────────────────────────────────────────────────────────────────

# Inject a bogus env-var name into docs/diy.md and assert the
# lockstep flags it as missing from docs/env-vars.md. Picks
# `WEBTREES_BOGUS_VAR` because it follows the screaming-snake
# convention the deny-regex matches and clearly does not exist in
# the authoritative table.
echo "Setting up: inject 'WEBTREES_BOGUS_VAR' into docs/diy.md"
# Backticks inside the single-quoted printf are intentional markdown
# inline-code delimiters that the lockstep regex matches on.
# shellcheck disable=SC2016
printf '\nA new optional knob: `WEBTREES_BOGUS_VAR` (not real).\n' \
    >> "$worktree/docs/diy.md"
assert_lockstep_fails \
    "ci-diy-env-vars-lockstep: undocumented var flagged" \
    "ci-diy-env-vars-lockstep" \
    "WEBTREES_BOGUS_VAR"
restore_worktree

# Positive control: clean tree passes (catches a future regex
# weakening that drops all matches).
assert_lockstep_passes \
    "ci-diy-env-vars-lockstep: clean tree passes" \
    "ci-diy-env-vars-lockstep"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-notify-needs-lockstep (issue #154)
# ──────────────────────────────────────────────────────────────────────

# Append a new top-level build.yml job that is NOT in notify-on-failure's
# needs: list — the exact drift the check guards (a build job added
# without wiring it into the failure-notification fan-in). The job is a
# minimal valid stanza placed after notify-on-failure; the check parses
# job keys + the inline needs: array, so it does not depend on full-YAML
# validity of the injected block.
echo "Setting up: inject an unwired top-level job into build.yml"
printf '\n    bogus-job:\n        runs-on: ubuntu-latest\n        steps:\n            - run: "true"\n' \
    >> "$worktree/.github/workflows/build.yml"
assert_lockstep_fails \
    "ci-notify-needs-lockstep: unwired build job flagged" \
    "ci-notify-needs-lockstep" \
    "bogus-job"
restore_worktree

# Positive control: the unmodified workflow passes (catches a future
# parser weakening that drops all job names and vacuously passes).
assert_lockstep_passes \
    "ci-notify-needs-lockstep: clean tree passes" \
    "ci-notify-needs-lockstep"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-cron-poll-perms-lockstep
# ──────────────────────────────────────────────────────────────────────

# Drop one write scope (actions: write) from a caller's top-level
# permissions block — the exact regression GH-140 shipped: a
# cron-docker-hub-poll.yml caller that no longer grants what the
# reusable's jobs need, so the run is rejected at startup. The reusable
# is the single source of truth; removing the caller's grant must surface
# the missing scope by name.
echo "Setting up: strip 'actions: write' from check-alpine.yml top-level permissions"
sed -i '/^    actions: write$/d' "$worktree/.github/workflows/check-alpine.yml"
assert_lockstep_fails \
    "ci-cron-poll-perms-lockstep: under-granting caller flagged" \
    "ci-cron-poll-perms-lockstep" \
    "actions: write"
restore_worktree

# Positive control: the unmodified callers pass (catches a future parser
# weakening that drops the required set and vacuously passes).
assert_lockstep_passes \
    "ci-cron-poll-perms-lockstep: clean tree passes" \
    "ci-cron-poll-perms-lockstep"
restore_worktree

# Parser tolerates a trailing inline comment on a grant line (a #182
# review finding): `actions: write  # note` is valid YAML and must still
# register the scope, else the check would false-fail the caller. Without
# the `(#.*)?$` tolerance the commented line is missed and the caller
# reads as under-granting.
echo "Setting up: append an inline comment to check-nginx.yml's actions: write"
sed -i 's/^    actions: write$/    actions: write  # inline note/' \
    "$worktree/.github/workflows/check-nginx.yml"
assert_lockstep_passes \
    "ci-cron-poll-perms-lockstep: inline comment on a grant still parses" \
    "ci-cron-poll-perms-lockstep"
restore_worktree

# Negative control (a #183 review finding): `write#note` with NO space
# before the `#` is a single YAML scalar `"write#note"`, NOT a write
# grant — the workflow would fail at startup. The parser must require a
# space before an inline comment, so this must be flagged as
# under-granting, not silently accepted.
echo "Setting up: append an invalid inline comment (no space) to check-nginx.yml's actions: write"
sed -i 's/^    actions: write$/    actions: write#invalid/' \
    "$worktree/.github/workflows/check-nginx.yml"
assert_lockstep_fails \
    "ci-cron-poll-perms-lockstep: space-less '#' is a scalar, not a grant" \
    "ci-cron-poll-perms-lockstep" \
    "actions: write"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-cache-ignore-error-lockstep (GH-187)
# ──────────────────────────────────────────────────────────────────────

# Append an indented `cache-to: type=gha` entry WITHOUT ignore-error=true
# — the exact regression the check guards: a build step (existing or
# newly added) whose cache export would turn a backend 5xx into a hard
# build failure. The grep-based check matches on the key shape, not full
# YAML validity, so a bare appended line is a faithful stand-in.
echo "Setting up: inject a 'cache-to: type=gha' entry missing ignore-error=true"
printf '\n                  cache-to: type=gha,mode=max,scope=bogus\n' \
    >> "$worktree/.github/workflows/build.yml"
assert_lockstep_fails \
    "ci-cache-ignore-error-lockstep: cache-to without ignore-error=true flagged" \
    "ci-cache-ignore-error-lockstep" \
    "missing 'ignore-error=true'"
restore_worktree

# Positive control: the unmodified workflow passes (catches a future
# parser weakening that finds zero entries and vacuously passes).
assert_lockstep_passes \
    "ci-cache-ignore-error-lockstep: clean tree passes" \
    "ci-cache-ignore-error-lockstep"
restore_worktree

# Negative control: a PROSE mention of `cache-to: type=gha` in a comment
# (the canonical doc block in build.yml is exactly this) must NOT be
# counted — otherwise the documentation would trip its own guard. The
# leading-whitespace-then-key anchor excludes the `# … ` comment form.
echo "Setting up: inject a comment mentioning 'cache-to: type=gha' (must NOT flag)"
printf '\n                  # see cache-to: type=gha note above\n' \
    >> "$worktree/.github/workflows/build.yml"
assert_lockstep_passes \
    "ci-cache-ignore-error-lockstep: prose mention not counted" \
    "ci-cache-ignore-error-lockstep"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-compose-chains-lockstep
# ──────────────────────────────────────────────────────────────────────

# The Traefik overlay configures phpMyAdmin and leaves its image to another
# overlay. The note goes as well, because the error of a variant starts with
# the text of the chain.
sed -i \
    -e '/Add :compose\.modules\.yaml/d' \
    -e 's/^#COMPOSE_FILE=compose\.yaml:compose\.pma\.yaml:compose\.traefik\.yaml$/#COMPOSE_FILE=compose.yaml:compose.traefik.yaml/' \
    "$worktree/.env.dist"
assert_lockstep_fails \
    "ci-compose-chains-lockstep: chain without the phpMyAdmin overlay flagged" \
    "ci-compose-chains-lockstep" \
    "::error::Docker Compose rejects the chain documented in .env.dist: compose.yaml:compose.traefik.yaml"
restore_worktree

# The last chain has two notes, each of them is a variant.
for overlay in publish external; do
    sed -i "/^# 4\\./,\$s/Add :compose\\.$overlay\\.yaml/Add :compose.absent.yaml/" "$worktree/.env.dist"
    assert_lockstep_fails \
        "ci-compose-chains-lockstep: absent overlay in place of the $overlay note flagged" \
        "ci-compose-chains-lockstep" \
        "compose.traefik.yaml:compose.absent.yaml"
    restore_worktree
done

# shellcheck disable=SC2016  # the variable is for Docker Compose
printf '\nx-probe: ${MARIADB_HOST:?}\n' >>"$worktree/compose.modules.yaml"
assert_lockstep_fails \
    "ci-compose-chains-lockstep: database host required without the external overlay flagged" \
    "ci-compose-chains-lockstep" \
    "::error::Docker Compose rejects the chain documented in .env.dist: compose.yaml:compose.publish.yaml:compose.modules.yaml"
restore_worktree

sed -i '/^#COMPOSE_FILE=/d' "$worktree/.env.dist"
assert_lockstep_fails \
    "ci-compose-chains-lockstep: .env.dist without a documented chain flagged" \
    "ci-compose-chains-lockstep" \
    "::error::.env.dist documents no COMPOSE_FILE chain"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-remote-adds-lockstep
# ──────────────────────────────────────────────────────────────────────

for dockerfile in Dockerfile installer/Dockerfile; do
    printf 'ADD \\\n    https://example.org/probe /probe\n' >>"$worktree/$dockerfile"
    assert_lockstep_fails \
        "ci-remote-adds-lockstep: remote file without a checksum in $dockerfile flagged" \
        "ci-remote-adds-lockstep" \
        "https://example.org/probe"
    restore_worktree
done

sed -i 's/\(--checksum=sha256:[0-9a-f]*\)[0-9a-f] /\1 /' "$worktree/Dockerfile"
assert_lockstep_fails \
    "ci-remote-adds-lockstep: shortened digest flagged" \
    "ci-remote-adds-lockstep" \
    "::error::A Dockerfile adds a remote file without a SHA-256 checksum"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-prereqs
# ──────────────────────────────────────────────────────────────────────

mkdir "$worktree_parent/bin"
# shellcheck disable=SC2016  # the variable is for the stub
printf '#!/bin/sh\n[ "$1" != compose ]\n' >"$worktree_parent/bin/docker"
chmod +x "$worktree_parent/bin/docker"
PATH="$worktree_parent/bin:$PATH" assert_lockstep_fails \
    "ci-prereqs: docker without the Compose plugin flagged" \
    "ci-prereqs" \
    "::error::the Docker Compose plugin is missing"

# ──────────────────────────────────────────────────────────────────────
# ci-portainer-templates-lockstep
# ──────────────────────────────────────────────────────────────────────
#
# The render-path tests (mutated-drift + clean-pass) are intentionally
# omitted here. Each case invokes the full renderer (docker run
# python:3.13-slim + pip install + jinja render, ~60–90 s) and two
# cases push the overall test-lockstep wall-clock past the harness
# budget (observed Exit 137 = SIGKILL). The lockstep itself runs every
# CI invocation via `ci-test`, so actual drift between committed
# templates/portainer/ files and the Jinja sources fails CI loudly.
#
# What IS exercised here: the CHECK_PORTAINER_TEMPLATES=0 offline
# escape hatch. It short-circuits before any docker invocation
# (~10 ms), and a regression that renames the env var, flips the
# default, or moves the guard below the docker block would break
# offline CI lanes silently. That branch has no production gate, so
# this cheap test pins the contract in place.

CHECK_PORTAINER_TEMPLATES=0 assert_lockstep_passes \
    "ci-portainer-templates-lockstep: CHECK_PORTAINER_TEMPLATES=0 short-circuits" \
    "ci-portainer-templates-lockstep" \
    "CHECK_PORTAINER_TEMPLATES=0 — skipping portainer-templates lockstep"
restore_worktree
