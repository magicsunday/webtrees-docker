#!/usr/bin/env bash
# Lands a bump of the base image digests on `main` via a PR + auto-merge.
#
# Invoked by `.github/workflows/check-php.yml` when the probe step
# detects that `dev/php_digests.lock` or `dev/nginx_digests.lock` is stale
# (a `php:X.Y-fpm-alpine` or `nginx:X.Y-alpine` tag moved to a new digest,
# or a freshly-tracked minor needs a baseline seed). The probe writes the
# new files to `$NEW_DIGESTS`, by default /tmp/new_digests, and
# `$NEW_NGINX_DIGEST`, by default /tmp/new_nginx_digest. This script commits
# them on a content-addressed branch through the GraphQL API so that GitHub
# signs the commit. For a
# moved digest it builds and publishes the images from that branch. Then it
# opens a PR against `main` and enables auto-merge (squash), after a failed
# build no auto-merge.
#
# TOKEN REQUIREMENT: GH_TOKEN MUST be a classic PAT with `repo` +
# `workflow` scope (or a fine-grained PAT with contents + pull-requests
# + actions write). It CANNOT be the default GITHUB_TOKEN: (a) the "Allow
# GitHub Actions to create and approve pull requests" setting is off, so
# a GITHUB_TOKEN `gh pr create` is rejected, and (b) a GITHUB_TOKEN-
# authored PR does not trigger the `pull_request` CI the required check
# depends on, so auto-merge could never satisfy the gate. A PAT-authored
# PR runs CI normally, so auto-merge can land it.
#
# Required env vars:
#   GH_TOKEN            Inherited from the workflow step; the PAT above.
#                       Used by every gh CLI call and the tokenised push.
#   GITHUB_REPOSITORY   Default GitHub Actions env var; used to build
#                       the tokenised push remote (the checkout runs
#                       persist-credentials: false, so origin carries
#                       no stored credential).
#   AUTO_BUMP_SIGNOFF   Name and commit address of the token owner, as
#                       `Name <address>`. The bump commit is authored by
#                       that account and needs its sign-off for the DCO
#                       check.
#
# Optional env vars:
#   HAS_CHANGES   "true"  → a tracked minor's digest moved; build the
#                           whole matrix before the PR and auto-merge.
#                 other   → a new-minor baseline seed; land the
#                           lockfile but do NOT dispatch a rebuild (the
#                           minor-bump issue gates the human review).
#
# Exit codes:
#   0  Bump landed via PR + auto-merge, OR a no-op skip (an open
#      auto-bump PR already exists, main has moved since the run was
#      created, or the branch already carries PR history).
#   1  Hard failure (missing env, gh/git broken, the build did not succeed,
#      or auto-merge could not be enabled). After a failed build the PR is
#      open without auto-merge. notify-on-failure picks up the alarm.

set -euo pipefail

: "${GH_TOKEN:?GH_TOKEN env var is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY env var is required}"
: "${AUTO_BUMP_SIGNOFF:?AUTO_BUMP_SIGNOFF env var is required}"

# shellcheck source=scripts/lib/auto-bump-lib.sh
source "$(dirname "$0")/../lib/auto-bump-lib.sh"

HAS_CHANGES="${HAS_CHANGES:-false}"

# The probe step is the sole producer of the digest files. Without them
# there is nothing to land. Fail loud rather than committing a stale
# or empty lockfile.
new_digests=${NEW_DIGESTS:-/tmp/new_digests}
new_nginx_digest=${NEW_NGINX_DIGEST:-/tmp/new_nginx_digest}
for file in "$new_digests" "$new_nginx_digest"; do
    [ -f "$file" ] || {
        echo "::error::$file not found — the probe step must run before this script"
        exit 1
    }
done

auto_bump_open_pr_guard
auto_bump_current_main_guard

# Content-address the branch on the new lockfiles so a re-run with the
# same pending digests reuses the same branch (idempotent), while a
# newer digest set opens a distinct branch and a previously-merged
# branch never blocks it.
digest_hash=$(cat "$new_digests" "$new_nginx_digest" | sha256sum | cut -c1-12)
branch="auto-bump/php-digests-${digest_hash}"

# Preserve any branch that already carries PR history; only a true
# orphan (push landed, `gh pr create` never did) is deleted + recreated.
# The shared guard captures the ls-remote exit code explicitly so a
# transient network/auth failure bails loud instead of masquerading as
# "branch absent".
auto_bump_orphan_branch_guard "$branch"

git checkout -b "$branch"
mv "$new_digests" dev/php_digests.lock
mv "$new_nginx_digest" dev/nginx_digests.lock
git add dev/php_digests.lock dev/nginx_digests.lock

if [ "$HAS_CHANGES" = "true" ]; then
    commit_msg="Update the base image digests for a rebuild"
else
    commit_msg="Seed the digest of a new base image minor"
fi
auto_bump_signed_commit "$branch" "$commit_msg"

# Only a moved digest needs a build. The seed of a new minor is reviewed
# through its bump issue.
build_result=success
pr_body="Automated base image digest bump opened by \`check-php.yml\`. "
if [ "$HAS_CHANGES" = "true" ]; then
    auto_bump_build "$branch"
    pr_body="${pr_body}A tracked \`php:X.Y-fpm-alpine\` or \`nginx:X.Y-alpine\` tag moved to a new digest. ${build_status}"
else
    echo "Seed mode: skipping build dispatch (the new-minor seed is gated by its bump issue)"
    pr_body="${pr_body}A freshly-tracked minor needed a baseline digest seed. No rebuild is dispatched, the minor-bump issue gates the human review."
fi

pr_url=$(auto_bump_create_pr "$branch" "$commit_msg" "$pr_body")
echo "Opened PR: $pr_url"

if [ "$build_result" != "success" ]; then
    echo "::error::build.yml for $branch ended with '${build_result}', auto-merge stays off for $pr_url" >&2
    exit 1
fi

auto_bump_enable_merge "$pr_url" || exit 1
echo "Auto-merge (squash) enabled on ${pr_url}; a green CI will flip the lockfile bump into main."
