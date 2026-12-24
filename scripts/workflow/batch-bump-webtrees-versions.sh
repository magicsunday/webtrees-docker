#!/usr/bin/env bash
# Moves the images to the newest upstream release of webtrees.
#
# Invoked by `.github/workflows/check-versions.yml` when the find step
# emits a new upstream release in `$NEW_VERSION`. The catalog holds one
# release per webtrees line, so the new release replaces the one that
# carries the `latest` tag. The script changes the files that the lockstep
# checks tie to this release, pushes the change as one commit, builds and
# publishes the images from that branch and opens the pull request after
# the build. The CI of the pull request pulls the new images, so it cannot
# pass before they are published. Auto-merge is enabled only after a
# successful build.
#
# Required env vars:
#   NEW_VERSION    Tag name of the newest upstream release. Routed
#                  through an env binding rather than `${{ … }}`
#                  interpolation so a hostile upstream tag cannot
#                  break out of the shell context at workflow-launch
#                  time.
#   GH_TOKEN       Inherited from the workflow step; required by
#                  every gh CLI call.
#   GITHUB_REPOSITORY
#                  Default GitHub Actions env var.
#   AUTO_BUMP_SIGNOFF
#                  Name and commit address of the token owner, as
#                  `Name <address>`. The bump commit is authored by
#                  that account and needs its sign-off for the DCO
#                  check.
#
# Exit codes:
#   0  The pull request is open with auto-merge, or there is nothing to do.
#   1  Hard failure. After a failed build the pull request is open without
#      auto-merge. notify-on-failure picks up the alarm.

set -euo pipefail

: "${NEW_VERSION:?NEW_VERSION env var is required}"
: "${GH_TOKEN:?GH_TOKEN env var is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY env var is required}"
: "${AUTO_BUMP_SIGNOFF:?AUTO_BUMP_SIGNOFF env var is required}"

# shellcheck source=scripts/lib/auto-bump-lib.sh
source "$(dirname "$0")/../lib/auto-bump-lib.sh"

newest=$NEW_VERSION
if [[ ! "$newest" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "::error::upstream release '$newest' does not match X.Y.Z" >&2
    exit 1
fi

current=$(jq -r '.[] | select(.tags | index("latest")) | .webtrees' dev/versions.json)
[ -n "$current" ] || { echo "::error::no row in dev/versions.json carries 'latest'" >&2; exit 1; }

# A new line needs its own manifests in setup/, its supported PHP minors and a
# decision about the rolling tags, so it is a change by hand.
if [ "${newest%.*}" != "${current%.*}" ]; then
    echo "::error::webtrees $newest starts a new line, but the 'latest' tag lives on $current. Add the new line by hand, see docs/maintenance.md." >&2
    exit 1
fi

branch="auto-bump/webtrees-${newest}"
push_remote=$(auto_bump_push_remote)

auto_bump_open_pr_guard
auto_bump_current_main_guard
auto_bump_orphan_branch_guard "$branch" "$push_remote"

# The files that the lockstep checks tie to the release.
# tests/lockstep/webtrees-bump.sh runs the checks on the result.
current_re=${current//./\\.}
sed -i "s/\"webtrees\": \"${current_re}\"/\"webtrees\": \"${newest}\"/" dev/versions.json
sed -i -E "s/^(# Default: |WEBTREES_VERSION=)${current_re}\$/\1${newest}/" .env.dist
sed -i -E "s/^(ARG WEBTREES_VERSION=)${current_re}\$/\1${newest}/" Dockerfile
python3 scripts/rewrite-readme-badges.py
# The render runs packages from PyPI and evaluates the files that they write,
# so it does not get the token.
env -u GH_TOKEN ./scripts/render-portainer-templates.sh

title="Move the images to webtrees ${newest}"
git checkout -b "$branch"
git add dev/versions.json .env.dist Dockerfile README.md templates/portainer
auto_bump_signed_commit "$branch" "$push_remote" "$title"

# Prints the conclusion of a workflow run once it has one. A failed query
# counts as a run without a conclusion, so a short outage of the API does not
# end the wait.
wait_for_run() {
    local conclusion attempt
    for ((attempt = 0; attempt < 90; attempt++)); do
        conclusion=$(gh api "repos/${GITHUB_REPOSITORY}/actions/runs/$1" --jq '.conclusion // ""') || conclusion=""
        if [ -n "$conclusion" ]; then
            printf '%s' "$conclusion"
            return
        fi
        sleep 30
    done
    printf 'timeout'
}

# The run builds the whole catalog, because it also publishes the installer,
# whose catalog names the images of every row. With this API version a
# dispatch answers with the id of the run.
run_id=$(gh api --method POST --header 'X-GitHub-Api-Version: 2026-03-10' \
    "repos/${GITHUB_REPOSITORY}/actions/workflows/build.yml/dispatches" \
    --raw-field "ref=${branch}" --jq .workflow_run_id) || run_id=""
if [ -n "$run_id" ]; then
    build_result=$(wait_for_run "$run_id")
    build_run="https://github.com/${GITHUB_REPOSITORY}/actions/runs/${run_id}"
else
    build_result="not started"
    build_run="none"
fi

repair="fix the cause on this branch, start \`gh workflow run build.yml --ref ${branch}\`, wait for it, run the failed checks of this pull request again and merge it."
case "$build_result" in
    success)
        build_status="The images are published by this run: ${build_run}. The pull request merges by itself when the CI is green."
        ;;
    timeout)
        build_status="The image build ${build_run} had not ended when the wait was over, so auto-merge is off. When it ends with success, run the failed checks of this pull request again and merge it. Otherwise ${repair}"
        ;;
    *)
        build_status="The image build did not succeed (result: ${build_result}, run: ${build_run}), so auto-merge is off. To finish this, ${repair}"
        ;;
esac
pr_body="Upstream released webtrees \`${newest}\`. It replaces \`${current}\` in the files that the lockstep checks tie to the release.

${build_status}

The build moves the rolling tags, for example \`latest\`, before the merge. Do not start a build for another branch while this pull request is open, because it moves them back."

pr_url=$(auto_bump_create_pr "$branch" "$push_remote" "$title" "$pr_body")

# Collect the failures, so that one failed step does not swallow the next.
status=0
if [ "$build_result" != "success" ]; then
    echo "::error::build.yml for $branch ended with '${build_result}', auto-merge stays off for $pr_url" >&2
    status=1
elif ! gh pr merge --auto --squash "$pr_url"; then
    echo "::error::gh pr merge --auto failed for $pr_url, merge it by hand when the CI is green" >&2
    status=1
fi

TITLE="$title" \
    BODY="Upstream released webtrees \`${newest}\`. Pull request: ${pr_url}. ${build_status}" \
    "$(dirname "$0")/file-bump-issue.sh" || status=1

exit "$status"
