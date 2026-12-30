# =============================================================================
# Shared landing helpers for the auto-bump cron scripts.
# =============================================================================
#
# Sourced by both auto-bump landers:
#   * scripts/workflow/land-php-digest-bump.sh   (check-php.yml)
#   * scripts/workflow/batch-bump-webtrees-versions.sh (check-versions.yml)
#
# Both crons open an `auto-bump/<family>-…` branch with a commit that GitHub
# signs, push it over a tokenised remote, open a PR against `main`, and enable
# auto-merge.
# The remote and guard blocks below were byte-near-identical copies that
# had already started to drift. The GH-166 ls-remote hardening landed in
# the php-digest lander but NOT in the webtrees-version batcher.
# Centralising them here means a fix to the guard logic lands in both
# crons at once (GH-171 §1).
#
# TOKEN MODEL: both callers now run under a repo-scoped PAT (COPILOT_PAT),
# NOT the default GITHUB_TOKEN. A GITHUB_TOKEN `gh pr create` is rejected
# by the "Allow GitHub Actions to create and approve pull requests" org
# setting, and a GITHUB_TOKEN-authored PR does not trigger the
# `pull_request` CI the required `ci-test aggregate` check depends on, so
# auto-merge could never satisfy the gate. A PAT-authored PR runs CI
# normally (GH-166/167, GH-171 §2). Because PRs are authored by the
# token owner's user account (not the github-actions app), the open-PR
# guard scopes on the branch PREFIX ALONE — an author filter would never
# match the cron's own PRs. The `auto-bump/` prefix is
# cron-exclusive by convention, and the guard leaves out forks, where
# anybody can use it.
#
# CONTROL FLOW: the guards call `exit` directly (0 = skip cleanly, 1 =
# hard failure for notify-on-failure). Because the callers `source` this
# file, an `exit` here terminates the calling script — which is exactly
# the "skip the whole run" / "fail the whole run" semantics each guard
# needs. A bare `return` falls through so the caller proceeds.

# shellcheck shell=bash

# Publishes the staged change as a commit on a new remote branch through the
# GraphQL `createCommitOnBranch` mutation. GitHub signs a commit created that
# way, so it satisfies the required-signatures rule of `main`, which a plain
# `git commit` of the runner never can (the runner holds no signing key).
# The branch is first pushed at the current HEAD, which carries no new commit,
# and the mutation then adds the commit on top of it. The staged paths and
# their working-tree contents are the change. Only added or modified files are
# supported, which is all the bump scripts produce.
#
# The commit is authored by the owner of the token, so it needs the matching
# sign-off of the DCO check. The helper appends it as the message body and
# takes its value from AUTO_BUMP_SIGNOFF (name and commit address of that
# owner), because the token cannot read the commit address itself.
#
# Reads GITHUB_REPOSITORY and AUTO_BUMP_SIGNOFF from the caller's
# environment and authenticates through GH_TOKEN, as every other gh call of
# the landers does.
#
# Args:
#   $1  branch name to create
#   $2  tokenised push remote (from auto_bump_push_remote)
#   $3  commit headline
auto_bump_signed_commit() {
    local branch=$1 push_remote=$2 headline=$3
    local base_oid staged path contents additions="[]"

    base_oid=$(git rev-parse HEAD)
    git push "$push_remote" "HEAD:refs/heads/${branch}"

    staged=$(git diff --cached --name-only)
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        # An assignment of its own, so a file that cannot be read stops the run.
        contents=$(base64 -w0 < "$path")
        additions=$(jq --arg path "$path" --rawfile contents <(printf '%s' "$contents") \
            '. + [{path: $path, contents: $contents}]' <<<"$additions")
    done <<<"$staged"

    # The contents come over standard input, because one argument of a
    # command has a size limit.
    jq \
        --arg repo "$GITHUB_REPOSITORY" \
        --arg branch "$branch" \
        --arg headline "$headline" \
        --arg signoff "$AUTO_BUMP_SIGNOFF" \
        --arg oid "$base_oid" '{
            query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }",
            variables: {input: {
                branch: {repositoryNameWithOwner: $repo, branchName: $branch},
                message: {headline: $headline, body: ("Signed-off-by: " + $signoff)},
                fileChanges: {additions: .},
                expectedHeadOid: $oid
            }}
        }' <<<"$additions" | gh api graphql --input - >/dev/null || {
        echo "::error::createCommitOnBranch failed for $branch" >&2
        exit 1
    }
}

# Emits the tokenised push remote on stdout. The checkout runs
# persist-credentials: false (zizmor artipacked), so origin carries no
# stored credential; push over an explicit tokenised URL instead (reads
# via git ls-remote stay anonymous on this public repo). GH_TOKEN and
# GITHUB_REPOSITORY are guaranteed set by the caller's top-level `:?`
# guards before this runs.
auto_bump_push_remote() {
    printf 'https://x-access-token:%s@github.com/%s.git\n' "$GH_TOKEN" "$GITHUB_REPOSITORY"
}

