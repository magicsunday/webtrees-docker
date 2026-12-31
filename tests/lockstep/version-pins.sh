#!/usr/bin/env bash
#
# Failure-path cases for pinned versions and the places that repeat them.
# tests/test-lockstep.sh runs it together with the other case files.

set -o errexit -o nounset -o pipefail

# shellcheck source=tests/lib/lockstep.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/lockstep.sh"

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — new unique webtrees value not encoded in badge
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: dev/versions.json grows a new unique webtrees value"
# Append a row carrying a webtrees value the README badge does not encode.
# Uses the same containerised jq the production lockstep recipe uses so
# the test stays host-tool-clean.
docker run --rm -v "$worktree/dev:/d" -w /d "$CI_IMAGE_JQ" \
    -c '. + [{"webtrees":"9.9.9","php":"8.5","tags":[]}]' versions.json > "$worktree/dev/versions.json.new"
mv "$worktree/dev/versions.json.new" "$worktree/dev/versions.json"
assert_lockstep_fails \
    "ci-readme-badge-lockstep: new unique webtrees value missing from badge fails" \
    ci-readme-badge-lockstep \
    'webtrees badge does not encode the same set'
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — PHP badge with a two-digit minor accepted
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: dev/versions.json grows PHP 8.10 and the README badge encodes it"
# Adds a row with PHP 8.10 (and an existing webtrees value so the
# webtrees badge stays satisfied). The set-equality recipe accepts
# any order, so this fixture pins that adding a 2-digit minor doesn't
# break the recipe's URL parsing or set comparison. Natural-sort
# ordering itself is pinned by
# tests/python/test_rewrite_readme_badges.py. The recipe is
# order-independent by design, so the lockstep cannot validate sort
# order.
docker run --rm -v "$worktree/dev:/d" -w /d "$CI_IMAGE_JQ" \
    -c '. + [{"webtrees":.[0].webtrees,"php":"8.10","tags":[]}]' versions.json > "$worktree/dev/versions.json.new"
mv "$worktree/dev/versions.json.new" "$worktree/dev/versions.json"
sed -i 's|\(/PHP-[^-]*\)-787CB5|\1%7C8.10-787CB5|' "$worktree/README.md"
assert_lockstep_passes \
    "ci-readme-badge-lockstep: PHP badge with a two-digit minor accepted (set-equality)" \
    ci-readme-badge-lockstep
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — schema-bad row (non-string php value)
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: dev/versions.json row carries a non-string php value"
# Integer in .php would crash `split(.)` without the `type == \"string\"`
# guard. The defensive filter must drop the row so the badge check
# either passes (clean current state) or fails with the actionable
# `empty pin extraction` message — never with a generic docker error.
docker run --rm -v "$worktree/dev:/d" -w /d "$CI_IMAGE_JQ" \
    -c '. + [{"webtrees":.[0].webtrees,"php":83,"tags":[]}]' versions.json > "$worktree/dev/versions.json.new"
mv "$worktree/dev/versions.json.new" "$worktree/dev/versions.json"
assert_lockstep_passes \
    "ci-readme-badge-lockstep: non-string php row dropped by type guard" \
    ci-readme-badge-lockstep
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — hyphen-bearing badge message blocks naive sed
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: README badge message already contains a hyphen (pre-release-style)"
# Hyphen-tolerance trap: if a previous bump left a pre-release
# value (`2.3.0-beta.1`) in the badge message, a naive
# `sed s|webtrees-[^-]+-blue|...|` cannot match (the `[^-]+` cannot
# cross the embedded `-`). The recipe must still catch this state
# loud — the python-based rewriter in check-versions.yml accepts
# hyphens, but if a future maintainer "simplifies" the renderer to
# use the naive sed, the lockstep recipe should still flag the drift
# at the consumer side.
sed -i 's|\(/webtrees-[^-]*\)-blue|\1%7C2.3.0-beta.1-blue|' "$worktree/README.md"
assert_lockstep_fails \
    "ci-readme-badge-lockstep: hyphen-bearing badge value not in versions.json fails" \
    ci-readme-badge-lockstep \
    'webtrees badge does not encode the same set'
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — check-versions.yml renderer dropped README sync
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: simulate check-versions.yml renderer adding a webtrees row but skipping README"
# The cron-driven auto-bump changes versions.json rows + opens a PR
# with auto-merge enabled. If a future renderer regression skipped the
# README badge rewrite step in check-versions.yml, the PR would silently
# block on lockstep failure. This test pins that the recipe DOES catch
# the cascade — the auto-bump must keep README in sync with versions.json.
docker run --rm -v "$worktree/dev:/d" -w /d "$CI_IMAGE_JQ" \
    -c '. + [{"webtrees":"9.9.9","php":"8.5","tags":["latest"]}]' versions.json > "$worktree/dev/versions.json.new"
