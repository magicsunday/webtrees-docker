#!/usr/bin/env bash
#
# Failure-path cases for the remaining drift checks and their parsers.
# tests/test-lockstep.sh runs it together with the other case files.

set -o errexit -o nounset -o pipefail

# shellcheck source=tests/lib/lockstep.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/lockstep.sh"

# ──────────────────────────────────────────────────────────────────────
# ci-port-default-lockstep — default port drift in a mirror site
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: install without a default port"
# shellcheck disable=SC2016  # the variable is literal text of install
sed -i 's|^readonly PORT_HTTPS=.*|readonly PORT_HTTPS=|' "$worktree/install"
assert_lockstep_fails \
    "ci-port-default-lockstep: fails when install names no default port" \
    ci-port-default-lockstep \
    "Could not read PORT_HTTPS from install"
restore_worktree

echo "Setting up: docs/env-vars.md APP_PORT default mutated from 28443 to 80"
# docs/env-vars.md is the exact site that drifted historically (see the
# recipe comment) — re-create the regression so the lockstep target
# proves it catches it now.
# shellcheck disable=SC2016  # markdown backticks are literal in the sed pattern
sed -i 's|compose default `28443`|compose default `80`|; s|28443|80|g' \
    "$worktree/docs/env-vars.md"
assert_lockstep_fails \
    "ci-port-default-lockstep: docs/env-vars.md drift surfaces a clear error" \
    ci-port-default-lockstep \
    "docs/env-vars.md(28443)"
restore_worktree

echo "Setting up: the default port stays in the comment only"
sed -i 's|APP_PORT:-28443}|APP_PORT:-443}|' "$worktree/compose.selfsigned.yaml"
assert_lockstep_fails \
    "ci-port-default-lockstep: a comment does not satisfy a compose file" \
    ci-port-default-lockstep \
    "compose.selfsigned.yaml(28443)"
restore_worktree

echo "Setting up: the default port stays in a trailing comment only"
sed -i 's|APP_PORT:-28443}\(.*\)$|APP_PORT:-443}\1 # 28443|' "$worktree/compose.selfsigned.yaml"
assert_lockstep_fails \
    "ci-port-default-lockstep: a trailing comment does not satisfy a compose file" \
    ci-port-default-lockstep \
    "compose.selfsigned.yaml(28443)"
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

# (a) file-read path — parse-mariadb-pin.sh reads `${repo_root}/…`.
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

# The scripts without a file extension are executable files too.
for script in install webtrees scripts/configuration; do
    echo "Setting up: inject 'curl --insecure' into $script"
    printf '\n# pretend bypass\ncurl --insecure https://example.com\n' >> "$worktree/$script"
    assert_lockstep_fails \
        "ci-tls-verify-lockstep: bypass in $script flagged" \
        "ci-tls-verify-lockstep" \
        "TLS-verify bypass detected"
    restore_worktree
done

# verify=False (Python requests / urllib3 idiom).
echo "Setting up: inject 'verify=False' into a Python module"
printf '\n# pretend bypass\n_resp = requests.get("https://example.com", verify=False)\n' \
    >> "$worktree/scripts/bump/bump-nginx.py"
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

# The short flag counts behind another option too.
echo "Setting up: inject 'curl -fsSL -k' into scripts/build/install-application.sh"
printf '\n# pretend bypass\ncurl -fsSL -k https://example.com\n' \
    >> "$worktree/scripts/build/install-application.sh"
assert_lockstep_fails \
    "ci-tls-verify-lockstep: curl -k behind another option flagged" \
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

# Drop one write scope (issues: write) from a caller's top-level
# permissions block — the exact regression GH-140 shipped: a
# cron-docker-hub-poll.yml caller that no longer grants what the
# reusable's jobs need, so the run is rejected at startup. The reusable
# is the single source of truth; removing the caller's grant must surface
# the missing scope by name.
echo "Setting up: strip 'issues: write' from check-nginx.yml top-level permissions"
sed -i '/^    issues: write$/d' "$worktree/.github/workflows/check-nginx.yml"
assert_lockstep_fails \
    "ci-cron-poll-perms-lockstep: under-granting caller flagged" \
    "ci-cron-poll-perms-lockstep" \
    "issues: write"
restore_worktree

# Positive control: the unmodified callers pass (catches a future parser
# weakening that drops the required set and vacuously passes).
assert_lockstep_passes \
    "ci-cron-poll-perms-lockstep: clean tree passes" \
    "ci-cron-poll-perms-lockstep"
restore_worktree

# A caller written with the other local reference form is checked as well.
echo "Setting up: a './' caller in check-nginx.yml without 'issues: write'"
sed -i 's|uses: \$/.github/workflows/cron-docker-hub-poll.yml|uses: ./.github/workflows/cron-docker-hub-poll.yml|' \
    "$worktree/.github/workflows/check-nginx.yml"
grep -qF 'uses: ./.github/workflows/cron-docker-hub-poll.yml' "$worktree/.github/workflows/check-nginx.yml"
sed -i '/^    issues: write$/d' "$worktree/.github/workflows/check-nginx.yml"
assert_lockstep_fails \
    "ci-cron-poll-perms-lockstep: under-granting './' caller flagged" \
    "ci-cron-poll-perms-lockstep" \
    "issues: write"
restore_worktree

echo "Setting up: check-nginx.yml grants another write scope instead of 'issues: write'"
sed -i 's/^    issues: write$/    actions: write/' "$worktree/.github/workflows/check-nginx.yml"
grep -qF '    actions: write' "$worktree/.github/workflows/check-nginx.yml"
assert_lockstep_fails \
    "ci-cron-poll-perms-lockstep: a caller with only another write scope flagged" \
    "ci-cron-poll-perms-lockstep" \
    "issues: write"