# Refuses to open a second auto-bump PR while another one is open, also one
# of the other cron. Each bump publishes the images of its own branch. A
# build from a branch without the change of the open PR would publish the
# older state again and move the rolling tags back. Both workflows share a
# concurrency group, so no bump starts while the other one is on its way to
# its PR. Deferring is safe. Once the open PR merges, the next cron
# re-detects any newer state against the updated baseline and re-bumps.
#
# `--limit 1000` overrides gh's default 30 so a stale auto-bump PR cannot
# be paginated off behind unrelated open PRs.
#
# Stuck-PR safety valve (GH-171 §3): a blocking PR whose auto-merge has
# wedged (e.g. CI stuck, a required check removed) would otherwise make
# every cron iteration exit 0 forever and the wedge would never surface.
# If any matching open PR is older than AUTO_BUMP_STALE_HOURS (default
# 72h), exit 1 so notify-on-failure fires instead of silently skipping.
#
# TRADE-OFF: the wedge is a STANDING condition, so the valve re-fires
# exit 1 on every subsequent cron until a human merges/closes the PR.
# scripts/workflow/notify-on-failure.sh keys its issue title on the
# per-run number and does not dedup, so a long-lived wedge files one
# duplicate tracking issue per day. Surfacing-repeatedly beats the
# pre-GH-171 never-surfacing, but the notifier-side dedup is a separate
# (all-crons) concern tracked in GH-174.
auto_bump_open_pr_guard() {
    local stale_hours="${AUTO_BUMP_STALE_HOURS:-72}"

    local open_prs
    open_prs=$(gh pr list --state open --limit 1000 \
        --json number,headRefName,title,createdAt,isCrossRepository --jq '
        [ .[]
          | select((.headRefName | startswith("auto-bump/")) and (.isCrossRepository | not))
          | "\(.number)\t\(.createdAt)\t\(.headRefName) — \(.title)"
        ] | .[]') || {
        echo "::error::gh pr list failed when probing for open auto-bump PRs" >&2
        exit 1
    }

    [ -n "$open_prs" ] || return 0

    local now stale_cutoff
    now=$(date -u +%s)
    stale_cutoff=$((now - stale_hours * 3600))

    echo "::notice::an open auto-bump PR already exists, skipping to avoid a conflicting second PR:"
    local stuck="" number created rest created_epoch
    while IFS=$'\t' read -r number created rest; do
        [ -n "$number" ] || continue
        printf '%s\n' "$number $rest"
        # A genuinely malformed createdAt fails the parse (date exits
        # non-zero, stderr discarded) and degrades to epoch 0 via the
        # `|| echo 0`; the explicit `-ne 0` then keeps it out of the
        # stuck set so a parse hiccup cannot spuriously page the
        # maintainer. (`.createdAt` from gh is always a valid ISO-8601
        # timestamp for a real PR, so this is pure defence-in-depth.)
        created_epoch=$(date -u -d "$created" +%s 2>/dev/null || echo 0)
        if [ "$created_epoch" -ne 0 ] && [ "$created_epoch" -lt "$stale_cutoff" ]; then
            stuck="${stuck}#${number} "
        fi
    done <<< "$open_prs"

    if [ -n "$stuck" ]; then
        echo "::error::open auto-bump PR(s) ${stuck% } are older than ${stale_hours}h, auto-merge appears stuck. Failing so notify-on-failure fires. Investigate and merge or close the blocking PR(s)." >&2
        exit 1
    fi

    echo "::notice::merge or close the listed PR and the next cron iteration will resume"
    exit 0
}

# Skips the run when its checkout is not the tip of `main`. A run that waited
# in the queue or was started again keeps its first commit, and a build from
# there can publish an older release than `main` names. Call it after the
# open-PR guard, otherwise a PR that merges between the two stays unseen.
auto_bump_current_main_guard() {
    local main
    main=$(git ls-remote origin refs/heads/main | cut -f1) || main=""
    if [ -z "$main" ]; then
        echo "::error::git ls-remote failed for main" >&2
        exit 1
    fi
    if [ "$main" != "$(git rev-parse HEAD)" ]; then
        echo "::notice::main has moved since this run was created, skipping. Start a new run or wait for the next daily one."
        exit 0
    fi
}

# Opens the PR of a pushed bump branch and prints its URL. A failed call
# deletes the branch, so that the next cron starts again.
#
# Args:
#   $1  branch name
#   $2  tokenised push remote (from auto_bump_push_remote)
#   $3  title
#   $4  body
auto_bump_create_pr() {
    local branch=$1 push_remote=$2 title=$3 body=$4
    gh pr create --title "$title" --body "$body" --base main --head "$branch" && return
    echo "::error::gh pr create failed for $branch, deleting the branch so that the next cron starts again" >&2
    git push "$push_remote" --delete "$branch" >&2 \
        || echo "::warning::failed to delete orphan branch $branch, delete it by hand" >&2
    exit 1
}