mv "$worktree/dev/versions.json.new" "$worktree/dev/versions.json"
assert_lockstep_fails \
    "ci-readme-badge-lockstep: renderer added webtrees row without README sync fails" \
    ci-readme-badge-lockstep \
    'webtrees badge does not encode the same set'
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — duplicate value within a single badge URL
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: README webtrees badge encodes its first value twice (hand-edit/merge artefact)"
# Hand-edit / merge-conflict resolution could leave a duplicate value
# in the badge URL, for example `webtrees-A%7CB%7CA-blue`. A naive
# `sort -u | comm` would silently accept this because the SET still
# matches versions.json. The lockstep must reject duplicate values
# WITHIN a single badge URL so the rendered badge cannot ship as
# `A | B | A` to readers.
sed -i 's|/webtrees-\([0-9.]*\)\([^-]*\)-blue|/webtrees-\1\2%7C\1-blue|' "$worktree/README.md"
assert_lockstep_fails \
    "ci-readme-badge-lockstep: duplicate value in single badge URL rejected" \
    ci-readme-badge-lockstep \
    'duplicate values'
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — second webtrees badge with stale value
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: README carries a second webtrees-...-blue URL out of sync with versions.json"
# The rewriter uses `re.subn` (replaces every match), so the checker
# must scan ALL matching badge URLs and aggregate their values into a
# single union set. A second context-specific badge (changelog / docs
# example / archived screenshot caption) whose union diverges from
# versions.json must fail the lockstep loud so the divergence cannot
# slip through as a green-CI no-op when the canonical badge alone
# still matches the catalog.
printf '\nLegacy badge example: ![old](https://img.shields.io/badge/webtrees-1.7.0-blue)\n' >> "$worktree/README.md"
assert_lockstep_fails \
    "ci-readme-badge-lockstep: second webtrees badge with extra value rejected" \
    ci-readme-badge-lockstep \
    'webtrees badge does not encode the same set'
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — empty versions.json
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: dev/versions.json = [] (empty)"
echo '[]' > "$worktree/dev/versions.json"
assert_lockstep_fails \
    "ci-readme-badge-lockstep: empty versions.json fails with actionable message" \
    ci-readme-badge-lockstep \
    'empty pin extraction'
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — unparseable JSON in versions.json
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: dev/versions.json is not valid JSON"
# A truncated / hand-mangled versions.json must surface as an
# actionable annotation rather than a generic `docker run failed`.
# The recipe's first guard runs `jq empty versions.json` and must
# trip on syntactic garbage.
echo 'not-json-at-all' > "$worktree/dev/versions.json"
assert_lockstep_fails \
    "ci-readme-badge-lockstep: unparseable versions.json fails with actionable message" \
    ci-readme-badge-lockstep \
    'is not parseable JSON'

# GH-151: the consolidated assert_jq_parseable helper (scripts/lib/lockstep.sh)
# attaches jq's OWN stderr to the annotation — the open-coded probes it
# replaced swallowed that diagnostic with `>/dev/null 2>&1`, leaving the
# operator only "not parseable" with no hint WHERE. Reuse the broken
# versions.json still in place from the assertion above and require a
# non-empty detail after the `… JSON: ` marker. The `[^[:space:]]` anchor
# is robust to jq's exact wording (which varies by image version) while
# still failing loud if a future refactor drops the stderr forwarding.
jq_detail_name="ci-readme-badge-lockstep: unparseable JSON annotation forwards jq's diagnostic"
jq_detail_out=$(cd "$worktree" && make ci-readme-badge-lockstep 2>&1 >/dev/null) || true
if grep -qE 'is not parseable JSON: [^[:space:]]' <<<"$jq_detail_out"; then
    echo "PASS  $jq_detail_name"
    pass=$((pass + 1))
    results+=("PASS  $jq_detail_name")