restore_worktree

echo "Setting up: a quoted caller in check-nginx.yml without 'issues: write'"
sed -i 's|uses: \(\$/.github/workflows/cron-docker-hub-poll.yml\)|uses: "\1"|' \
    "$worktree/.github/workflows/check-nginx.yml"
grep -qF 'uses: "$/.github/workflows/cron-docker-hub-poll.yml"' "$worktree/.github/workflows/check-nginx.yml"
sed -i '/^    issues: write$/d' "$worktree/.github/workflows/check-nginx.yml"
assert_lockstep_fails \
    "ci-cron-poll-perms-lockstep: under-granting quoted caller flagged" \
    "ci-cron-poll-perms-lockstep" \
    "issues: write"
restore_worktree

# Parser tolerates a trailing inline comment on a grant line.
# `issues: write  # note` is valid YAML and must still
# register the scope, else the check would false-fail the caller. Without
# the `([ ]+#.*)?` tolerance the commented line is missed and the caller
# reads as under-granting.
echo "Setting up: append an inline comment to check-nginx.yml's issues: write"
sed -i 's/^    issues: write$/    issues: write  # inline note/' \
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
echo "Setting up: append an invalid inline comment (no space) to check-nginx.yml's issues: write"
sed -i 's/^    issues: write$/    issues: write#invalid/' \
    "$worktree/.github/workflows/check-nginx.yml"
assert_lockstep_fails \
    "ci-cron-poll-perms-lockstep: space-less '#' is a scalar, not a grant" \
    "ci-cron-poll-perms-lockstep" \
    "issues: write"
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

# The development overlay configures phpMyAdmin and leaves its image to another file.
sed -i '/^# 3\./,/^# 4\./s/:compose\.pma\.yaml//' "$worktree/.env.dist"
assert_lockstep_fails \
    "ci-compose-chains-lockstep: chain without the phpMyAdmin overlay flagged" \
    "ci-compose-chains-lockstep" \
    "::error::Docker Compose rejects the chain documented in .env.dist: compose.yaml:compose.mariadb.yaml:compose.development.yaml:compose.selfsigned.yaml"
restore_worktree

# The last chain has two notes, each of them is a variant.
for overlay in selfsigned traefik; do
    sed -i "/^# 5\\./,\$s/Add :compose\\.$overlay\\.yaml/Add :compose.absent.yaml/" "$worktree/.env.dist"
    assert_lockstep_fails \
        "ci-compose-chains-lockstep: absent overlay in place of the $overlay note flagged" \
        "ci-compose-chains-lockstep" \
        "compose.external.yaml:compose.absent.yaml"
    restore_worktree
done

# shellcheck disable=SC2016  # the variable is for Docker Compose
printf '\nx-probe: ${MARIADB_HOST:?}\n' >>"$worktree/compose.selfsigned.yaml"
assert_lockstep_fails \
    "ci-compose-chains-lockstep: database host required without the external overlay flagged" \
    "ci-compose-chains-lockstep" \
    "::error::Docker Compose rejects the chain documented in .env.dist: compose.yaml:compose.mariadb.yaml:compose.selfsigned.yaml"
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

printf 'ADD \\\n    https://example.org/probe /probe\n' >>"$worktree/Dockerfile"
assert_lockstep_fails \
    "ci-remote-adds-lockstep: remote file without a checksum flagged" \
    "ci-remote-adds-lockstep" \
    "https://example.org/probe"
restore_worktree

sed -i 's/\(--checksum=sha256:[0-9a-f]*\)[0-9a-f] /\1 /' "$worktree/Dockerfile"
assert_lockstep_fails \
    "ci-remote-adds-lockstep: shortened digest flagged" \
    "ci-remote-adds-lockstep" \
    "::error::The Dockerfile adds a remote file without a SHA-256 checksum"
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

# A stand-in that evaluates the version test with the version of STUB_BASH_MINOR.
rm "$worktree_parent/bin/docker"
cat >"$worktree_parent/bin/bash" <<'STUB'
#!/bin/bash
if [ "$1" = -c ] && [[ "$2" == *BASH_VERSINFO* ]]; then
    exec /bin/bash -c "version=(5 $STUB_BASH_MINOR); ${2//BASH_VERSINFO/version}"
fi
exec /bin/bash "$@"
STUB
chmod +x "$worktree_parent/bin/bash"
STUB_BASH_MINOR=0 PATH="$worktree_parent/bin:$PATH" assert_lockstep_fails \
    "ci-prereqs: bash 5.0 flagged" \
    "ci-prereqs" \
    "::error::bash 5.1 or later is needed"
STUB_BASH_MINOR=1 PATH="$worktree_parent/bin:$PATH" assert_lockstep_passes \
    "ci-prereqs: bash 5.1 accepted" \
    "ci-prereqs"

# A search path with every program that make needs, but without timeout.
mkdir "$worktree_parent/tools"
for tool in make sh env docker bash git cat grep sed awk find xargs sort comm head tail wc tr printf cp mkdir mktemp tar column perl; do
    ln -s "$(command -v "$tool")" "$worktree_parent/tools/$tool"
done
PATH="$worktree_parent/tools" assert_lockstep_fails \
    "ci-prereqs: a missing timeout flagged" \
    "ci-prereqs" \
    "missing required host tools: timeout"

# ──────────────────────────────────────────────────────────────────────
# ci-compose-chains-lockstep
# ──────────────────────────────────────────────────────────────────────

# Compose refuses the missing file, so this passes only without the variable.
COMPOSE_ENV_FILES=/nonexistent assert_lockstep_passes \
    "ci-compose-chains-lockstep: the Compose variables of the caller do not count" \
    "ci-compose-chains-lockstep"