# Idempotency guard for the content-/version-addressed bump branch. If
# the branch already exists on origin, only a true orphan (branch pushed
# but `gh pr create` never succeeded, so NO PR exists) is safe to delete
# + recreate. A branch with ANY PR — open (prior run), merged (already
# shipped), or closed-not-merged (maintainer rejected the bump) — must
# be preserved.
#
# `git ls-remote --exit-code` returns 0 = ref found, 2 = ref absent, and
# other codes (e.g. 128) on a real network/auth failure. Capture the
# code explicitly (`|| ls_rc=$?` keeps `set -e` from aborting on the
# expected exit-2) and distinguish absent (proceed) from a genuine error
# (bail loud) — a transient ls-remote failure must NOT be mistaken for
# "branch absent" and silently skip the idempotency guard (GH-166).
#
# Args:
#   $1  branch name
#   $2  tokenised push remote (from auto_bump_push_remote)
auto_bump_orphan_branch_guard() {
    local branch=$1 push_remote=$2

    local ls_rc=0
    git ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1 || ls_rc=$?
    if [ "$ls_rc" -eq 0 ]; then
        local pr_count
        pr_count=$(gh pr list --head "$branch" --state all --json number --jq 'length') || {
            echo "::error::gh pr list failed for $branch" >&2
            exit 1
        }
        if [ "$pr_count" != "0" ]; then
            echo "Branch $branch already exists on origin with $pr_count PR(s) (any state) — skipping to preserve PR history"
            exit 0
        fi
        echo "::warning::orphan branch $branch exists without any PR — deleting so the bump can be recreated"
        git push "$push_remote" --delete "$branch" || {
            echo "::warning::failed to delete orphan branch $branch; manual cleanup required"
            exit 1
        }
    elif [ "$ls_rc" -ne 2 ]; then
        echo "::error::git ls-remote failed for $branch with exit code $ls_rc (network/auth?), not the expected 2-for-absent" >&2
        exit 1
    fi
}

# Prints the conclusion of a workflow run once it has one. A failed query
# counts as a run without a conclusion, so a short outage of the API does not
# end the wait.
#
# Args:
#   $1  run id
auto_bump_wait_for_run() {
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

# Builds and publishes the images of the whole catalog from a bump branch and
# waits for the result, so the rolling tags of every row point at one build.
# A bump with a moved release or digest merges only after its build succeeded,
# because the next cron reads the merged state as done and would never build it
# again. With this API version a dispatch answers with the id of the run.
#
# Args:
#   $1  branch name
#
# Sets:
#   build_result  conclusion of the run, "timeout" or "not started"
#   build_status  sentence for the pull request and the tracking issue
# The callers read build_status, shellcheck sees only this file.
# shellcheck disable=SC2034
auto_bump_build() {
    local branch=$1 run_id build_run repair
    run_id=$(gh api --method POST --header 'X-GitHub-Api-Version: 2026-03-10' \
        "repos/${GITHUB_REPOSITORY}/actions/workflows/build.yml/dispatches" \
        --raw-field "ref=${branch}" --jq .workflow_run_id) || run_id=""
    if [ -n "$run_id" ]; then
        build_result=$(auto_bump_wait_for_run "$run_id")
        build_run="https://github.com/${GITHUB_REPOSITORY}/actions/runs/${run_id}"
    else
        build_result="not started"
        build_run="none"
    fi

    repair="fix the cause on this branch, start \`gh workflow run build.yml --ref ${branch}\`, wait for it, run any failed check of this pull request again and merge it."
    case "$build_result" in
        success)
            build_status="The images are published by this run: ${build_run}."
            ;;
        timeout)
            build_status="The image build ${build_run} had not ended when the wait was over, so auto-merge is off. When it ends with success, run any failed check of this pull request again and merge it. Otherwise ${repair}"
            ;;
        *)
            build_status="The image build did not succeed (result: ${build_result}, run: ${build_run}), so auto-merge is off. To finish this, ${repair}"
            ;;
    esac
}

# Asks GitHub to merge the pull request once the CI is green.
#
# Args:
#   $1  pull request URL
#
# Sets:
#   merge_status  sentence for the tracking issue
# Returns 1 when the request is refused, after saying so on the pull request.
# The version bump reads merge_status, shellcheck sees only this file.
# shellcheck disable=SC2034
auto_bump_enable_merge() {
    local pr_url=$1
    if gh pr merge --auto --squash "$pr_url"; then
        merge_status="The pull request merges by itself when the CI is green."
        return 0
    fi
    merge_status="Auto-merge could not be enabled, merge the pull request by hand when the CI is green."
    echo "::error::gh pr merge --auto failed for $pr_url, merge it by hand when the CI is green" >&2
    gh pr comment "$pr_url" --body "$merge_status" \
        || echo "::error::could not comment on $pr_url" >&2
    return 1
}