else
    echo "FAIL  $jq_detail_name: annotation carries no jq detail after the marker"
    printf '%s\n' "$jq_detail_out" | tail -5 | sed 's/^/        /'
    fail=$((fail + 1))
    results+=("FAIL  $jq_detail_name")
fi
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — trailing-whitespace in versions.json value
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: dev/versions.json row carries a trailing-space php value"
# A hand-edit / paste accident leaves a trailing space behind a php value
# of the catalog. The Python rewriter strips whitespace before writing to
# README; the jq lockstep must mirror that strip so the expected set
# matches the rewriter's canonical output. Without the alignment the
# lockstep deadlocks on a character-identical visual diff that's hours to
# debug.
docker run --rm -v "$worktree/dev:/d" -w /d "$CI_IMAGE_JQ" \
    -c '. + [{"webtrees":.[0].webtrees,"php":(.[0].php + " "),"tags":[]}]' versions.json > "$worktree/dev/versions.json.new"
mv "$worktree/dev/versions.json.new" "$worktree/dev/versions.json"
assert_lockstep_passes \
    "ci-readme-badge-lockstep: trailing-whitespace php value strip-aligned with rewriter" \
    ci-readme-badge-lockstep
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — README missing the webtrees badge URL entirely
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: README has no webtrees-...-blue URL at all"
# If the webtrees badge URL is removed from README (e.g. accidental
# delete during a docs sweep), the recipe must fail loud with the
# `no img.shields.io/badge/webtrees-...-blue URL found` annotation,
# not a confusing set-equality diff.
sed -i '/img\.shields\.io\/badge\/webtrees/d' "$worktree/README.md"
assert_lockstep_fails \
    "ci-readme-badge-lockstep: README without webtrees badge URL fails loud" \
    ci-readme-badge-lockstep \
    'no img.shields.io/badge/webtrees-...-blue URL found'
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — README missing the PHP badge URL entirely
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: README has no PHP-...-787CB5 URL at all"
# Symmetric to the webtrees case above: deleting the PHP badge URL
# entirely must surface the dedicated `no img.shields.io/badge/PHP-
# ...-787CB5 URL found` annotation rather than degrading to a
# set-equality diff against an empty actual set.
sed -i '/img\.shields\.io\/badge\/PHP/d' "$worktree/README.md"
assert_lockstep_fails \
    "ci-readme-badge-lockstep: README without PHP badge URL fails loud" \
    ci-readme-badge-lockstep \
    'no img.shields.io/badge/PHP-...-787CB5 URL found'
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-readme-badge-lockstep — PHP badge missing one of the unique values
# ──────────────────────────────────────────────────────────────────────
echo "Setting up: versions.json gains a PHP value that the badge lacks"
# The values of versions.json no longer all appear in the static badge, so
# the lockstep must fail loud naming the missing value.
docker run --rm -v "$worktree/dev:/d" -w /d "$CI_IMAGE_JQ" \
    -c '. + [{"webtrees":.[0].webtrees,"php":"9.0","tags":[]}]' versions.json > "$worktree/dev/versions.json.new"
mv "$worktree/dev/versions.json.new" "$worktree/dev/versions.json"
assert_lockstep_fails \
    "ci-readme-badge-lockstep: PHP badge missing a unique value fails" \
    ci-readme-badge-lockstep \
    'PHP badge does not encode the same set'
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-nginx-tag-derivation-lockstep
# ──────────────────────────────────────────────────────────────────────

echo "Setting up: nginx-version.json .config_revision bumped, .tag stale"
echo '{"nginx_base": "1.30", "config_revision": 2, "tag": "1.30-r1"}' \
    > "$worktree/dev/nginx-version.json"
assert_lockstep_fails \
    "ci-nginx-tag-derivation-lockstep: tag drift from config_revision bump" \
    "ci-nginx-tag-derivation-lockstep" \
    "have '1.30-r1', expected '1.30-r2'"
