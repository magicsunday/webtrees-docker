#!/usr/bin/env bash
# Moves every webtrees line of dev/versions.json to its newest upstream release.
#
# Invoked by `.github/workflows/check-versions.yml` once a day. The catalog
# holds one release per webtrees line, and the script exits without a change
# when no line has a newer one. It changes the files that the lockstep checks
# tie to the releases, pushes the change as one commit, builds and publishes
# the images from that branch and opens the pull request after the build. The
# CI of the pull request pulls the new images, so it cannot pass before they
# are published. Auto-merge is enabled only after a successful build.
#
# Required env vars:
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

: "${GH_TOKEN:?GH_TOKEN env var is required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY env var is required}"
: "${AUTO_BUMP_SIGNOFF:?AUTO_BUMP_SIGNOFF env var is required}"

# shellcheck source=scripts/lib/auto-bump-lib.sh
source "$(dirname "$0")/../lib/auto-bump-lib.sh"

# A tag of another shape, for example of a beta, is no release of the catalog.
upstream=$(gh api 'repos/fisharebest/webtrees/releases?per_page=100' --jq '.[].tag_name') || upstream=""
releases=$(grep -xE '[0-9]+\.[0-9]+\.[0-9]+' <<<"$upstream" | sort -V) || releases=""
if [ -z "$releases" ]; then
    echo "::error::gh api returned no releases of webtrees" >&2
    exit 1
fi

# The newest catalogued release of each line.
tracked=$(jq -r '[.[].webtrees] | group_by(split(".")[0:2]) | map(max_by(split(".") | map(tonumber))) | .[]' dev/versions.json | sort -V)
[ -n "$tracked" ] || { echo "::error::dev/versions.json carries no entries" >&2; exit 1; }

is_newer() {
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]
}

# A new line needs its own manifests in setup/, its supported PHP minors and a
# decision about the rolling tags, so it is a change by hand.
top=$(tail -1 <<<"$releases")
highest=$(tail -1 <<<"$tracked")
if is_newer "$top" "$highest" && [ "${top%.*}" != "${highest%.*}" ]; then
    echo "::error::webtrees $top starts a new line, but the newest line here is ${highest%.*}. Add the new line by hand, see docs/maintenance.md." >&2
    exit 1
fi

old=()
new=()
for current in $tracked; do
    line=${current%.*}
    candidate=$(grep -E "^${line//./\\.}\.[0-9]+\$" <<<"$releases" | tail -1) || continue
    if is_newer "$candidate" "$current"; then
        old+=("$current")
        new+=("$candidate")
    fi
done

if [ "${#new[@]}" -eq 0 ]; then
    echo "::notice::no line of dev/versions.json has a newer release"
    exit 0
fi

# Joins the arguments for a sentence, the releases in backticks.
name_releases() {
    local text="" release
    for release in "$@"; do
        text+="${text:+ and }\`${release}\`"
    done
    printf '%s' "$text"
}

suffix=$(IFS=-; printf '%s' "${new[*]}")
plain=$(printf ' and %s' "${new[@]}")
plain=${plain# and }

branch="auto-bump/webtrees-${suffix}"
push_remote=$(auto_bump_push_remote)

auto_bump_open_pr_guard
auto_bump_current_main_guard
auto_bump_orphan_branch_guard "$branch" "$push_remote"

# The files that the lockstep checks tie to a release. The defaults in
# .env.dist and in the Dockerfile name the release with 'latest' only.
# tests/lockstep/webtrees-bump.sh runs the checks on the result.
for i in "${!new[@]}"; do
    current_re=${old[i]//./\\.}
    sed -i "s/\"webtrees\": \"${current_re}\"/\"webtrees\": \"${new[i]}\"/" dev/versions.json
    sed -i -E "s/^(# Default: |WEBTREES_VERSION=)${current_re}\$/\1${new[i]}/" .env.dist
    sed -i -E "s/^(ARG WEBTREES_VERSION=)${current_re}\$/\1${new[i]}/" Dockerfile
done
python3 scripts/rewrite-readme-badges.py

title="Move the images to webtrees ${plain}"
git checkout -b "$branch"
git add dev/versions.json .env.dist Dockerfile README.md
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

# The run builds the whole catalog, so the rolling tags of every row point at
# one build. With this API version a dispatch answers with the id of the run.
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
released="Upstream released webtrees $(name_releases "${new[@]}")."
pr_body="${released} The files that the lockstep checks tie to a release move from $(name_releases "${old[@]}").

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
    BODY="${released} Pull request: ${pr_url}. ${build_status}" \
    "$(dirname "$0")/file-bump-issue.sh" || status=1

exit "$status"