restore_worktree

echo "Setting up: nginx-version.json missing .tag"
echo '{"nginx_base": "1.30", "config_revision": 1}' \
    > "$worktree/dev/nginx-version.json"
assert_lockstep_fails \
    "ci-nginx-tag-derivation-lockstep: missing .tag field flagged" \
    "ci-nginx-tag-derivation-lockstep" \
    "missing required field 'tag'"
restore_worktree

assert_lockstep_passes \
    "ci-nginx-tag-derivation-lockstep: clean tree passes" \
    "ci-nginx-tag-derivation-lockstep"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-php-digests-lockstep
# ──────────────────────────────────────────────────────────────────────

echo "Setting up: php_digests.lock without the line of a supported minor"
# A second supported minor, so that the lock keeps a line.
sed -i 's/"2\.1": \["8\.5"\]/"2.1": ["8.4"]/' "$worktree/dev/php-versions.json"
grep -qF '["8.4"]' "$worktree/dev/php-versions.json"
assert_lockstep_fails \
    "ci-php-digests-lockstep: missing supported minor flagged" \
    "ci-php-digests-lockstep" \
    "key set drift"
restore_worktree

echo "Setting up: php_digests.lock contains garbled line"
{
    echo '8.3=sha256:notahexvalue'
    echo '8.4=sha256:2e8d5b74437b02cbc3c632903d20a10fdcc956ba56d25bff951cc2b610767c9a'
    echo '8.5=sha256:82dd8cfd2aa93a98b0357e4c810f894c4ca265b5034aef3be654faae5f579487'
} > "$worktree/dev/php_digests.lock"
assert_lockstep_fails \
    "ci-php-digests-lockstep: malformed line shape flagged" \
    "ci-php-digests-lockstep" \
    "malformed line"
restore_worktree

assert_lockstep_passes \
    "ci-php-digests-lockstep: clean tree passes" \
    "ci-php-digests-lockstep"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-versions-latest-semver-max-lockstep
# ──────────────────────────────────────────────────────────────────────

echo "Setting up: versions.json 'latest' tag moved off the semver-max row"
# shellcheck disable=SC2016
docker run --rm -v "$worktree/dev:/d" -w /d "$CI_IMAGE_JQ" \
    '(.[] | select(.tags | index("latest")) | .webtrees) as $max
        | map(.tags -= ["latest"])
        | (first(.[] | select(.webtrees != $max)) | .tags) += ["latest"]' \
    versions.json > "$worktree/dev/versions.json.new"
mv "$worktree/dev/versions.json.new" "$worktree/dev/versions.json"
assert_lockstep_fails \
    "ci-versions-latest-semver-max-lockstep: 'latest' on non-max row flagged" \
    "ci-versions-latest-semver-max-lockstep" \
    "'latest' tag is on webtrees"
restore_worktree

echo "Setting up: versions.json 'latest' tag duplicated across two rows (different webtrees)"
# shellcheck disable=SC2016
docker run --rm -v "$worktree/dev:/d" -w /d "$CI_IMAGE_JQ" \
    '(.[] | select(.tags | index("latest")) | .webtrees) as $max
        | (first(.[] | select(.webtrees != $max)) | .tags) += ["latest"]' \
    versions.json > "$worktree/dev/versions.json.new"
mv "$worktree/dev/versions.json.new" "$worktree/dev/versions.json"
assert_lockstep_fails \
    "ci-versions-latest-semver-max-lockstep: multiple 'latest' rows flagged (diff webtrees)" \
    "ci-versions-latest-semver-max-lockstep" \
    "2 rows with the 'latest' tag"
restore_worktree

# Same-webtrees duplicate: two rows with identical webtrees value, both
# carrying `latest`. A weaker check that `unique`s on .webtrees would
# silently collapse this to one and pass.
echo "Setting up: versions.json 'latest' tag on two rows with same webtrees (different PHP)"
# shellcheck disable=SC2016
docker run --rm -v "$worktree/dev:/d" -w /d "$CI_IMAGE_JQ" \
    '. += [first(.[] | select(.tags | index("latest"))) | .php = "8.4"]' \
    versions.json > "$worktree/dev/versions.json.new"
mv "$worktree/dev/versions.json.new" "$worktree/dev/versions.json"
assert_lockstep_fails \
    "ci-versions-latest-semver-max-lockstep: multiple 'latest' rows flagged (same webtrees)" \
    "ci-versions-latest-semver-max-lockstep" \
    "2 rows with the 'latest' tag"
restore_worktree

assert_lockstep_passes \
    "ci-versions-latest-semver-max-lockstep: clean tree passes" \
    "ci-versions-latest-semver-max-lockstep"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-env-dist-pins-lockstep
# ──────────────────────────────────────────────────────────────────────

# Mirrors the live-demonstrated regression where .env.dist's nginx pin
# fell behind dev/nginx-version.json after a bump.
echo "Setting up: .env.dist WEBTREES_NGINX_VERSION holds a stale tag"
sed -i 's/^WEBTREES_NGINX_VERSION=.*/WEBTREES_NGINX_VERSION=1.28-r1/' "$worktree/.env.dist"
assert_lockstep_fails \
    "ci-env-dist-pins-lockstep: stale WEBTREES_NGINX_VERSION flagged" \
    "ci-env-dist-pins-lockstep" \
    "WEBTREES_NGINX_VERSION drift"
restore_worktree

echo "Setting up: .env.dist WEBTREES_VERSION holds a stale value"
sed -i 's/^WEBTREES_VERSION=.*/WEBTREES_VERSION=2.1.27/' "$worktree/.env.dist"
assert_lockstep_fails \
    "ci-env-dist-pins-lockstep: stale WEBTREES_VERSION flagged" \
    "ci-env-dist-pins-lockstep" \
    "WEBTREES_VERSION drift"
restore_worktree

echo "Setting up: .env.dist missing NGINX_CONFIG_REVISION"
grep -v '^NGINX_CONFIG_REVISION=' "$worktree/.env.dist" > "$worktree/.env.dist.new"
mv "$worktree/.env.dist.new" "$worktree/.env.dist"
assert_lockstep_fails \
    "ci-env-dist-pins-lockstep: missing NGINX_CONFIG_REVISION flagged" \
    "ci-env-dist-pins-lockstep" \
    "missing required key 'NGINX_CONFIG_REVISION'"
restore_worktree

# PHP_VERSION drift: .env.dist's pin must be in .supported.
echo "Setting up: .env.dist PHP_VERSION holds a minor outside .supported"
sed -i 's/^PHP_VERSION=.*/PHP_VERSION=8.0/' "$worktree/.env.dist"
assert_lockstep_fails \
    "ci-env-dist-pins-lockstep: PHP_VERSION outside .supported flagged" \
    "ci-env-dist-pins-lockstep" \
    "PHP_VERSION drift"
restore_worktree

# NGINX_BASE drift: .env.dist's pin must mirror dev/nginx-version.json .nginx_base.
echo "Setting up: .env.dist NGINX_BASE holds a stale value"
sed -i 's/^NGINX_BASE=.*/NGINX_BASE=1.28/' "$worktree/.env.dist"
assert_lockstep_fails \
    "ci-env-dist-pins-lockstep: stale NGINX_BASE flagged" \
    "ci-env-dist-pins-lockstep" \
    "NGINX_BASE drift"
restore_worktree

# Duplicate-key trap: docker compose treats the LAST KEY= line as
# authoritative; a stale leftover above would silently flip the
# effective value. Refuse ambiguity instead.
echo "Setting up: .env.dist defines WEBTREES_VERSION twice"
printf '\nWEBTREES_VERSION=9.9.9\n' >> "$worktree/.env.dist"
assert_lockstep_fails \
    "ci-env-dist-pins-lockstep: duplicate WEBTREES_VERSION flagged" \
    "ci-env-dist-pins-lockstep" \
    "defines 'WEBTREES_VERSION' 2 times"
restore_worktree

assert_lockstep_passes \
    "ci-env-dist-pins-lockstep: clean tree passes" \
    "ci-env-dist-pins-lockstep"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-dockerfile-arg-defaults-lockstep
# ──────────────────────────────────────────────────────────────────────

# mutate_dockerfile_arg helps protect this section against silent sed
# no-ops: if a future PHP/nginx bump rolls the Dockerfile default past
# our hard-coded fixture value, sed exits 0 with zero modifications and
# the lockstep then runs against an unmutated tree, producing a
# confusing 'expected non-zero exit, got 0' diagnostic far from the
# real cause. The hash-before/hash-after guard fails the test at the
# fixture step, naming the file the maintainer has to refresh.
mutate_dockerfile_arg() {
    local file=$1 key=$2 new_value=$3
    local before after
    before=$(md5sum "$file")
    # Replace EVERY occurrence so the multi-site invariant of the
    # check-dockerfile-arg-defaults.sh script is exercised.
    sed -i -E "s|^ARG ${key}=.*\$|ARG ${key}=${new_value}|" "$file"
    after=$(md5sum "$file")
    if [ "$before" = "$after" ]; then
        echo "FAIL: mutate_dockerfile_arg made no change to $file — ARG ${key}= default may have rolled past the hard-coded pattern"
        return 1
    fi
}

echo "Setting up: Dockerfile carries a stale ARG PHP_VERSION default"
mutate_dockerfile_arg "$worktree/Dockerfile" PHP_VERSION 8.2
assert_lockstep_fails \
    "ci-dockerfile-arg-defaults-lockstep: stale PHP_VERSION default flagged" \
    "ci-dockerfile-arg-defaults-lockstep" \
    "ARG PHP_VERSION=8.2"
restore_worktree

echo "Setting up: Dockerfile carries an inconsistent NGINX_BASE default"
mutate_dockerfile_arg "$worktree/Dockerfile" NGINX_BASE 1.29
assert_lockstep_fails \
    "ci-dockerfile-arg-defaults-lockstep: stale NGINX_BASE default flagged" \
    "ci-dockerfile-arg-defaults-lockstep" \
    "ARG NGINX_BASE=1.29"
restore_worktree

echo "Setting up: Dockerfile carries an inconsistent WEBTREES_VERSION default"
mutate_dockerfile_arg "$worktree/Dockerfile" WEBTREES_VERSION 2.2.5
assert_lockstep_fails \
    "ci-dockerfile-arg-defaults-lockstep: stale WEBTREES_VERSION default flagged" \
    "ci-dockerfile-arg-defaults-lockstep" \
    "ARG WEBTREES_VERSION=2.2.5"
restore_worktree

assert_lockstep_passes \
    "ci-dockerfile-arg-defaults-lockstep: clean tree passes" \
    "ci-dockerfile-arg-defaults-lockstep"
restore_worktree

# ──────────────────────────────────────────────────────────────────────
# ci-images-lockstep
# ──────────────────────────────────────────────────────────────────────
image_pins=("$worktree/Make/images.mk" "$worktree/scripts/lib/images.env")

assert_lockstep_passes \
    "ci-images-lockstep: clean tree passes" \
    "ci-images-lockstep"
restore_worktree

echo "Setting up: the jq digest differs between the two pin files"
sed -i -E '/^CI_IMAGE_JQ=/s/@sha256:[0-9a-f]{8}/@sha256:00000000/' "$worktree/scripts/lib/images.env"
assert_lockstep_fails \
    "ci-images-lockstep: digest drift between the pin files flagged" \
    "ci-images-lockstep" \
    "CI image pins drifted"
restore_worktree

# The Node pin carries no digest, so only the comparison of the files covers it.
echo "Setting up: the Node major differs between the two pin files"
sed -i -E '/^CI_IMAGE_NODE=/s/node:[0-9]+/node:1/' "$worktree/scripts/lib/images.env"
assert_lockstep_fails \
    "ci-images-lockstep: Node drift between the pin files flagged" \
    "ci-images-lockstep" \
    "CI image pins drifted"
restore_worktree

# The Python pin carries no digest either.
echo "Setting up: the Python minor differs between the two pin files"
sed -i -E '/^CI_IMAGE_PYTHON=/s/python:3\.[0-9]+/python:3.0/' "$worktree/scripts/lib/images.env"
assert_lockstep_fails \
    "ci-images-lockstep: Python drift between the pin files flagged" \
    "ci-images-lockstep" \
    "CI image pins drifted"
restore_worktree

echo "Setting up: an exported pin with a moving tag"
echo 'export CI_IMAGE_EXTRA="alpine:latest"' >>"$worktree/scripts/lib/images.env"
assert_lockstep_fails \
    "ci-images-lockstep: exported pin line flagged" \
    "ci-images-lockstep" \
    "CI_IMAGE_EXTRA"
restore_worktree

echo "Setting up: an indented pin with a moving tag"
echo '  CI_IMAGE_EXTRA := alpine:latest' >>"$worktree/Make/images.mk"
assert_lockstep_fails \
    "ci-images-lockstep: indented pin line flagged" \
    "ci-images-lockstep" \
    "CI_IMAGE_EXTRA"
restore_worktree

echo "Setting up: a moving tag with a comment that ends like a full pin"
full_pin=":1.2.3@sha256:$(printf '0%.0s' {1..64})"
echo "CI_IMAGE_EXTRA := alpine:latest # alpine$full_pin" >>"$worktree/Make/images.mk"
echo "CI_IMAGE_EXTRA=alpine:latest # alpine$full_pin" >>"$worktree/scripts/lib/images.env"
assert_lockstep_fails \
    "ci-images-lockstep: comment behind a moving tag flagged" \
    "ci-images-lockstep" \
    "CI images without a release tag and a sha256 digest"
restore_worktree

echo "Setting up: the jq pin loses its digest in both files"
sed -i -E '/^CI_IMAGE_JQ/s/@sha256:[0-9a-f]+//' "${image_pins[@]}"
assert_lockstep_fails \
    "ci-images-lockstep: release tag without a digest flagged" \
    "ci-images-lockstep" \
    "CI images without a release tag and a sha256 digest"
restore_worktree

echo "Setting up: the shellcheck pin names a moving tag next to its digest"
sed -i -E '/^CI_IMAGE_SHELLCHK/s/:v[0-9.]+@/:stable@/' "${image_pins[@]}"
assert_lockstep_fails \
    "ci-images-lockstep: moving tag with a digest flagged" \
    "ci-images-lockstep" \
    "CI_IMAGE_SHELLCHK=koalaman/shellcheck:stable@"
restore_worktree

echo "Setting up: the shellcheck digest is shortened in both files"
sed -i -E '/^CI_IMAGE_SHELLCHK/s/(@sha256:[0-9a-f]{12})[0-9a-f]+/\1/' "${image_pins[@]}"
assert_lockstep_fails \
    "ci-images-lockstep: shortened digest flagged" \
    "ci-images-lockstep" \
    "CI images without a release tag and a sha256 digest"
restore_worktree

echo "Setting up: the jq pin names only a minor next to its digest"
sed -i -E '/^CI_IMAGE_JQ/s/:([0-9]+\.[0-9]+)\.[0-9]+@/:\1@/' "${image_pins[@]}"
assert_lockstep_fails \
    "ci-images-lockstep: minor tag with a digest flagged" \
    "ci-images-lockstep" \
    "CI images without a release tag and a sha256 digest"
restore_worktree

# The name holds an underscore and a digit, so that the case also covers how
# the check reads names.
echo "Setting up: both files gain a tool image without a digest"
echo 'CI_IMAGE_EXAMPLE_2 := example/tool:1.2.3' >>"${image_pins[0]}"
echo 'CI_IMAGE_EXAMPLE_2="example/tool:1.2.3"' >>"${image_pins[1]}"
assert_lockstep_fails \
    "ci-images-lockstep: new tool image without a digest flagged" \
    "ci-images-lockstep" \
    "CI_IMAGE_EXAMPLE_2=example/tool:1.2.3"
restore_worktree

echo "Setting up: Make/images.mk gains an image in another assignment form"
echo 'CI_IMAGE_EXAMPLE ?= example/tool:latest' >>"${image_pins[0]}"
assert_lockstep_fails \
    "ci-images-lockstep: pin in another assignment form flagged" \
    "ci-images-lockstep" \
    "CI image pins drifted"
restore_worktree
