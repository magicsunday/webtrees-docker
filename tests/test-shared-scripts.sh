#!/usr/bin/env bash
# Failure-path tests for the workflow-shared scripts under
# `scripts/` and for the parallel runner `tests/lib/run-parallel.sh`.
# Mocks the external commands via a PATH-shimmed stub directory so
# each path can be exercised in isolation. Runs locally via `make ci-shared-scripts-
# tests` and from `ci-test`.
#
# Coverage focus: every defensive branch that the four extracted
# scripts carry comments for. A regression that removes the `||
# true` after grep, the `// empty` jq guard or the ALLOW_MISSING_PIN
# downgrade should fail at least one test here.

set -o errexit -o nounset -o pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo_root"

pass=0
fail=0
results=()

# Shared stub directory: every test resets it, drops in mocks for
# the binaries it needs, and prepends it to PATH so the script
# under test sees the stubs instead of the real binaries.
stub_dir=$(mktemp -d /tmp/wt-shared-scripts.XXXXXX)
trap 'rm -rf "$stub_dir"' EXIT

# The sign-off of the bump commit. The landers refuse to run without it.
export AUTO_BUMP_SIGNOFF='Test User <test@example.invalid>'

reset_stubs() {
    rm -rf "${stub_dir:?}"/*
}

stub() {
    local name=$1 body=$2
    cat > "$stub_dir/$name" <<EOF
#!/usr/bin/env bash
$body
EOF
    chmod +x "$stub_dir/$name"
}

run_test() {
    local name=$1 cmd=$2 expect_rc=$3 expect_in_output=${4:-}
    local out rc
    set +e
    out=$(PATH="$stub_dir:$PATH" eval "$cmd" 2>&1)
    rc=$?
    set -e
    if [ "$rc" != "$expect_rc" ]; then
        echo "FAIL  $name: expected rc=$expect_rc, got rc=$rc"
        echo "      output (last 5 lines):"
        printf '%s\n' "$out" | tail -5 | sed 's/^/        /'
        fail=$((fail + 1))
        results+=("FAIL  $name")
        return
    fi
    # `grep -qF <<<` here-string instead of `printf | grep -qF`
    # pipeline — `grep -q` short-circuits on first match, SIGPIPEs
    # the upstream printf, which under `pipefail` propagates a
    # non-zero exit that the `! ... |` shape silently swallows.
    # AGENTS.md documents this trap.
    if [ -n "$expect_in_output" ] \
        && ! grep -qF "$expect_in_output" <<<"$out"; then
        echo "FAIL  $name: output does not contain '$expect_in_output'"
        echo "      output (last 5 lines):"
        printf '%s\n' "$out" | tail -5 | sed 's/^/        /'
        fail=$((fail + 1))
        results+=("FAIL  $name")
        return
    fi
    echo "PASS  $name"
    pass=$((pass + 1))
    results+=("PASS  $name")
}

# ──────────────────────────────────────────────────────────────────────
# scripts/workflow/check-docker-hub-minor.sh
# ──────────────────────────────────────────────────────────────────────

# curl as the registry answers it: a token, then the whole tag list of
# the repository. $1 is the repository, $2 the JSON value of `tags`, $3
# a header line of the tag list answer.
registry_stub() {
    stub curl "
headers=''
case \"\$*\" in
    *'Authorization: Bearer stub-token'*) authorized=yes ;;
    *) authorized=no ;;
esac
while [ \$# -gt 1 ]; do
    [ \"\$1\" = '-D' ] && headers=\$2
    shift
done
case \"\$1\" in
    'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/$1:pull')
        echo '{\"token\":\"stub-token\"}' ;;
    'https://registry-1.docker.io/v2/library/$1/tags/list')
        [ \"\$authorized\" = yes ] || exit 22
        printf '%s\r\n' 'HTTP/2 200' '${3:-content-type: application/json}' > \"\$headers\"
        echo '{\"name\":\"library/$1\",\"tags\":$2}' ;;
    *) exit 22 ;;
esac
"
}

alpine_check="REPO_NAME=alpine REGEX='^[0-9]+\\.[0-9]+\$' PINNED_MINOR=3.23 ./scripts/workflow/check-docker-hub-minor.sh"
php_check="REPO_NAME=php REGEX='^[0-9]+\\.[0-9]+-fpm-alpine\$' STRIP_SUFFIX='-fpm-alpine\$' ALLOW_MISSING_PIN=1 PINNED_MINOR=8.6 ./scripts/workflow/check-docker-hub-minor.sh"

reset_stubs
registry_stub alpine '["latest","3.23.1","3.24","3.23"]'
run_test \
    "check-docker-hub-minor: the minors of the tag list are printed in version order" \
    "[ \"\$($alpine_check | tr '\n' ' ')\" = '3.23 3.24 ' ]" \
    0

reset_stubs
registry_stub alpine '["3.20"]'
run_test \
    "check-docker-hub-minor: pin missing from listing → ::error:: + exit 1" \
    "$alpine_check" \
    1 "::error::Pinned alpine minor 3.23 not found"

reset_stubs
registry_stub php '["8.4-fpm-alpine"]'
run_test \
    "check-docker-hub-minor: ALLOW_MISSING_PIN=1 downgrades self-test to ::notice::" \
    "$php_check" \
    0 "::notice::Pinned php minor 8.6 not yet"

reset_stubs
stub curl 'exit 22'
run_test \
    "check-docker-hub-minor: no token → ::error:: + exit 1" \
    "$alpine_check" \
    1 "::error::No pull token for library/alpine"

reset_stubs
stub curl 'echo "{}"'
run_test \
    "check-docker-hub-minor: token answer without a token → ::error:: + exit 1" \
    "$alpine_check" \
    1 "::error::No pull token for library/alpine"

reset_stubs
stub curl 'case "$*" in *auth.docker.io*) echo "{\"token\":\"stub-token\"}" ;; *) exit 22 ;; esac'
run_test \
    "check-docker-hub-minor: tag list refused (status 403) → ::error:: + exit 1" \
    "$alpine_check" \
    1 "::error::The tag list of library/alpine could not be read"

reset_stubs
registry_stub alpine '["3.23"]' 'link: </v2/library/alpine/tags/list?n=100&last=3.23>; rel="next"'
run_test \
    "check-docker-hub-minor: tag list with a further page → ::error:: + exit 1" \
    "$alpine_check" \
    1 "::error::The tag list of library/alpine is incomplete"

reset_stubs
registry_stub nginx '["1.27-alpine","1.30-alpine"]'
run_test \
    "check-docker-hub-minor: EVEN_MINORS_ONLY drops odd pin → self-test fails" \
    "REPO_NAME=nginx REGEX='^1\\.[0-9]+-alpine\$' STRIP_SUFFIX='-alpine\$' EVEN_MINORS_ONLY=1 PINNED_MINOR=1.27 ./scripts/workflow/check-docker-hub-minor.sh" \
    1 "::error::Pinned nginx minor 1.27 not found"

reset_stubs
run_test \
    "check-docker-hub-minor: missing REPO_NAME → bail with :? guard" \
    "unset REPO_NAME; REGEX='^[0-9]+\\.[0-9]+\$' PINNED_MINOR=3.23 ./scripts/workflow/check-docker-hub-minor.sh" \
    1 "REPO_NAME"

reset_stubs
registry_stub alpine 'null'
run_test \
    'check-docker-hub-minor: tags=null ends in the self-test' \
    "$alpine_check" \
    1 "::error::Pinned alpine minor 3.23 not found"

reset_stubs
registry_stub php '[]'
run_test \
    "check-docker-hub-minor: ALLOW_MISSING_PIN does NOT mask empty-listing filter regression" \
    "$php_check" \
    1 "::error::Pinned php minor 8.6 not found"

# ──────────────────────────────────────────────────────────────────────
# scripts/workflow/file-bump-issue.sh
# ──────────────────────────────────────────────────────────────────────

# Issue already exists → no-op (no `gh issue create` call)
reset_stubs
# shellcheck disable=SC2016
# Single-quoted body is intentional: `$1`/`$2` are the gh-stub's
# OWN positional args at run time, not values to expand here.
stub gh 'if [ "$1" = "issue" ] && [ "$2" = "list" ]; then echo 1; exit 0; fi
if [ "$1" = "issue" ] && [ "$2" = "create" ]; then echo "ERROR: should not create"; exit 99; fi'
run_test \
    "file-bump-issue: existing issue → no-op (no create call)" \
    "TITLE='Test issue' BODY='body' ./scripts/workflow/file-bump-issue.sh" \
    0 ""

# Issue does not exist → gh issue create invoked
reset_stubs
# The body arrives on stdin, so the stand-in reads it there to check it.
# shellcheck disable=SC2016
stub gh 'if [ "$1" = "issue" ] && [ "$2" = "list" ]; then echo 0; exit 0; fi
if [ "$1" = "issue" ] && [ "$2" = "create" ]; then [ "$(cat)" = body ] || exit 1; echo "https://github.com/test/issue/1"; exit 0; fi'
run_test \
    "file-bump-issue: new issue → gh issue create called" \
    "TITLE='Test issue' BODY='body' ./scripts/workflow/file-bump-issue.sh" \
    0 "https://github.com/test/issue/1"

# gh issue list failure → ::error:: + exit 1
reset_stubs
# shellcheck disable=SC2016
stub gh 'if [ "$1" = "issue" ] && [ "$2" = "list" ]; then exit 1; fi'
run_test \
    "file-bump-issue: gh issue list failure → ::error:: + exit 1" \
    "TITLE='Test issue' BODY='body' ./scripts/workflow/file-bump-issue.sh" \
    1 "::error::gh issue list failed"

# Missing required env var bails out
reset_stubs
run_test \
    "file-bump-issue: missing TITLE → bail with :? guard" \
    "unset TITLE; BODY='body' ./scripts/workflow/file-bump-issue.sh" \
    1 "TITLE"

# ──────────────────────────────────────────────────────────────────────
# scripts/workflow/probe-php-digests.sh
#
# Tests run in a tmp_dir holding a synthetic dev/ directory, so the
# script's relative-path I/O lands on fixture data, not the real repo. GITHUB_OUTPUT points at a
# throwaway file the test inspects after each run.
# ──────────────────────────────────────────────────────────────────────

probe_dir=$(mktemp -d /tmp/wt-probe-php.XXXXXX)
trap 'rm -rf "$stub_dir" "$probe_dir"' EXIT
mkdir -p "$probe_dir/dev" "$probe_dir/scripts/workflow"
cp "$repo_root/scripts/workflow/probe-php-digests.sh" "$probe_dir/scripts/workflow/"
# The scripts keep the digests here, so that two runs on one host do not
# disturb each other.
export NEW_DIGESTS="$probe_dir/new_digests"
export NEW_NGINX_DIGEST="$probe_dir/new_nginx_digest"
printf '{"nginx_base":"1.30"}' > "$probe_dir/dev/nginx-version.json"

probe_setup() {
    local versions_json=$1 digests_lock=$2 nginx_lock=${3-'1.30=sha256:aaa'}
    printf '%s' "$versions_json" > "$probe_dir/dev/versions.json"
    printf '%s' "$digests_lock" > "$probe_dir/dev/php_digests.lock"
    printf '%s\n' "$nginx_lock" > "$probe_dir/dev/nginx_digests.lock"
    : > "$probe_dir/gh_output"
}

# Digest unchanged → no lockfile_dirty, no changes
reset_stubs
stub docker 'echo "sha256:aaa"'
probe_setup '[{"php":"8.5"}]' '8.5=sha256:aaa
'
run_test \
    "probe-php-digests: digest unchanged → no lockfile_dirty, no changes" \
    "cd $probe_dir && GITHUB_OUTPUT=$probe_dir/gh_output ./scripts/workflow/probe-php-digests.sh && ! grep -qF 'lockfile_dirty' $probe_dir/gh_output" \
    0 ""

# Digest changed → lockfile_dirty=true + changes block
reset_stubs
stub docker 'echo "sha256:bbb"'
probe_setup '[{"php":"8.5"}]' '8.5=sha256:aaa
'
run_test \
    "probe-php-digests: digest changed → lockfile_dirty=true + changes emitted" \
    "cd $probe_dir && GITHUB_OUTPUT=$probe_dir/gh_output ./scripts/workflow/probe-php-digests.sh && grep -qF 'lockfile_dirty=true' $probe_dir/gh_output && grep -qF '8.5 (sha256:aaa → sha256:bbb)' $probe_dir/gh_output" \
    0 ""

# New version with no baseline → silent seed, no changes, lockfile_dirty=true
reset_stubs
stub docker 'echo "sha256:ccc"'
probe_setup '[{"php":"8.5"}]' '' '1.30=sha256:ccc'
run_test \
    "probe-php-digests: missing baseline → seed silently (no changes block)" \
    "cd $probe_dir && GITHUB_OUTPUT=$probe_dir/gh_output ./scripts/workflow/probe-php-digests.sh && grep -qF 'lockfile_dirty=true' $probe_dir/gh_output && ! grep -qF 'changes<<EOF' $probe_dir/gh_output" \
    0 "Seeding new digest for 8.5"

# Empty digest from docker buildx inspect → ::error:: + exit 1
reset_stubs
stub docker ''
probe_setup '[{"php":"8.5"}]' ''
run_test \
    "probe-php-digests: empty digest from docker inspect → ::error:: + exit 1" \
    "cd $probe_dir && GITHUB_OUTPUT=$probe_dir/gh_output ./scripts/workflow/probe-php-digests.sh" \
    1 "::error::failed to read digest for php:8.5"

# The nginx image of the pinned minor moved while PHP stayed, which is a
# patch release of nginx.
reset_stubs
stub docker 'case "$*" in *nginx:1.30-alpine*) echo sha256:ddd ;; *) echo sha256:aaa ;; esac'
probe_setup '[{"php":"8.5"}]' '8.5=sha256:aaa
'
run_test \
    "probe-php-digests: nginx digest changed → lockfile_dirty=true + changes emitted" \
    "cd $probe_dir && GITHUB_OUTPUT=$probe_dir/gh_output ./scripts/workflow/probe-php-digests.sh && grep -qF 'lockfile_dirty=true' $probe_dir/gh_output && grep -qF 'nginx 1.30 (sha256:aaa → sha256:ddd)' $probe_dir/gh_output && grep -qxF '1.30=sha256:ddd' $probe_dir/new_nginx_digest" \
    0 ""

# A new pinned minor has no line yet, and the line of the old minor goes.
reset_stubs
stub docker 'echo "sha256:aaa"'
probe_setup '[{"php":"8.5"}]' '8.5=sha256:aaa
' '1.28=sha256:zzz'
run_test \
    "probe-php-digests: nginx without baseline → seed silently and drop the old minor" \
    "cd $probe_dir && GITHUB_OUTPUT=$probe_dir/gh_output ./scripts/workflow/probe-php-digests.sh && grep -qF 'lockfile_dirty=true' $probe_dir/gh_output && ! grep -qF 'changes<<EOF' $probe_dir/gh_output && [ \"\$(cat $probe_dir/new_nginx_digest)\" = 1.30=sha256:aaa ]" \
    0 "Seeding new digest for nginx 1.30"

reset_stubs
stub docker 'case "$*" in *nginx*) : ;; *) echo sha256:aaa ;; esac'
probe_setup '[{"php":"8.5"}]' '8.5=sha256:aaa
'
run_test \
    "probe-php-digests: empty nginx digest → ::error:: + exit 1" \
    "cd $probe_dir && GITHUB_OUTPUT=$probe_dir/gh_output ./scripts/workflow/probe-php-digests.sh" \
    1 "::error::failed to read digest for nginx:1.30-alpine"

reset_stubs
stub docker 'case "$*" in *nginx*) exit 1 ;; *) echo sha256:aaa ;; esac'
probe_setup '[{"php":"8.5"}]' '8.5=sha256:aaa
'
run_test \
    "probe-php-digests: a failing registry call is reported" \
    "cd $probe_dir && GITHUB_OUTPUT=$probe_dir/gh_output ./scripts/workflow/probe-php-digests.sh" \
    1 "::error::failed to read digest for nginx:1.30-alpine"

# Missing GITHUB_OUTPUT env bails via :? guard
reset_stubs
probe_setup '[{"php":"8.5"}]' '8.5=sha256:aaa
'
run_test \
    "probe-php-digests: missing GITHUB_OUTPUT → bail with :? guard" \
    "cd $probe_dir && unset GITHUB_OUTPUT; ./scripts/workflow/probe-php-digests.sh" \
    1 "GITHUB_OUTPUT"

# ──────────────────────────────────────────────────────────────────────
# scripts/workflow/batch-bump-webtrees-versions.sh
#
# Covers the env guards, the choice of the releases, the order of build, pull
# request and auto-merge and the failures of these steps. The guards of scripts/lib/auto-bump-lib.sh
# have their own tests below. tests/lockstep/webtrees-bump.sh covers the
# files that the bump changes.
# ──────────────────────────────────────────────────────────────────────

# Missing GH_TOKEN bails out
reset_stubs
run_test \
    "batch-bump-webtrees-versions: missing GH_TOKEN → bail with :? guard" \
    "(unset GH_TOKEN; ./scripts/workflow/batch-bump-webtrees-versions.sh)" \
    1 "GH_TOKEN"

# Missing AUTO_BUMP_SIGNOFF bails out, so a bump pull request that the DCO
# check would reject is never created.
reset_stubs
run_test \
    "batch-bump-webtrees-versions: missing AUTO_BUMP_SIGNOFF → bail with :? guard" \
    "(unset AUTO_BUMP_SIGNOFF; GH_TOKEN=stub GITHUB_REPOSITORY=o/r ./scripts/workflow/batch-bump-webtrees-versions.sh)" \
    1 "AUTO_BUMP_SIGNOFF"

# A git stub that fakes "branch does not exist on origin" (ls-remote
# exit 2, or BRANCH_RC), "main has not moved" and "staged changes
# present" (diff --cached --quiet exit 1)
# so the happy paths flow through to the signed commit and the push
# without touching a real repo. Single-quoted: $1/$* are the stub's own
# runtime args.
# shellcheck disable=SC2016
git_happy_stub='echo "git $*" >> "${STUB_LOG:-/dev/null}"
case "$1" in
  ls-remote) [ "$2" != --exit-code ] || exit "${BRANCH_RC:-2}"; echo "${MAIN_OID-abc123}	refs/heads/main" ;;
  rev-parse) echo abc123 ;;
  diff) if [ "${3:-}" = "--name-only" ]; then echo "${STUB_STAGED:-dev/php_digests.lock}"; exit 0; fi; exit 1 ;;
  push) echo "git-push $*"; exit 0 ;;
  *) exit 0 ;;
esac'

# The bump runs in a throwaway copy, because the script rewrites files in its
# working directory.
batch_dir=$(mktemp -d /tmp/wt-batch-bump.XXXXXX)
trap 'rm -rf "$stub_dir" "$probe_dir" "$batch_dir"' EXIT

batch_setup() {
    reset_stubs
    mkdir -p "$batch_dir/dev" "$batch_dir/scripts/workflow"
    cp -R "$repo_root/scripts/lib" "$batch_dir/scripts/"
    cp "$repo_root/scripts/rewrite-readme-badges.py" "$batch_dir/scripts/"
    cp "$repo_root/scripts/workflow/batch-bump-webtrees-versions.sh" \
        "$repo_root/scripts/workflow/file-bump-issue.sh" "$batch_dir/scripts/workflow/"
    cp "$repo_root/README.md" "$batch_dir/"
    printf 'WEBTREES_VERSION=2.2.6\n' > "$batch_dir/.env.dist"
    printf 'ARG WEBTREES_VERSION=2.2.6\n' > "$batch_dir/Dockerfile"
    printf '[\n    {"webtrees": "2.2.6", "php": "8.5", "tags": ["latest", "2.2", "2"]},\n    {"webtrees": "2.1.27", "php": "8.4", "tags": ["2.1"]}\n]\n' \
        > "$batch_dir/dev/versions.json"
    : > "$batch_dir/gh.log"
    stub git "$git_happy_stub"
    # shellcheck disable=SC2016
    stub sleep 'echo "sleep $*" >> "$STUB_LOG"'
    # The answers go through the filter of the call, and a failed call prints
    # its error body, as gh does. The run has no conclusion at the first
    # query. RUN_RESULT is the one after it, null is a run that never ends.
    # RELEASES are the tags of the upstream releases. $* and ${@: -1} belong
    # to the stub, which expands them when it runs.
    # shellcheck disable=SC2016
    stub gh 'echo "gh $*" >> "$STUB_LOG"
case "$*" in
  "api repos/fisharebest/webtrees/releases"*)
      [ "${RELEASES_RC:-0}" = 0 ] || { echo "{\"message\":\"Not Found\"}"; exit 1; }
      [ -z "${RELEASES-2.2.8 2.1.27}" ] || printf "%s\n" ${RELEASES-2.2.8 2.1.27} ;;
  "api graphql"*) cat >/dev/null ;;
  "api --method POST --header X-GitHub-Api-Version: 2026-03-10 repos/o/r/actions/workflows/build.yml/dispatches "*)
      [ "${DISPATCH_RC:-0}" = 0 ] || { echo "{\"message\":\"Not Found\"}"; exit 1; }
      jq -rn "{workflow_run_id: 77} | ${@: -1}" ;;
  "api repos/o/r/actions/runs/77 "*)
      result=null
      if [ "$(grep -c "/actions/runs/77 " "$STUB_LOG")" -gt 1 ]; then
          result=${RUN_RESULT-\"success\"}
      elif [ "${FIRST_QUERY_RC:-0}" != 0 ]; then
          echo "{\"message\":\"Not Found\"}"; exit 1
      fi
      jq -rn "{status: \"queued\", conclusion: $result} | ${@: -1}" ;;
  "pr create"*) [ "${CREATE_RC:-0}" = 0 ] || exit 1; echo https://example.invalid/pr/1 ;;
  "pr merge"*) exit "${MERGE_RC:-0}" ;;
  "pr list --head"*) echo 1 ;;
  "pr list"*) printf "%s" "${OPEN_PR:-}" ;;
  "issue list"*) [ "${ISSUE_RC:-0}" = 0 ] || exit 1; echo 0 ;;
  "issue create"*) cat >> "$STUB_LOG" ;;
esac'
}

batch_run="cd $batch_dir && STUB_LOG=$batch_dir/gh.log STUB_STAGED=dev/versions.json GH_TOKEN=stub GITHUB_REPOSITORY=o/r ./scripts/workflow/batch-bump-webtrees-versions.sh"
# Names the calls that change something on GitHub, in their order.
batch_calls="sed -n -E 's/^gh api graphql.*/commit/p; s/^gh api .*dispatches --raw-field (ref=[^ ]*).*/build \1/p; s/^gh (pr create|pr merge|issue create).*/\1/p; s/^(git push).* (--delete .*)/\1 \2/p' $batch_dir/gh.log | tr '\n' '|'"

# The CI of the pull request pulls the images, so the build comes first.
batch_setup
run_test \
    "batch-bump-webtrees-versions: build, then pull request, auto-merge and issue" \
    "($batch_run) >/dev/null && printf 'calls:' && $batch_calls" \
    0 "calls:commit|build ref=auto-bump/webtrees-2.2.8|pr create|pr merge|issue create|"
run_test \
    "batch-bump-webtrees-versions: the branch is pushed to the address with the token" \
    "grep -cxF 'git push https://x-access-token:stub@github.com/o/r.git HEAD:refs/heads/auto-bump/webtrees-2.2.8' $batch_dir/gh.log" \
    0 "1"
run_test \
    "batch-bump-webtrees-versions: the merge is requested with --auto and --squash" \
    "grep -cF 'gh pr merge --auto --squash ' $batch_dir/gh.log" \
    0 "1"
run_test \
    "batch-bump-webtrees-versions: asks again until the run has a conclusion" \
    "grep -cE '^(gh api repos/o/r/actions/runs/77 |sleep )' $batch_dir/gh.log" \
    0 "3"
run_test \
    "batch-bump-webtrees-versions: pull request and issue name the run" \
    "grep -cF 'published by this run: https://github.com/o/r/actions/runs/77.' $batch_dir/gh.log" \
    0 "2"
run_test \
    "batch-bump-webtrees-versions: a release of the newest line leaves the older line" \
    "jq -c 'map([.webtrees, .tags])' $batch_dir/dev/versions.json" \
    0 '[["2.2.8",["latest","2.2","2"]],["2.1.27",["2.1"]]]'
run_test \
    "batch-bump-webtrees-versions: a release of the newest line moves the defaults" \
    "cat $batch_dir/.env.dist $batch_dir/Dockerfile | tr '\n' '|'" \
    0 "WEBTREES_VERSION=2.2.8|ARG WEBTREES_VERSION=2.2.8|"

# The older line carries no 'latest', so the defaults stay.
batch_setup
run_test \
    "batch-bump-webtrees-versions: a release of the older line → build of its own branch" \
    "export RELEASES='2.2.6 2.1.28 2.1.27'; ($batch_run) >/dev/null && printf 'calls:' && $batch_calls" \
    0 "calls:commit|build ref=auto-bump/webtrees-2.1.28|pr create|pr merge|issue create|"
run_test \
    "batch-bump-webtrees-versions: a release of the older line moves only that line" \
    "jq -c 'map([.webtrees, .tags])' $batch_dir/dev/versions.json && cat $batch_dir/.env.dist $batch_dir/Dockerfile | tr '\n' '|'" \
    0 '[["2.2.6",["latest","2.2","2"]],["2.1.28",["2.1"]]]
WEBTREES_VERSION=2.2.6|ARG WEBTREES_VERSION=2.2.6|'

# The list of upstream is not sorted by version.
batch_setup
run_test \
    "batch-bump-webtrees-versions: releases of both lines → one commit and one build" \
    "export RELEASES='2.2.10 2.1.28 2.2.9 2.1.27'; ($batch_run) >/dev/null && printf 'calls:' && $batch_calls" \
    0 "calls:commit|build ref=auto-bump/webtrees-2.1.28-2.2.10|pr create|pr merge|issue create|"
run_test \
    "batch-bump-webtrees-versions: releases of both lines move each line to its newest" \
    "jq -c 'map(.webtrees)' $batch_dir/dev/versions.json" \
    0 '["2.2.10","2.1.28"]'
run_test \
    "batch-bump-webtrees-versions: releases of both lines are named in the title" \
    "grep -cF 'pr create --title Move the images to webtrees 2.1.28 and 2.2.10 ' $batch_dir/gh.log" \
    0 "1"

# A tag of another shape is no release of the catalog.
for releases in "2.2.6 2.1.27 2.1.26" "v2.2.7 2.2.7-beta.1 2.2.8-rc1 2.3.0-alpha 2.2.6"; do
    batch_setup
    run_test \
        "batch-bump-webtrees-versions: releases $releases → nothing to do" \
        "export RELEASES='$releases'; ($batch_run) >/dev/null && printf 'calls:%s.' \"\$($batch_calls)\"" \
        0 "calls:."
done

for failure in "RELEASES_RC=1|a failed query" "RELEASES=|an empty answer"; do
    batch_setup
    run_test \
        "batch-bump-webtrees-versions: ${failure#*|} for the releases → ::error:: + exit 1" \
        "export ${failure%|*}; $batch_run" \
        1 "::error::gh api returned no releases"
done
batch_setup
run_test \
    "batch-bump-webtrees-versions: a failed query does not end the wait" \
    "export FIRST_QUERY_RC=1; $batch_run" \
    0

# Without the images the change must not reach main. The pull request is open
# for the repair, and the texts name the command that starts the build.
batch_setup
run_test \
    "batch-bump-webtrees-versions: a run that never ends is asked for up to the limit" \
    "export RUN_RESULT=null; ($batch_run) >/dev/null 2>&1; grep -c '^sleep 30$' $batch_dir/gh.log" \
    0 "90"

# A file of a bump can be larger than one command argument can be.
reset_stubs
stub git "$git_happy_stub"
# shellcheck disable=SC2016
stub gh 'cat > "$STUB_PAYLOAD"'
payload_dir=$(mktemp -d /tmp/wt-payload.XXXXXX)
head -c 200000 /dev/zero | tr '\0' 'x' > "$payload_dir/large"
run_test \
    "auto-bump-lib: a file above the argument limit reaches the commit" \
    "cd $payload_dir && STUB_STAGED=large STUB_PAYLOAD=$payload_dir/payload.json GH_TOKEN=stub GITHUB_REPOSITORY=o/r AUTO_BUMP_SIGNOFF=x bash -c 'source $repo_root/scripts/lib/auto-bump-lib.sh; auto_bump_signed_commit b title' >/dev/null && jq -r '.variables.input.fileChanges.additions[0].contents | @base64d | length' $payload_dir/payload.json" \
    0 "200000"
run_test \
    "auto-bump-lib: a staged file that cannot be read → no commit is sent" \
    "rm -f $payload_dir/payload.json; cd $payload_dir && ! STUB_STAGED=missing STUB_PAYLOAD=$payload_dir/payload.json GH_TOKEN=stub GITHUB_REPOSITORY=o/r AUTO_BUMP_SIGNOFF=x bash -c 'set -euo pipefail; source $repo_root/scripts/lib/auto-bump-lib.sh; auto_bump_signed_commit b title' >/dev/null 2>&1 && test ! -e $payload_dir/payload.json && echo unsent" \
    0 "unsent"
rm -rf "$payload_dir"

for failure in 'RUN_RESULT=\"failure\"|failure' "RUN_RESULT=null|timeout" "DISPATCH_RC=1|not started"; do
    batch_setup
    run_test \
        "batch-bump-webtrees-versions: build result '${failure#*|}' → ::error:: + exit 1" \
        "export ${failure%|*}; $batch_run" \
        1 "::error::build.yml for auto-bump/webtrees-2.2.8 ended with '${failure#*|}'"
    run_test \
        "batch-bump-webtrees-versions: build result '${failure#*|}' → pull request without auto-merge" \
        "printf 'calls:' && $batch_calls" \
        0 "|pr create|issue create|"
    run_test \
        "batch-bump-webtrees-versions: build result '${failure#*|}' → the texts name the build command" \
        "grep -cF 'gh workflow run build.yml --ref auto-bump/webtrees-2.2.8\`' $batch_dir/gh.log" \
        0 "2"
done

batch_setup
run_test \
    "batch-bump-webtrees-versions: failed auto-merge → ::error:: + exit 1" \
    "export MERGE_RC=1; $batch_run" \
    1 "::error::gh pr merge --auto failed"
run_test \
    "batch-bump-webtrees-versions: failed auto-merge → the issue is filed" \
    "$batch_calls" \
    0 "|issue create|"

run_test \
    "batch-bump-webtrees-versions: failed auto-merge → the pull request announces no merge" \
    "grep -cF 'Auto-merge (squash)' $batch_dir/gh.log || true" \
    0 "0"
run_test \
    "batch-bump-webtrees-versions: failed auto-merge → comment on the pull request" \
    "grep -cF 'gh pr comment https://example.invalid/pr/1 ' $batch_dir/gh.log" \
    0 "1"
run_test \
    "batch-bump-webtrees-versions: failed auto-merge → the issue does not announce a merge" \
    "grep -cF 'Auto-merge could not be enabled' $batch_dir/gh.log && ! grep -F 'merges by itself' $batch_dir/gh.log | grep -qF 'Pull request: '" \
    0 "2"
run_test \
    "batch-bump-webtrees-versions: failed auto-merge → the issue says to merge by hand" \
    "grep -F 'Pull request: ' $batch_dir/gh.log | grep -cF 'merge the pull request by hand'" \
    0 "1"
batch_setup
run_test \
    "batch-bump-webtrees-versions: failed gh pr create → ::error:: + exit 1" \
    "export CREATE_RC=1; $batch_run" \
    1 "::error::gh pr create failed"
run_test \
    "batch-bump-webtrees-versions: failed gh pr create → deletes the branch" \
    "$batch_calls" \
    0 "git push --delete auto-bump/webtrees-2.2.8|"
run_test \
    "batch-bump-webtrees-versions: failed gh pr create → the delete goes to the address with the token" \
    "grep -cxF 'git push https://x-access-token:stub@github.com/o/r.git --delete auto-bump/webtrees-2.2.8' $batch_dir/gh.log" \
    0 "1"

batch_setup
run_test \
    "batch-bump-webtrees-versions: failed tracking issue → exit 1" \
    "export ISSUE_RC=1; $batch_run" \
    1 "::error::gh issue list failed"
run_test \
    "batch-bump-webtrees-versions: failed tracking issue → auto-merge stays on" \
    "$batch_calls" \
    0 "|pr merge|"

for skip in "BRANCH_RC=0|preserve PR history" "MAIN_OID=def456|main has moved"; do
    batch_setup
    run_test \
        "batch-bump-webtrees-versions: ${skip#*|} → exit 0" \
        "export ${skip%|*}; $batch_run" \
        0 "${skip#*|}"
    run_test \
        "batch-bump-webtrees-versions: ${skip#*|} → no commit and no build" \
        "printf 'calls:%s.' \"\$($batch_calls)\"" \
        0 "calls:."
done

batch_setup
run_test \
    "batch-bump-webtrees-versions: open auto-bump PR → no commit and no build" \
    "export OPEN_PR=\$'42\t2999-01-01T00:00:00Z\tauto-bump/php-digests-abc\n'; ($batch_run) && printf 'calls:%s.' \"\$($batch_calls)\"" \
    0 "calls:."

# The first guard that applies names the reason of the skip.
batch_setup
run_test \
    "batch-bump-webtrees-versions: an open auto-bump PR is named before a moved main" \
    "export MAIN_OID=def456 OPEN_PR=\$'42\t2999-01-01T00:00:00Z\tauto-bump/php-digests-abc\n'; $batch_run" \
    0 "an open auto-bump PR already exists"
batch_setup
run_test \
    "batch-bump-webtrees-versions: a moved main is named before an existing branch" \
    "export MAIN_OID=def456 BRANCH_RC=0; $batch_run" \
    0 "main has moved"

batch_setup
run_test \
    "batch-bump-webtrees-versions: release of a new line → ::error:: + exit 1" \
    "export RELEASES='2.3.0 2.2.8'; $batch_run" \
    1 "::error::webtrees 2.3.0 starts a new line"

# Without the common group a digest bump could start its build between the
# build of a release and its pull request.
run_test \
    "check-versions.yml and check-php.yml share a concurrency group" \
    "grep -hxF '    group: auto-bump' .github/workflows/check-versions.yml .github/workflows/check-php.yml | wc -l" \
    0 "2"

# ──────────────────────────────────────────────────────────────────────
# tests/lib/run-parallel.sh: a failed command fails the run, whatever its
# position is, and the other commands still finish and show their output.
# ──────────────────────────────────────────────────────────────────────
reset_stubs
run_test \
    "run-parallel: all commands succeed → exit 0" \
    "LC_ALL=C ./tests/lib/run-parallel.sh 'echo one' 'echo two' | tr '\n' '|'" \
    0 "── echo one|one|── echo two|two|"
# ssh can hand over the locale of another machine.
run_test \
    "run-parallel: a locale that the host does not have adds nothing to the output" \
    "env -u LC_ALL LANG=xx_YY.UTF-8 ./tests/lib/run-parallel.sh 'echo one' | tr '\n' '|'" \
    0 "── echo one|one|"
mkdir "$stub_dir/finished"
run_test \
    "run-parallel: a finished run leaves no logs behind" \
    "TMPDIR=$stub_dir/finished ./tests/lib/run-parallel.sh 'echo one' && rmdir $stub_dir/finished" 0
# The signal arrives while the log directory is made.
mkdir "$stub_dir/early" "$stub_dir/early-mktemp"
# shellcheck disable=SC2016
printf '#!/bin/sh\ndirectory=$(%s "$@")\nkill -TERM "$PPID"\necho "$directory"\n' "$(command -v mktemp)" \
    >"$stub_dir/early-mktemp/mktemp"
chmod +x "$stub_dir/early-mktemp/mktemp"
run_test \
    "run-parallel: a signal right after mktemp leaves no logs behind" \
    "PATH=\"$stub_dir/early-mktemp:\$PATH\" TMPDIR=$stub_dir/early ./tests/lib/run-parallel.sh 'echo one'; test \$? -eq 143 && rmdir $stub_dir/early" \
    0
# The first command ends last, so the order of the arguments differs from the
# order in which the commands end.
run_test \
    "run-parallel: output in the order of the arguments, with stderr, and every failure named" \
    "LC_ALL=C ./tests/lib/run-parallel.sh 'sleep 1; echo slow >&2; exit 3' 'echo fast; exit 4' 2>/dev/null | tr '\n' '|'" \
    1 "── sleep 1; echo slow >&2; exit 3|slow|── echo fast; exit 4|fast|FAILED: sleep 1; echo slow >&2; exit 3|FAILED: echo fast; exit 4|"
for commands in "'echo broken; exit 3' 'sleep 1; echo last'" "'sleep 1; echo last' 'echo broken; exit 3'"; do
    run_test \
        "run-parallel: $commands → exit 1" \
        "./tests/lib/run-parallel.sh $commands" \
        1 "FAILED: echo broken; exit 3"
    run_test \
        "run-parallel: $commands → output of both" \
        "./tests/lib/run-parallel.sh $commands | grep -cxE 'broken|last'" \
        1 "2"
done

# Each command waits for the file of the other one, so the commands succeed
# only when they run at the same time.
meet_dir=$(mktemp -d "$stub_dir/meet.XXXXXX")
meet() { printf "touch %s; timeout 20 sh -c 'until [ -e %s ]; do sleep 0.1; done'" "$meet_dir/$1" "$meet_dir/$2"; }
run_test \
    "run-parallel: the commands run at the same time" \
    "./tests/lib/run-parallel.sh \"$(meet a b)\" \"$(meet b a)\"" \
    0

# An aborted run stops a command that a second runner below make started, lets
# it finish its clean-up and removes the logs. The program that the command
# waits for handles the signal itself, as `docker run` does. The signals race,
# so each abort is repeated.
cat >"$stub_dir/abort.mk" <<'MAKEFILE'
SHELL := /bin/bash
outer:
	./tests/lib/run-parallel.sh "$(MAKE) -f $(firstword $(MAKEFILE_LIST)) inner" 'sleep 5'
inner:
	./tests/lib/run-parallel.sh '$(ABORT_DIR)/command'
MAKEFILE
abort_run() {
    local target_prefix=$1 dir pid
    shift
    dir=$(mktemp -d "$stub_dir/abort.XXXXXX")
    mkdir "$dir/tmp"
    cat >"$dir/command" <<COMMAND
#!/usr/bin/env bash
trap 'sleep 0.3; touch $dir/cleaned' EXIT
echo \$\$ >$dir/pid
bash -c 'trap "exit 0" INT; sleep 5'
touch $dir/went-on
COMMAND
    chmod +x "$dir/command"
    # Job control gives make a process group of its own. A person starts make
    # without the BASH_ENV that a runner above this file sets.
    set -o monitor
    "$@" env -u BASH_ENV TMPDIR="$dir/tmp" make -f "$stub_dir/abort.mk" outer ABORT_DIR="$dir" >/dev/null 2>&1 &
    pid=$!
    set +o monitor
    timeout 20 sh -c "until [ -s '$dir/pid' ]; do sleep 0.1; done"
    kill -TERM -- "$target_prefix$pid"
    wait "$pid" 2>/dev/null || true
    kill -0 "$(cat "$dir/pid")" 2>/dev/null && echo "command still runs"
    [ ! -e "$dir/went-on" ] || echo "command went on"
    [ -e "$dir/cleaned" ] || echo "clean-up of the command cut off"
    [ -z "$(ls -A "$dir/tmp")" ] || echo "logs left behind"
}
abort_runs() { for _ in 1 2 3 4 5; do abort_run "$@"; done; echo "aborted"; }
# A script starts a background command like this.
ignoring_int() { trap '' INT; exec "$@"; }
run_test "run-parallel: abort of make stops nested commands" "abort_runs '' | tr '\n' '|' | grep -x 'aborted|'" 0
run_test "run-parallel: abort of the process group stops nested commands" "abort_runs - | tr '\n' '|' | grep -x 'aborted|'" 0
run_test "run-parallel: abort of a make that ignores INT stops nested commands" "abort_runs '' ignoring_int | tr '\n' '|' | grep -x 'aborted|'" 0

# The status tells a caller that got no signal itself that the run is incomplete.
run_test "run-parallel: aborted run → exit 143" "timeout --preserve-status 1 ./tests/lib/run-parallel.sh 'sleep 5'" 143

# A command that reads its input must not wait for the terminal.
run_test "run-parallel: a command gets an empty standard input" "echo typed | LC_ALL=C ./tests/lib/run-parallel.sh 'cat' | tr '\n' '|' | grep -x '── cat|'" 0

# ──────────────────────────────────────────────────────────────────────
# scripts/lib/pull-or-fail.sh: docker pull wrapper. Failure-path tests
# pin every documented exit:
#   * exit 2 — missing argument
#   * exit 1 — bare-tag `repo:` (no tag)
#   * exit 1 — docker pull fails
#   * exit 0 — happy path
# ──────────────────────────────────────────────────────────────────────

reset_stubs
run_test \
    "pull-or-fail: no args → exit 2 + 'requires exactly one image reference'" \
    "./scripts/lib/pull-or-fail.sh" \
    2 "requires exactly one image reference"

reset_stubs
run_test \
    "pull-or-fail: bare-tag 'repo:' → exit 1 + 'missing a tag'" \
    "./scripts/lib/pull-or-fail.sh ghcr.io/example/foo:" \
    1 "missing a tag"

reset_stubs
# shellcheck disable=SC2016
# `$1` in the stub body is the stub's positional arg, expanded only
# when the stub is invoked. Single-quoting keeps it symbolic through
# the `stub` helper's heredoc.
stub docker '[ "$1" = "pull" ] && exit 1'
run_test \
    "pull-or-fail: pull fails → exit 1 + 'docker pull failed'" \
    "./scripts/lib/pull-or-fail.sh ghcr.io/example/foo:1.0" \
    1 "docker pull failed"

reset_stubs
# shellcheck disable=SC2016
stub docker '[ "$1" = "pull" ] && exit 0'
run_test \
    "pull-or-fail: happy path (pull succeeds) → exit 0" \
    "./scripts/lib/pull-or-fail.sh ghcr.io/example/foo:1.0" \
    0 ""

# ──────────────────────────────────────────────────────────────────────
# scripts/lib/render-make-help.sh: help renderer. `#` chars in
# descriptions (issue refs, $(VAR) refs) must survive the column-split
# unchanged.
# ──────────────────────────────────────────────────────────────────────

reset_stubs
fixture=$(mktemp /tmp/wt-help-fixture.XXXXXX)
cat > "$fixture" <<'FIXTURE'
#### Section A

target-one: ## Mentions $(SOME_VAR) which has a # char.
	echo one

target-two: ## Pure text description.
	echo two

#### Section B

target-three: ## Another with (issue #123) ref.
	echo three
FIXTURE
# shellcheck disable=SC2016
# Expected substring is matched literally; `$(SOME_VAR)` must NOT be
# bash-expanded — that's the regression we're guarding against.
run_test \
    "render-make-help: '#' in \$(VAR) survives column-split" \
    "FYELLOW='' FGREEN='' FRESET='' ./scripts/lib/render-make-help.sh $fixture" \
    0 'Mentions $(SOME_VAR) which has a # char'
run_test \
    "render-make-help: issue refs survive column-split" \
    "FYELLOW='' FGREEN='' FRESET='' ./scripts/lib/render-make-help.sh $fixture" \
    0 "Another with (issue #123) ref"
rm -f "$fixture"

reset_stubs
run_test \
    "render-make-help: no args → exit 1 + 'requires at least one Makefile'" \
    "./scripts/lib/render-make-help.sh" \
    1 "requires at least one Makefile"

# ──────────────────────────────────────────────────────────────────────
# scripts/workflow/land-php-digest-bump.sh
#
# Lands the probe step's digest files on `main` via a PR + auto-merge
# (squash). Tests cover the env `:?` guards, the open-PR /
# branch-history idempotency skips, and the dispatch ↔ auto-merge gate.
# The orphan-delete recreate path is tested on scripts/lib/auto-bump-lib.sh.
#
# Happy-path tests run in a tmp working dir holding `dev/` so the
# lockfile `mv` lands on a throwaway, and seed the new digest files
# the script hashes for its content-addressed branch name.
# ──────────────────────────────────────────────────────────────────────

land_dir=$(mktemp -d /tmp/wt-land-php.XXXXXX)
trap 'rm -rf "$stub_dir" "$probe_dir" "$batch_dir" "$land_dir"' EXIT
mkdir -p "$land_dir/dev" "$land_dir/scripts/workflow" "$land_dir/scripts/lib"
cp "$repo_root/scripts/workflow/land-php-digest-bump.sh" "$land_dir/scripts/workflow/" 2>/dev/null || true
# land-php-digest-bump.sh sources ../lib/auto-bump-lib.sh; the copied
# script resolves it relative to its own dir, so the lib must travel too.
cp "$repo_root/scripts/lib/auto-bump-lib.sh" "$land_dir/scripts/lib/" 2>/dev/null || true

export NEW_DIGESTS="$land_dir/new_digests"
export NEW_NGINX_DIGEST="$land_dir/new_nginx_digest"

land_setup() {
    printf '8.4=sha256:aaa\n8.5=sha256:bbb\n' > "$NEW_DIGESTS"
    printf '8.4=sha256:old\n8.5=sha256:old\n' > "$land_dir/dev/php_digests.lock"
    printf '1.30=sha256:nnn\n' > "$NEW_NGINX_DIGEST"
    printf '1.30=sha256:old\n' > "$land_dir/dev/nginx_digests.lock"
}

# Missing GH_TOKEN bails out before any git/gh work
reset_stubs
run_test \
    "land-php-digest-bump: missing GH_TOKEN → bail with :? guard" \
    "(unset GH_TOKEN; GITHUB_REPOSITORY=o/r ./scripts/workflow/land-php-digest-bump.sh)" \
    1 "GH_TOKEN"

# Missing GITHUB_REPOSITORY bails out
reset_stubs
run_test \
    "land-php-digest-bump: missing GITHUB_REPOSITORY → bail with :? guard" \
    "(unset GITHUB_REPOSITORY; GH_TOKEN=stub ./scripts/workflow/land-php-digest-bump.sh)" \
    1 "GITHUB_REPOSITORY"

# Missing AUTO_BUMP_SIGNOFF bails out before any git/gh work
reset_stubs
run_test \
    "land-php-digest-bump: missing AUTO_BUMP_SIGNOFF → bail with :? guard" \
    "(unset AUTO_BUMP_SIGNOFF; GH_TOKEN=stub GITHUB_REPOSITORY=o/r ./scripts/workflow/land-php-digest-bump.sh)" \
    1 "AUTO_BUMP_SIGNOFF"

# An open bot-authored php-digest auto-bump PR already exists → skip to
# avoid a second conflicting lockfile PR.
reset_stubs
land_setup
# shellcheck disable=SC2016
stub git ':'
# shellcheck disable=SC2016
stub gh 'if [ "$1" = "pr" ] && [ "$2" = "list" ]; then
  echo "42 auto-bump/php-digests-abc — Update dev/php_digests.lock"; exit 0
fi'
run_test \
    "land-php-digest-bump: open auto-bump PR exists → skip (exit 0)" \
    "cd $land_dir && GH_TOKEN=stub GITHUB_REPOSITORY=o/r ./scripts/workflow/land-php-digest-bump.sh" \
    0 "skipping"

# Branch already exists on origin WITH a PR (any state) → skip to
# preserve PR history (closed-not-merged = maintainer rejection).
reset_stubs
land_setup
stub git "export BRANCH_RC=0; $git_happy_stub"
# shellcheck disable=SC2016
stub gh 'if [ "$1" = "pr" ] && [ "$2" = "list" ]; then
  for a in "$@"; do [ "$a" = "--state" ] && state=1; done
  # global open-PR guard passes (empty); branch --head probe returns 1
  if printf "%s\n" "$@" | grep -q -- "--head"; then echo 1; else echo ""; fi
  exit 0
fi'
run_test \
    "land-php-digest-bump: branch exists with PR history → skip (exit 0)" \
    "cd $land_dir && GH_TOKEN=stub GITHUB_REPOSITORY=o/r ./scripts/workflow/land-php-digest-bump.sh" \
    0 "preserve PR history"

# A run on an older main would build the images of an older catalog.
reset_stubs
land_setup
stub git "$git_happy_stub"
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in "pr list") echo "" ;; *) echo "SHOULD-NOT-CALL $*" ;; esac'
run_test \
    "land-php-digest-bump: main has moved → skip without a push" \
    "cd $land_dir && export MAIN_OID=def456 && out=\$(GH_TOKEN=stub GITHUB_REPOSITORY=o/r HAS_CHANGES=true ./scripts/workflow/land-php-digest-bump.sh 2>&1) && ! grep -qE 'SHOULD-NOT-CALL|git-push' <<<\"\$out\" && printf '%s' \"\$out\"" \
    0 "main has moved"

# git ls-remote failing with a real error (network/auth, exit != 0/2)
# must bail loud, NOT be mistaken for "branch absent" and proceed.
reset_stubs
land_setup
# shellcheck disable=SC2016
stub git 'case "$1" in ls-remote) exit 128 ;; *) exit 0 ;; esac'
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in "pr list") echo "" ;; *) ;; esac'
run_test \
    "land-php-digest-bump: ls-remote network error (exit 128) → ::error:: + exit 1" \
    "cd $land_dir && GH_TOKEN=stub GITHUB_REPOSITORY=o/r ./scripts/workflow/land-php-digest-bump.sh" \
    1 "::error::git ls-remote failed"

# The answers of gh for a lander run. The run of the build ends with
# RUN_RESULT, null is a run that never ends.
land_stubs() {
    reset_stubs
    land_setup
    stub git "$git_happy_stub"
    # shellcheck disable=SC2016
    stub sleep ':'
    # shellcheck disable=SC2016
    stub gh 'echo "gh $*" >> "${STUB_LOG:-/dev/null}"
case "$*" in
  "api graphql"*) [ "${COMMIT_RC:-0}" = 0 ] || { cat >/dev/null; exit 1; }; cat > "${STUB_PAYLOAD:-/dev/null}" ;;
  "api --method POST --header X-GitHub-Api-Version: 2026-03-10 repos/o/r/actions/workflows/build.yml/dispatches "*)
      [ "${DISPATCH_RC:-0}" = 0 ] || exit 1
      jq -rn "{workflow_run_id: 77} | ${@: -1}" ;;
  "api repos/o/r/actions/runs/77 "*) jq -rn "{conclusion: ${RUN_RESULT-\"success\"}} | ${@: -1}" ;;
  "pr create"*) echo https://github.com/o/r/pull/7 ;;
  "pr merge"*) [ "${MERGE_RC:-0}" = 0 ] || exit 1; echo "MERGED $*" ;;
  "pr list"*) echo "" ;;
esac'
}

land_run="cd $land_dir && GH_TOKEN=stub GITHUB_REPOSITORY=o/r ./scripts/workflow/land-php-digest-bump.sh"
# Names the calls that change something on GitHub, in their order.
land_calls="sed -n -E 's/^gh api graphql.*/commit/p; s/^gh api .*dispatches --raw-field ref=auto-bump\/php-digests-.*/build/p; s/^gh (pr create|pr merge).*/\1/p' $stub_dir/gh.log | tr '\n' '|'"

# The bump reaches main only with published images, so the build comes first.
land_stubs
run_test \
    "land-php-digest-bump: build, then pull request and auto-merge" \
    "export HAS_CHANGES=true STUB_LOG=$stub_dir/gh.log; ($land_run) >/dev/null && printf 'calls:' && $land_calls" \
    0 "calls:commit|build|pr create|pr merge|"
run_test \
    "land-php-digest-bump: the pull request names the run that published the images" \
    "grep -cF 'published by this run: https://github.com/o/r/actions/runs/77.' $stub_dir/gh.log" \
    0 "1"

# A failed build keeps the digest out of main.
for failure in 'RUN_RESULT=\"failure\"|failure' "RUN_RESULT=null|timeout" "DISPATCH_RC=1|not started"; do
    land_stubs
    run_test \
        "land-php-digest-bump: build result '${failure#*|}' → ::error:: + exit 1" \
        "export ${failure%|*} HAS_CHANGES=true STUB_LOG=$stub_dir/gh.log; $land_run" \
        1 "ended with '${failure#*|}'"
    run_test \
        "land-php-digest-bump: build result '${failure#*|}' → pull request without auto-merge" \
        "printf 'calls:' && $land_calls" \
        0 "|pr create|"
    run_test \
        "land-php-digest-bump: build result '${failure#*|}' → no auto-merge" \
        "grep -c '^gh pr merge' $stub_dir/gh.log || true" \
        0 "0"
    run_test \
        "land-php-digest-bump: build result '${failure#*|}' → the pull request says to merge only after success" \
        "grep -cF 'merge only after a successful build' $stub_dir/gh.log || true" \
        0 "1"
    run_test \
        "land-php-digest-bump: build result '${failure#*|}' → the pull request names the build command" \
        "grep -cE 'gh workflow run build.yml --ref auto-bump/php-digests-[0-9a-f]+' $stub_dir/gh.log" \
        0 "1"
done

land_stubs
run_test \
    "land-php-digest-bump: failed auto-merge → ::error:: + exit 1" \
    "export MERGE_RC=1 HAS_CHANGES=true STUB_LOG=$stub_dir/gh.log; $land_run" \
    1 "gh pr merge --auto failed"
run_test \
    "land-php-digest-bump: failed auto-merge → the pull request announces no merge" \
    "grep -cF 'Auto-merge (squash)' $stub_dir/gh.log || true" \
    0 "0"
run_test \
    "land-php-digest-bump: failed auto-merge → comment on the pull request" \
    "grep -cF 'gh pr comment https://github.com/o/r/pull/7 ' $stub_dir/gh.log" \
    0 "1"

# The bump commit is created through the GraphQL API so that GitHub signs
# it. A local `git commit` would be unsigned and `main` requires signatures,
# so the pull request could never merge. The payload carries the branch, the
# base commit and the base64 content of the staged lockfile.
land_stubs
run_test \
    "land-php-digest-bump: bump commit is created through createCommitOnBranch with the staged lockfile" \
    "cd $land_dir && STUB_PAYLOAD=$stub_dir/payload.json STUB_LOG=$stub_dir/git.log GH_TOKEN=stub GITHUB_REPOSITORY=o/r HAS_CHANGES=true ./scripts/workflow/land-php-digest-bump.sh >/dev/null && jq -e '.variables.input as \$in | \$in.branch.repositoryNameWithOwner == \"o/r\" and (\$in.branch.branchName | startswith(\"auto-bump/php-digests-\")) and \$in.expectedHeadOid == \"abc123\" and (\$in.fileChanges.additions | length) == 1 and \$in.fileChanges.additions[0].path == \"dev/php_digests.lock\" and (\$in.fileChanges.additions[0].contents | @base64d) == \"8.4=sha256:aaa\\n8.5=sha256:bbb\\n\"' $stub_dir/payload.json >/dev/null && jq -e '.variables.input.message | .headline == \"Update the base image digests for a rebuild\" and .body == \"Signed-off-by: Test User <test@example.invalid>\"' $stub_dir/payload.json >/dev/null && echo payload-ok" \
    0 "payload-ok"

land_stubs
run_test \
    "land-php-digest-bump: a moved nginx digest is committed with the PHP one" \
    "cd $land_dir && export STUB_STAGED=\$'dev/nginx_digests.lock\\ndev/php_digests.lock' && STUB_PAYLOAD=$stub_dir/payload.json STUB_LOG=$stub_dir/git.log GH_TOKEN=stub GITHUB_REPOSITORY=o/r HAS_CHANGES=true ./scripts/workflow/land-php-digest-bump.sh >/dev/null && grep -qxF 'git add dev/php_digests.lock dev/nginx_digests.lock' $stub_dir/git.log && jq -e '[.variables.input.fileChanges.additions[] | {path, contents: (.contents | @base64d)}] | .[0] == {path: \"dev/nginx_digests.lock\", contents: \"1.30=sha256:nnn\\n\"} and .[1].path == \"dev/php_digests.lock\"' $stub_dir/payload.json >/dev/null && echo both-ok" \
    0 "both-ok"

# A patch release of nginx alone gets a branch of its own. A name made from the
# PHP digests alone would meet a branch of an earlier bump that still
# exists, and the run would be skipped.
land_branch="jq -r .variables.input.branch.branchName $stub_dir/payload.json"
land_named="cd $land_dir && STUB_PAYLOAD=$stub_dir/payload.json GH_TOKEN=stub GITHUB_REPOSITORY=o/r HAS_CHANGES=true ./scripts/workflow/land-php-digest-bump.sh >/dev/null"
land_stubs
run_test \
    "land-php-digest-bump: a moved nginx digest alone gives another branch name" \
    "($land_named) && first=\$($land_branch) && printf '8.4=sha256:aaa\\n8.5=sha256:bbb\\n' > $NEW_DIGESTS && printf '1.30=sha256:mmm\\n' > $NEW_NGINX_DIGEST && ($land_named) && [ \"\$first\" != \"\$($land_branch)\" ] && echo two-names" \
    0 "two-names"

land_stubs
run_test \
    "land-php-digest-bump: a moved PHP digest alone gives another branch name" \
    "($land_named) && first=\$($land_branch) && printf '8.4=sha256:aaa\\n8.5=sha256:ccc\\n' > $NEW_DIGESTS && printf '1.30=sha256:nnn\\n' > $NEW_NGINX_DIGEST && ($land_named) && [ \"\$first\" != \"\$($land_branch)\" ] && echo two-names" \
    0 "two-names"

land_stubs
command rm -f "$NEW_NGINX_DIGEST"
run_test \
    "land-php-digest-bump: missing nginx digest file → ::error:: + exit 1" \
    "$land_run" \
    1 "new_nginx_digest not found"

# No local commit and no push of a commit. The branch is pushed at the base
# commit only, and the mutation adds the commit on top.
land_stubs
run_test \
    "land-php-digest-bump: never runs a local git commit and pushes the branch at the base commit" \
    "cd $land_dir && STUB_LOG=$stub_dir/git.log GH_TOKEN=stub GITHUB_REPOSITORY=o/r HAS_CHANGES=true ./scripts/workflow/land-php-digest-bump.sh >/dev/null && ! grep -q '^git commit' $stub_dir/git.log && grep -q '^git push .* HEAD:refs/heads/auto-bump/php-digests-' $stub_dir/git.log && echo no-local-commit" \
    0 "no-local-commit"
run_test \
    "land-php-digest-bump: never pushes to main" \
    "! grep -qE '^git push .*(refs/heads/|HEAD:|:)main( |$)' $stub_dir/git.log && echo branch-only" \
    0 "branch-only"

# A rejected mutation fails the run loudly, so notify-on-failure fires.
land_stubs
run_test \
    "land-php-digest-bump: rejected createCommitOnBranch → ::error:: + exit 1" \
    "export COMMIT_RC=1 HAS_CHANGES=true; $land_run" \
    1 "createCommitOnBranch failed"

# Seed path, HAS_CHANGES=false: lands the new-minor seed via PR +
# auto-merge but does NOT dispatch a rebuild (the minor-bump issue
# gates the human review).
land_stubs
run_test \
    "land-php-digest-bump: HAS_CHANGES=false → seed via PR, no dispatch" \
    "cd $land_dir && GH_TOKEN=stub GITHUB_REPOSITORY=o/r HAS_CHANGES=false ./scripts/workflow/land-php-digest-bump.sh" \
    0 "Seed mode: skipping build dispatch"

land_stubs
run_test \
    "land-php-digest-bump: HAS_CHANGES=false → no build, auto-merge" \
    "export HAS_CHANGES=false STUB_LOG=$stub_dir/gh.log; ($land_run) >/dev/null && printf 'calls:' && $land_calls" \
    0 "calls:commit|pr create|pr merge|"
run_test \
    "land-php-digest-bump: HAS_CHANGES=false → the pull request announces no merge" \
    "grep -cF 'Auto-merge (squash)' $stub_dir/gh.log || true" \
    0 "0"

# An open pull request of a version bump blocks the digest bump as well, so
# its images and rolling tags stay. The answer goes through the filter of the
# call.
reset_stubs
land_setup
stub git "$git_happy_stub"
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in
  "pr list") jq -r "${@: -1}" <<<"[{\"number\":42,\"headRefName\":\"auto-bump/webtrees-2.2.9\",\"title\":\"t\",\"createdAt\":\"2999-01-01T00:00:00Z\",\"isCrossRepository\":false}]" ;;
  *) echo "SHOULD-NOT-CALL $*" ;;
esac'
run_test \
    "land-php-digest-bump: open version bump PR → skip" \
    "export HAS_CHANGES=true; $land_run" \
    0 "auto-bump/webtrees-2.2.9"

# ──────────────────────────────────────────────────────────────────────
# scripts/workflow/publish-manifest.sh
#
# Joins the images of the platforms by the digests that the build jobs of
# the same run handed over, so a partial rerun cannot take the image of
# another run.
# ──────────────────────────────────────────────────────────────────────

digest_dir=$(mktemp -d /tmp/wt-digests.XXXXXX)
trap 'rm -rf "$stub_dir" "$probe_dir" "$batch_dir" "$land_dir" "$digest_dir"' EXIT
amd=$(printf 'a%.0s' {1..64})
arm=$(printf 'b%.0s' {1..64})

# docker answers the inspect call with RAW_COUNT attestation manifests.
publish_stubs() {
    reset_stubs
    rm -rf "${digest_dir:?}"/*
    : > "$digest_dir/$amd"
    : > "$digest_dir/$arm"
    # shellcheck disable=SC2016
    stub docker 'case "$3" in
  create) echo "docker $*" >> "$STUB_LOG"; exit "${CREATE_RC:-0}" ;;
  inspect)
      [ "${INSPECT_RC:-0}" = 0 ] || exit 1
      jq -cn --argjson n "${RAW_COUNT:-2}" "{manifests: ([range(\$n) | {annotations: {\"vnd.docker.reference.type\": \"attestation-manifest\"}}] + [{}])}" ;;
esac'
}

publish="STUB_LOG=$stub_dir/docker.log ./scripts/workflow/publish-manifest.sh ghcr.io/o/img $digest_dir 2"

publish_stubs
run_test \
    "publish-manifest: joins the digests under every tag" \
    "$publish 2.2.8-php8.5 latest >/dev/null && cat $stub_dir/docker.log" \
    0 "docker buildx imagetools create -t ghcr.io/o/img:2.2.8-php8.5 -t ghcr.io/o/img:latest ghcr.io/o/img@sha256:$amd ghcr.io/o/img@sha256:$arm"

publish_stubs
rm "$digest_dir/$arm"
run_test \
    "publish-manifest: a missing digest → ::error:: + exit 1" \
    "$publish 2.2.8-php8.5" \
    1 "::error::expected 2 digests"
run_test \
    "publish-manifest: a missing digest → no tag moves" \
    "test ! -e $stub_dir/docker.log && echo untouched" \
    0 "untouched"

publish_stubs
: > "$digest_dir/$(printf 'c%.0s' {1..64})"
run_test \
    "publish-manifest: more digests than platforms → ::error:: + exit 1" \
    "$publish 2.2.8-php8.5" \
    1 "::error::expected 2 digests"

publish_stubs
run_test \
    "publish-manifest: a platform count that is no number → ::error:: + exit 1" \
    "STUB_LOG=$stub_dir/docker.log ./scripts/workflow/publish-manifest.sh ghcr.io/o/img $digest_dir two 2.2.8-php8.5" \
    1 "::error::platform count"
run_test \
    "publish-manifest: a platform count that is no number → no tag moves" \
    "test ! -e $stub_dir/docker.log && echo untouched" \
    0 "untouched"

publish_stubs
run_test \
    "publish-manifest: a platform count of zero → ::error:: + exit 1" \
    "STUB_LOG=$stub_dir/docker.log ./scripts/workflow/publish-manifest.sh ghcr.io/o/img $digest_dir 0 2.2.8-php8.5" \
    1 "::error::platform count"
run_test \
    "publish-manifest: a platform count of zero → no tag moves" \
    "test ! -e $stub_dir/docker.log && echo untouched" \
    0 "untouched"

publish_stubs
run_test \
    "publish-manifest: a later bad tag → ::error:: + exit 1" \
    "$publish 2.2.8-php8.5 'bad tag'" \
    1 "::error::tag"
run_test \
    "publish-manifest: a later bad tag → no tag moves" \
    "test ! -e $stub_dir/docker.log && echo untouched" \
    0 "untouched"

publish_stubs
# The stub expands its own arguments.
# shellcheck disable=SC2016
stub docker 'echo "docker $*" >> "$STUB_LOG"
[ "$3" != inspect ] || jq -cn "{manifests: [range(2) | {annotations: {\"vnd.docker.reference.type\": \"attestation-manifest\"}}]}"'
run_test \
    "publish-manifest: the gate inspects the first tag" \
    "$publish 2.2.8-php8.5 latest >/dev/null && grep -F 'inspect' $stub_dir/docker.log" \
    0 "inspect ghcr.io/o/img:2.2.8-php8.5 --raw"

publish_stubs
: > "$digest_dir/not-a-digest"
rm "$digest_dir/$arm"
run_test \
    "publish-manifest: a file that is no digest → ::error:: + exit 1" \
    "$publish 2.2.8-php8.5" \
    1 "::error::not a digest"

publish_stubs
run_test \
    "publish-manifest: a tag with a space → ::error:: + exit 1" \
    "$publish 'latest --push'" \
    1 "::error::tag"

publish_stubs
run_test \
    "publish-manifest: no tag → exit 1" \
    "$publish" \
    1 "usage"

publish_stubs
run_test \
    "publish-manifest: dropped attestations → ::error:: + exit 1" \
    "export RAW_COUNT=1; $publish 2.2.8-php8.5" \
    1 "carries 1 attestation manifests (expected 2)"

publish_stubs
run_test \
    "publish-manifest: a failed inspect → ::error:: + exit 1" \
    "export INSPECT_RC=1; $publish 2.2.8-php8.5" \
    1 "::error::could not inspect"

publish_stubs
run_test \
    "publish-manifest: a failed create → exit 1 without a gate" \
    "export CREATE_RC=1; $publish 2.2.8-php8.5 || printf 'failed'" \
    0 "failed"

publish_stubs
# shellcheck disable=SC2016
stub docker '[ "$3" = create ] || echo "not json"'
run_test \
    "publish-manifest: an unreadable manifest → ::error:: + exit 1" \
    "$publish 2.2.8-php8.5" \
    1 "::error::could not parse"

# scripts/workflow/write-digest.sh names the file that the manifest job reads.
publish_stubs
run_test \
    "write-digest: writes a file named after the digest" \
    "./scripts/workflow/write-digest.sh sha256:$amd $digest_dir/out && ls $digest_dir/out" \
    0 "$amd"
for digest in "" "sha256:abc" "$amd" "sha256:$amd/../x"; do
    publish_stubs
    run_test \
        "write-digest: '$digest' is no digest → ::error:: + exit 1" \
        "./scripts/workflow/write-digest.sh '$digest' $digest_dir/out" \
        1 "::error::the build handed over no digest"
    run_test \
        "write-digest: '$digest' is no digest → no file" \
        "test ! -e $digest_dir/out && echo none" \
        0 "none"
done

# ──────────────────────────────────────────────────────────────────────
# scripts/workflow/notify-on-failure.sh
#
# Files a tracking issue for a failed run and (optionally) assigns it
# to the Copilot agent. The fix the tests lock: an "agent not enabled"
# assignment failure degrades to a notice (exit 0) so a failure
# notification never turns its own job red, while a genuine token error
# still hard-fails (exit 1). gh is stubbed to drive each branch.
# ──────────────────────────────────────────────────────────────────────

# All notify env vars present except the one under test.
notify_env="WORKFLOW_NAME='Check for PHP updates' RUN_NUMBER=25 RUN_ID=999 RUN_URL=https://x/runs/999 EVENT_NAME=schedule REF_NAME=main GH_REPO=o/r GH_TOKEN=stub"

# Missing WORKFLOW_NAME bails via :? guard
reset_stubs
run_test \
    "notify-on-failure: missing WORKFLOW_NAME → bail with :? guard" \
    "(unset WORKFLOW_NAME; RUN_NUMBER=25 RUN_ID=999 RUN_URL=x EVENT_NAME=schedule REF_NAME=main ./scripts/workflow/notify-on-failure.sh)" \
    1 "WORKFLOW_NAME"

# No COPILOT_PAT → file issue, skip assignment with a notice (exit 0)
reset_stubs
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in
  "run view") echo "- check: https://x/job/1" ;;
  "issue list") echo "" ;;
  "issue create") echo "https://github.com/o/r/issues/1" ;;
  "issue edit") echo "ERROR: should not assign without PAT" >&2; exit 99 ;;
esac'
run_test \
    "notify-on-failure: no COPILOT_PAT → skip assignment with notice (exit 0)" \
    "$notify_env ./scripts/workflow/notify-on-failure.sh" \
    0 "skipping Copilot auto-assignment"

# Copilot agent not enabled (replaceActorsForAssignable) → degrade to a
# notice, exit 0 (the GH-166/167 regression guard).
reset_stubs
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in
  "run view") echo "- check: https://x/job/1" ;;
  "issue list") echo "" ;;
  "issue create") echo "https://github.com/o/r/issues/1" ;;
  "issue edit") echo "GraphQL: Copilot agent is not enabled in this repository. (replaceActorsForAssignable)" >&2; exit 1 ;;
esac'
run_test \
    "notify-on-failure: agent not enabled → notice, exit 0 (no red notify job)" \
    "$notify_env COPILOT_PAT=pat ./scripts/workflow/notify-on-failure.sh" \
    0 "is not enabled in this repository"

# Genuine token misconfiguration → hard-fail (exit 1)
reset_stubs
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in
  "run view") echo "- check: https://x/job/1" ;;
  "issue list") echo "" ;;
  "issue create") echo "https://github.com/o/r/issues/1" ;;
  "issue edit") echo "HTTP 401: Bad credentials" >&2; exit 1 ;;
esac'
run_test \
    "notify-on-failure: real token error → ::error:: + exit 1" \
    "$notify_env COPILOT_PAT=pat ./scripts/workflow/notify-on-failure.sh" \
    1 "::error::Could not assign"

# Transient `gh run view` failure must NOT abort before the issue is
# filed — the notifier degrades to a placeholder and still creates the
# tracking issue (no COPILOT_PAT → assignment skipped).
reset_stubs
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in
  "run view") echo "boom" >&2; exit 1 ;;
  "issue list") echo "" ;;
  "issue create") echo "https://github.com/o/r/issues/1" ;;
esac'
run_test \
    "notify-on-failure: gh run view failure → issue still filed (exit 0)" \
    "$notify_env ./scripts/workflow/notify-on-failure.sh" \
    0 "Issue created: https://github.com/o/r/issues/1"

# Happy path: assignment succeeds → exit 0
reset_stubs
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in
  "run view") echo "- check: https://x/job/1" ;;
  "issue list") echo "" ;;
  "issue create") echo "https://github.com/o/r/issues/1" ;;
  "issue edit") exit 0 ;;
esac'
run_test \
    "notify-on-failure: assignment succeeds → 'Assigned' + exit 0" \
    "$notify_env COPILOT_PAT=pat ./scripts/workflow/notify-on-failure.sh" \
    0 "Assigned https://github.com/o/r/issues/1"

# GH-174: dedup standing failures. The title no longer embeds `run N`,
# so the open-issue probe keys on a STABLE title. A standing daily
# failure must converge on ONE open tracking issue — commented on, never
# re-created. The stub is stateful: run 1 finds no open issue (so it
# files one and drops a marker), run 2 sees the marker (an open issue
# now exists) and must COMMENT, never call `issue create` a second time.
# Two consecutive runs are driven; `issue create` aborts loud if hit
# twice, proving the dedup holds.
reset_stubs
issue_marker="$stub_dir/.gh-issue-open"
# shellcheck disable=SC2016
stub gh "case \"\$1 \$2\" in
  'run view') echo '- check: https://x/job/1' ;;
  'issue list') if [ -f '$issue_marker' ]; then echo 42; fi ;;
  'issue create') if [ -f '$issue_marker' ]; then echo '::error::duplicate issue create' >&2; exit 99; fi; touch '$issue_marker'; echo 'https://github.com/o/r/issues/42' ;;
  'issue comment') echo 'https://github.com/o/r/issues/42#issuecomment-1' ;;
  'issue edit') exit 0 ;;
esac"
run_test \
    "notify-on-failure: standing failure → 2nd run comments, no duplicate (exit 0)" \
    "$notify_env COPILOT_PAT=pat ./scripts/workflow/notify-on-failure.sh >/dev/null && $notify_env RUN_NUMBER=26 COPILOT_PAT=pat ./scripts/workflow/notify-on-failure.sh" \
    0 "Commented on existing issue #42"

# GH-174: the comment path stops BEFORE the Copilot assignment block — a
# recurrence on an already-open, already-triaged issue must not re-file
# AND must not re-assign. Issue is open from the start (probe returns 42);
# both `issue create` and `issue edit` abort loud so a regression that
# fell through either is caught. COPILOT_PAT is set to prove the
# assignment block is skipped by the comment-path `exit 0`, not by a
# missing PAT.
reset_stubs
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in
  "run view") echo "- check: https://x/job/1" ;;
  "issue list") echo "42" ;;
  "issue comment") echo "https://github.com/o/r/issues/42#issuecomment-1" ;;
  "issue create") echo "::error::standing failure must not re-file" >&2; exit 99 ;;
  "issue edit") echo "::error::comment path must not re-assign" >&2; exit 99 ;;
esac'
run_test \
    "notify-on-failure: open issue → comment only, no create + no re-assign (exit 0)" \
    "$notify_env COPILOT_PAT=pat ./scripts/workflow/notify-on-failure.sh" \
    0 "Commented on existing issue #42"

# GH-174: transient single failure with no open issue → file a fresh one
# (the create path is preserved). The probe returns empty; commenting on
# a non-existent issue must never happen.
reset_stubs
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in
  "run view") echo "- check: https://x/job/1" ;;
  "issue list") echo "" ;;
  "issue create") echo "https://github.com/o/r/issues/7" ;;
  "issue comment") echo "::error::must not comment when no open issue" >&2; exit 99 ;;
  "issue edit") exit 0 ;;
esac'
run_test \
    "notify-on-failure: no open issue → create fresh, no comment (exit 0)" \
    "$notify_env COPILOT_PAT=pat ./scripts/workflow/notify-on-failure.sh" \
    0 "Issue created: https://github.com/o/r/issues/7"

# GH-174: the open-issue probe is fatal on a flaky `gh issue list` — a
# transient API error must NOT be misread as "no open issue" and silently
# re-file a duplicate.
reset_stubs
# shellcheck disable=SC2016
stub gh 'case "$1 $2" in
  "run view") echo "- check: https://x/job/1" ;;
  "issue list") echo "boom" >&2; exit 1 ;;
  "issue create") echo "::error::must not create after a failed probe" >&2; exit 99 ;;
esac'
run_test \
    "notify-on-failure: issue-list probe failure → ::error:: + exit 1" \
    "$notify_env COPILOT_PAT=pat ./scripts/workflow/notify-on-failure.sh" \
    1 "::error::gh issue list failed"

# ──────────────────────────────────────────────────────────────────────
# scripts/lib/auto-bump-lib.sh
#
# The four landing blocks both crons share live here (GH-171 §1). The
# functions `exit` directly (sourced into the caller), so each test
# sources the lib and calls the function under a stubbed git/gh PATH and
# asserts the exit code + annotation. Covering the lib directly means the
# webtrees batcher's orphan-branch path is proven too, because it calls
# the very function tested below.
# ──────────────────────────────────────────────────────────────────────

# push-remote helper emits the tokenised URL from GH_TOKEN + repo.
reset_stubs
run_test \
    "auto-bump-lib: auto_bump_push_remote emits tokenised URL" \
    "source ./scripts/lib/auto-bump-lib.sh; GH_TOKEN=secret GITHUB_REPOSITORY=o/r auto_bump_push_remote" \
    0 "https://x-access-token:secret@github.com/o/r.git"

# Orphan guard: ls-remote network/auth error (exit 128) must bail loud,
# NOT be mistaken for "branch absent". This is the GH-166 hardening that
# previously lived only in the php-digest lander; routing both crons
# through this function back-ports it to the webtrees batcher (GH-171 §1).
reset_stubs
# shellcheck disable=SC2016
stub git 'case "$1" in ls-remote) exit 128 ;; *) exit 0 ;; esac'
run_test \
    "auto-bump-lib: orphan guard ls-remote error (128) → ::error:: + exit 1" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_orphan_branch_guard br" \
    1 "::error::git ls-remote failed"

# Orphan guard: branch absent (ls-remote exit 2) → proceed (return 0).
reset_stubs
# shellcheck disable=SC2016
stub git 'case "$1" in ls-remote) exit 2 ;; *) exit 0 ;; esac'
run_test \
    "auto-bump-lib: orphan guard branch absent (exit 2) → proceed (exit 0)" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_orphan_branch_guard br && echo PROCEED" \
    0 "PROCEED"

# Orphan guard: branch exists WITH a PR (any state) → preserve history.
reset_stubs
# shellcheck disable=SC2016
stub git 'case "$1" in ls-remote) exit 0 ;; *) exit 0 ;; esac'
stub gh 'echo 1'
run_test \
    "auto-bump-lib: orphan guard branch+PR → skip (exit 0, preserve)" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_orphan_branch_guard br" \
    0 "preserve PR history"

# Orphan guard: branch exists but the `gh pr list --head` probe fails →
# ::error:: + exit 1. WITHOUT this guard a failed probe would yield an
# empty pr_count, fall into the orphan-delete path, and force-delete a
# branch that may actually carry a PR. (Distinct from the open-PR guard's
# "gh pr list failed when probing" message above — this is the per-branch
# --head probe.)
reset_stubs
# shellcheck disable=SC2016
stub git 'case "$1" in ls-remote) exit 0 ;; *) exit 0 ;; esac'
stub gh 'exit 1'
run_test \
    "auto-bump-lib: orphan guard --head probe failure → ::error:: + exit 1" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_orphan_branch_guard br" \
    1 "::error::gh pr list failed for br"

# Orphan guard: branch exists with NO PR → delete orphan + proceed.
reset_stubs
# shellcheck disable=SC2016
stub git 'case "$1" in ls-remote) exit 0 ;; push) echo "deleted $*"; exit 0 ;; *) exit 0 ;; esac'
stub gh 'echo 0'
run_test \
    "auto-bump-lib: orphan guard branch, no PR → delete + proceed" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_orphan_branch_guard br && echo PROCEED" \
    0 "PROCEED"

# Open-PR guard: no matching open PR → proceed (return 0).
reset_stubs
stub gh 'echo ""'
run_test \
    "auto-bump-lib: open-PR guard no match → proceed (exit 0)" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_open_pr_guard && echo PROCEED" \
    0 "PROCEED"

# Open-PR guard: sees the PR of either cron and no other. The stub runs the
# filter of the guard on a list, as gh does.
reset_stubs
# shellcheck disable=SC2016
stub gh 'while [ "$1" != "--jq" ]; do shift; done
printf "%s" "$PR_LIST" | jq -r "$2"'
for head in auto-bump/webtrees-2.2.8 auto-bump/php-digests-abc; do
    run_test \
        "auto-bump-lib: open-PR guard sees $head" \
        "export PR_LIST='[{\"number\":42,\"createdAt\":\"2999-01-01T00:00:00Z\",\"headRefName\":\"$head\",\"title\":\"t\"}]'; source ./scripts/lib/auto-bump-lib.sh; auto_bump_open_pr_guard" \
        0 "skipping"
done
run_test \
    "auto-bump-lib: open-PR guard ignores forks" \
    "export PR_LIST='[{\"number\":42,\"createdAt\":\"2999-01-01T00:00:00Z\",\"headRefName\":\"auto-bump/x\",\"title\":\"t\",\"isCrossRepository\":true}]'; source ./scripts/lib/auto-bump-lib.sh; auto_bump_open_pr_guard && echo PROCEED" \
    0 "PROCEED"
run_test \
    "auto-bump-lib: open-PR guard ignores other branches" \
    "export PR_LIST='[{\"number\":42,\"createdAt\":\"2999-01-01T00:00:00Z\",\"headRefName\":\"GH-1\",\"title\":\"t\"}]'; source ./scripts/lib/auto-bump-lib.sh; auto_bump_open_pr_guard && echo PROCEED" \
    0 "PROCEED"

# Open-PR guard: gh pr list failure → ::error:: + exit 1.
reset_stubs
stub gh 'exit 1'
run_test \
    "auto-bump-lib: open-PR guard gh failure → ::error:: + exit 1" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_open_pr_guard" \
    1 "::error::gh pr list failed"

# Open-PR guard: a FRESH open PR (created an hour ago) → normal skip
# (exit 0). The stub emits the lib's tab-delimited number/createdAt/rest.
reset_stubs
# shellcheck disable=SC2016
stub gh 'printf "43\t%s\tauto-bump/php-digests-xyz — fresh\n" "$(date -u -d @$(( $(date +%s) - 3600 )) +%Y-%m-%dT%H:%M:%SZ)"'
run_test \
    "auto-bump-lib: open-PR guard fresh PR → skip (exit 0)" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_open_pr_guard" \
    0 "skipping"

# Open-PR guard stuck valve: a stale open PR (older than the 72h default)
# → ::error:: + exit 1 so notify-on-failure fires (GH-171 §3).
reset_stubs
# shellcheck disable=SC2016
stub gh 'printf "42\t2020-01-01T00:00:00Z\tauto-bump/php-digests-abc — stale\n"'
run_test \
    "auto-bump-lib: open-PR guard stale PR → ::error:: stuck + exit 1" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_open_pr_guard" \
    1 "auto-merge appears stuck"

# Open-PR guard stuck valve is configurable: a 2020 PR is NOT stale when
# AUTO_BUMP_STALE_HOURS is cranked past its age → normal skip (exit 0).
reset_stubs
# shellcheck disable=SC2016
stub gh 'printf "42\t2020-01-01T00:00:00Z\tauto-bump/php-digests-abc — old-but-tolerated\n"'
run_test \
    "auto-bump-lib: open-PR guard AUTO_BUMP_STALE_HOURS override tolerates age" \
    "source ./scripts/lib/auto-bump-lib.sh; AUTO_BUMP_STALE_HOURS=10000000 auto_bump_open_pr_guard" \
    0 "skipping"

# Current-main guard: an unreadable main is an error and not "moved".
reset_stubs
# shellcheck disable=SC2016
stub git 'case "$1" in ls-remote) exit 128 ;; *) echo abc123 ;; esac'
run_test \
    "auto-bump-lib: current-main guard ls-remote error → ::error:: + exit 1" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_current_main_guard" \
    1 "::error::git ls-remote failed for main"

# Orphan-delete failure must exit 1 (not silently proceed) so a
# half-cleaned branch surfaces via notify-on-failure. ls-remote=0 + no PR
# + a failing `git push --delete` drives the handler. Distinct from the
# token-leak test below, which swallows the exit code to isolate the
# no-leak assertion — this case pins the exit code itself.
reset_stubs
# shellcheck disable=SC2016
stub git 'case "$1" in ls-remote) exit 0 ;; push) exit 1 ;; *) exit 0 ;; esac'
stub gh 'echo 0'
run_test \
    "auto-bump-lib: orphan-delete push failure → ::warning:: + exit 1" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_orphan_branch_guard br" \
    1 "failed to delete orphan branch"

# Token-leak guard: the orphan-delete failure branch must report the
# branch name only, never the tokenised push remote. A regression that
# echoed $push_remote into a diagnostic would leak the PAT into the run
# log. ls-remote=0 + no PR + a failing `git push --delete` drives that
# branch; assert the secret sentinel never appears in the output.
reset_stubs
# shellcheck disable=SC2016
stub git 'case "$1" in ls-remote) exit 0 ;; push) exit 1 ;; *) exit 0 ;; esac'
stub gh 'echo 0'
# `|| true` swallows the guard's intended exit 1 (delete-failure) so the
# grep below — not pipefail on the failure path — decides the result:
# exit 1 (FAIL) only if the token sentinel leaked into the output.
run_test \
    "auto-bump-lib: orphan-delete failure never echoes the token" \
    "source ./scripts/lib/auto-bump-lib.sh; o=\$(GH_TOKEN=SECRETTOKEN GITHUB_REPOSITORY=o/r auto_bump_orphan_branch_guard br 2>&1) || true; if grep -q SECRETTOKEN <<<\"\$o\"; then exit 1; fi" \
    0 ""

# Malformed createdAt must degrade to epoch 0 (treated as fresh, never
# stuck) and must NOT execute — the value is double-quoted into `date`,
# never eval'd. A garbage timestamp drives the `|| echo 0` fallback.
reset_stubs
# shellcheck disable=SC2016
stub gh 'printf "44\tnot-a-real-date\tauto-bump/php-digests-zzz — malformed ts\n"'
run_test \
    "auto-bump-lib: malformed createdAt degrades to fresh (exit 0)" \
    "source ./scripts/lib/auto-bump-lib.sh; auto_bump_open_pr_guard" \
    0 "skipping"

# ──────────────────────────────────────────────────────────────────────
# scripts/bump/bump-mariadb.sh + bump-nginx.sh (operator docker wrappers)
# ──────────────────────────────────────────────────────────────────────

# Both wrappers mount the repo root at /app and run their Python bump
# from there, so the `-v` source MUST be the repo top — the directory
# that holds scripts/bump, not the scripts/ subdir the
# wrapper lives two levels under. Grouping the scripts into scripts/bump/
# (GH-121) added a directory level; a wrapper still walking a single `..`
# mounts scripts/, where the container can neither load the .py nor see
# the compose files. Stub docker to inspect the -v source and assert that
# it is the repo top.
# shellcheck disable=SC2016
_bump_mount_probe='src=""; while [ $# -gt 0 ]; do if [ "$1" = "-v" ]; then src="${2%%:*}"; fi; shift; done; if [ -d "$src/scripts/bump" ]; then echo MOUNT_OK; else echo "MOUNT_BAD=$src"; fi'

reset_stubs
stub docker "$_bump_mount_probe"
run_test \
    "bump-mariadb.sh: mounts the repo root (not scripts/) at /app" \
    "./scripts/bump/bump-mariadb.sh 11.9" \
    0 "MOUNT_OK"

reset_stubs
stub docker "$_bump_mount_probe"
run_test \
    "bump-nginx.sh: mounts the repo root (not scripts/) at /app" \
    "./scripts/bump/bump-nginx.sh 1.32" \
    0 "MOUNT_OK"

# ──────────────────────────────────────────────────────────────────────
# build/install-application.sh
# ──────────────────────────────────────────────────────────────────────

# The stub stands in for a composer run that replaces the webtrees package
# directory, as happens when the patch list of the manifest changed. It
# recreates the package unless COMPOSER_GONE is set, fails with COMPOSER_RC and
# takes COMPOSER_SLEEP seconds first. A run that would only skip a failing patch
# is logged as such. The dry run only ends with COMPOSER_LOCK_RC.
# The stub body expands when it runs.
# shellcheck disable=SC2016
install_stub='package=app/vendor/fisharebest/webtrees
echo "$*" >> "${COMPOSER_LOG:-/dev/null}"
case "$*" in *--dry-run*) echo "composer checked $(cat "$3/composer.json" "$3/composer.lock")"; exit "${COMPOSER_LOCK_RC:-0}" ;; esac
[ -n "${COMPOSER_EXIT_ON_PATCH_FAILURE:-}" ] || echo "skips patches" >> "${COMPOSER_LOG:-/dev/null}"
[ -z "${COMPOSER_MARKER:-}" ] || : >"$COMPOSER_MARKER"
sleep "${COMPOSER_SLEEP:-0}"
rm -rf "$package"
[ "${COMPOSER_BLOCKS:-0}" != 1 ] || { : >"$package"; exit "${COMPOSER_RC:-0}"; }
[ "${COMPOSER_GONE:-0}" = 1 ] || mkdir -p "$package/data"
[ -z "${COMPOSER_SHIPS:-}" ] || for file in $COMPOSER_SHIPS; do echo shipped >"$package/data/$file"; done
exit "${COMPOSER_RC:-0}"'
reset_stubs
stub composer "$install_stub"
stub patch ''
install_sandbox="$stub_dir/sandbox"
install_data=app/vendor/fisharebest/webtrees/data
mkdir -p "$install_sandbox/scripts/build" "$install_sandbox/scripts/lib" \
    "$install_sandbox/setup/public" "$install_sandbox/setup/patches" \
    "$install_sandbox/app/public"
cp scripts/build/install-application.sh scripts/build/composer-install.sh \
    scripts/build/composer-update.sh "$install_sandbox/scripts/build/"
cp scripts/lib/keep-webtrees-data.sh "$install_sandbox/scripts/lib/"
cat > "$install_sandbox/scripts/configuration" <<'EOF'
APP_DIR="$PWD/app"
WEBTREES_VERSION=2.2.6
USE_EXISTING_DB=0
LOCAL_USER_ID=${TEST_UID:-$(id -u)}
LOCAL_GROUP_ID=${TEST_GID:-$(id -g)}
validate_environment() { :; }
log_success() { echo "$*"; }
log_warning() { echo "$*"; }
log_error() { echo "$*" >&2; }
EOF
touch "$install_sandbox/setup/public/index.php" \
    "$install_sandbox/setup/composer-core-2.2.json" \
    "$install_sandbox/setup/patches/first.patch"

# Every case starts from a package that holds data, so no case depends on the
# state another one left behind.
seed_install_data() {
    rm -rf "$install_sandbox/app/vendor" "$install_sandbox/app/webtrees-data.kept"
    mkdir -p "$install_sandbox/$install_data/media" "$install_sandbox/$install_data/cache"
    touch "$install_sandbox/$install_data/media/kept" \
        "$install_sandbox/$install_data/cache/stale"
}

# A repeated install into an existing app/ must deliver a patch that was
# added since the first run to the path the composer manifest names.
run_test \
    "install-application.sh: a repeated install delivers a patch added since" \
    "cd '$install_sandbox' && ./scripts/build/install-application.sh && touch setup/patches/added.patch && ./scripts/build/install-application.sh && test -f app/patches/added.patch" \
    0

run_test \
    "install-application.sh: a reinstalled package keeps its data directory" \
    "seed_install_data && cd '$install_sandbox' && rm -f composer.log && COMPOSER_LOG=composer.log ./scripts/build/install-application.sh && test -f $install_data/media/kept && grep -qxF 'install -d $install_sandbox/app --no-ansi --no-interaction' composer.log" \
    0

# The directory is back in place before the later steps of the script run, so
# they act on it and not on the fresh one of the package.
run_test \
    "install-application.sh: the restored data directory gets the later setup steps" \
    "seed_install_data && cd '$install_sandbox' && ./scripts/build/install-application.sh && test ! -e $install_data/cache/stale && test -d $install_data/cache && test -f $install_data/media/kept" \
    0

run_test \
    "install-application.sh: a failing composer run keeps the data directory and its status" \
    "seed_install_data && cd '$install_sandbox' && rm -f composer.log && status=0; COMPOSER_LOG=composer.log COMPOSER_RC=7 ./scripts/build/install-application.sh || status=\$?; test \$status -eq 7 && grep -q '^install ' composer.log && test -f $install_data/media/kept && test ! -e app/webtrees-data.kept" \
    0

# A composer run can remove the package and fail before it installs it again.
run_test \
    "install-application.sh: data comes back when composer removed the package and failed" \
    "seed_install_data && cd '$install_sandbox' && rm -f composer.log && status=0; COMPOSER_LOG=composer.log COMPOSER_GONE=1 COMPOSER_RC=7 ./scripts/build/install-application.sh || status=\$?; test \$status -eq 7 && grep -q '^install ' composer.log && test -f $install_data/media/kept && test ! -e app/webtrees-data.kept" \
    0

# The setup wizard of webtrees writes into data/, so its owner and mode are set.
# Only root may give files away, so a stand-in records the call. It stays out of
# the stub directory, which later cases search too.
mkdir "$stub_dir/owner"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "$*" >>"$CHOWN_LOG"\n' >"$stub_dir/owner/chown"
chmod +x "$stub_dir/owner/chown"
run_test \
    "install-application.sh: data/ gets the user and group of the settings" \
    "seed_install_data && chmod 0700 '$install_sandbox/$install_data' && cd '$install_sandbox' && rm -f chown.log && PATH=\"$stub_dir/owner:\$PATH\" CHOWN_LOG=\"\$PWD/chown.log\" TEST_UID=4242 TEST_GID=4343 ./scripts/build/install-application.sh && grep -qxF '4242:4343 $install_sandbox/$install_data' chown.log" \
    0
run_test \
    "install-application.sh: the user and the group can write into data/" \
    "stat -c %a '$install_sandbox/$install_data' | grep -x '77[0-7]'" \
    0

# A file in the place of the package keeps the directory from going back.
run_test \
    "install-application.sh: a restore that fails keeps the status of composer" \
    "seed_install_data && cd '$install_sandbox' && status=0; COMPOSER_BLOCKS=1 COMPOSER_RC=7 ./scripts/build/install-application.sh 2>composer.err || status=\$?; test \$status -eq 7 && grep -q 'stays in' composer.err && test -f app/webtrees-data.kept/media/kept" \
    0
run_test \
    "install-application.sh: a restore that fails ends a successful composer run with an error" \
    "seed_install_data && cd '$install_sandbox' && ! COMPOSER_BLOCKS=1 ./scripts/build/install-application.sh && test -f app/webtrees-data.kept/media/kept" \
    0

run_test \
    "install-application.sh: a leftover from an interrupted run stops it before composer" \
    "seed_install_data && cd '$install_sandbox' && mkdir app/webtrees-data.kept && ./scripts/build/install-application.sh" \
    1 "$install_sandbox/app/webtrees-data.kept is left from an interrupted run. Make sure that no Composer runs any more, remove $install_sandbox/$install_data if it exists and move the parked folder to that path."
run_test \
    "install-application.sh: a leftover from an interrupted run keeps composer from running" \
    "seed_install_data && cd '$install_sandbox' && mkdir app/webtrees-data.kept && rm -f composer.log && ! COMPOSER_LOG=composer.log ./scripts/build/install-application.sh && test ! -e composer.log && test -f $install_data/media/kept" \
    0

# The patch plugin removes the package before Composer refuses the lock file, so
# the script has to find out first.
seed_locked_install() {
    seed_install_data
    rm -rf "$install_sandbox/app/patches" "$install_sandbox/app/public/index.php" "$install_sandbox/probe"
    mkdir "$install_sandbox/probe"
    echo "new manifest" > "$install_sandbox/setup/composer-core-2.2.json"
    echo "old manifest" > "$install_sandbox/app/composer.json"
    echo "old lock" > "$install_sandbox/app/composer.lock"
    rm -f "$install_sandbox/composer.log"
}
run_test \
    "install-application.sh: a lock file that the new manifest refuses stops it" \
    "seed_locked_install && cd '$install_sandbox' && COMPOSER_LOG=composer.log COMPOSER_LOCK_RC=4 ./scripts/build/install-application.sh" \
    1 'Follow "Updating an older instance"'
run_test \
    "install-application.sh: a refused lock file leaves the manifest and the package alone" \
    "cd '$install_sandbox' && test \"\$(cat app/composer.json)\" = 'old manifest' && test -e $install_data/cache/stale && test \"\$(wc -l < composer.log)\" -eq 1 && grep -q -- '--no-plugins' composer.log" \
    0
run_test \
    "install-application.sh: Composer checks the lock file against the new manifest" \
    "seed_locked_install && cd '$install_sandbox' && COMPOSER_LOCK_RC=4 ./scripts/build/install-application.sh 2>&1 | tr '\n' ' '" \
    1 "composer checked new manifest old lock"
seed_locked_install
run_test \
    "install-application.sh: the refusal says what was left alone" \
    "cd '$install_sandbox' && COMPOSER_LOCK_RC=4 ./scripts/build/install-application.sh" \
    1 "The manifest and the packages were not changed."
seed_locked_install
run_test \
    "install-application.sh: a refused lock file leaves no patches, front controller or temporary directory" \
    "cd '$install_sandbox' && ! TMPDIR=\"\$PWD/probe\" COMPOSER_LOCK_RC=4 ./scripts/build/install-application.sh && test ! -e app/patches && test ! -e app/public/index.php && test -z \"\$(ls -A probe)\"" \
    0
run_test \
    "install-application.sh: a lock file that fits the new manifest is installed" \
    "seed_locked_install && cd '$install_sandbox' && COMPOSER_LOG=composer.log ./scripts/build/install-application.sh && test \"\$(cat app/composer.json)\" = 'new manifest' && grep -qxF 'install -d $install_sandbox/app --no-ansi --no-interaction' composer.log" \
    0
rm "$install_sandbox/app/composer.lock"

# The media mount of the development setup creates data/ before composer has
# installed the package, so the parked directory lacks the files of webtrees.
run_test \
    "composer-install.sh: the files of the package reach a data directory that lacks them" \
    "rm -rf '$install_sandbox/app/vendor' '$install_sandbox/app/webtrees-data.kept' && mkdir -p '$install_sandbox/$install_data/media' && cd '$install_sandbox' && APP_DIR=\"\$PWD/app\" COMPOSER_SHIPS='.htaccess index.php' ./scripts/build/composer-install.sh && test -f $install_data/.htaccess && test -f $install_data/index.php && test -d $install_data/media" \
    0
run_test \
    "composer-install.sh: a file of the data directory wins over the one of the package" \
    "seed_install_data && cd '$install_sandbox' && echo own >$install_data/index.php && APP_DIR=\"\$PWD/app\" COMPOSER_SHIPS=index.php ./scripts/build/composer-install.sh && grep -qx own $install_data/index.php" \
    0

for composer_script in composer-install.sh composer-update.sh; do
    composer_subcommand=${composer_script#composer-}
    composer_subcommand=${composer_subcommand%.sh}
    run_test \
        "$composer_script: a reinstalled package keeps its data directory" \
        "seed_install_data && cd '$install_sandbox' && rm -f composer.log && COMPOSER_LOG=composer.log APP_DIR=\"\$PWD/app\" ./scripts/build/$composer_script && test -f $install_data/media/kept && test ! -e app/webtrees-data.kept && grep -qxF '$composer_subcommand -d $install_sandbox/app' composer.log" \
        0
    run_test \
        "$composer_script: a patch that fails ends the composer run" \
        "cd '$install_sandbox' && ! grep -qxF 'skips patches' composer.log" \
        0
done

# Composer succeeds here, so only the failed restore can make the script fail.
run_test \
    "composer-install.sh: a restore that fails ends it with an error" \
    "seed_install_data && cd '$install_sandbox' && status=0; COMPOSER_BLOCKS=1 APP_DIR=\"\$PWD/app\" ./scripts/build/composer-install.sh || status=\$?; test \$status -ne 0 && test -f app/webtrees-data.kept/media/kept" \
    0

# A link to a folder that does not exist stands for a copy that fails.
run_test \
    "composer-install.sh: a file of the package that cannot be copied ends it with an error" \
    "seed_install_data && cd '$install_sandbox' && ln -s /nonexistent/index.php $install_data/index.php; status=0; APP_DIR=\"\$PWD/app\" COMPOSER_SHIPS=index.php ./scripts/build/composer-install.sh || status=\$?; test \$status -ne 0 && test -f app/webtrees-data.kept/media/kept" \
    0

# A copy that breaks off leaves a part of the file behind. Only the copy into the
# parked directory fails, as this stand-in writes it.
mkdir "$stub_dir/broken-copy"
# shellcheck disable=SC2016
printf '#!/bin/sh\ncase "$2" in */webtrees-data.kept/) printf part >"$2${1##*/}"; exit 1 ;; esac\nexec %s "$@"\n' \
    "$(command -v cp)" >"$stub_dir/broken-copy/cp"
chmod +x "$stub_dir/broken-copy/cp"
run_test \
    "composer-install.sh: a copy that breaks off leaves no part of the file" \
    "seed_install_data && cd '$install_sandbox' && status=0; PATH=\"$stub_dir/broken-copy:\$PATH\" APP_DIR=\"\$PWD/app\" COMPOSER_SHIPS=index.php ./scripts/build/composer-install.sh || status=\$?; test \$status -ne 0 && test -d app/webtrees-data.kept && test ! -e app/webtrees-data.kept/index.php" \
    0

# This directory is the whole search path, so the program patch is missing.
mkdir -p "$stub_dir/without-patch"
ln -s "$(command -v bash)" "$stub_dir/composer" "$stub_dir/without-patch/"
run_test \
    "composer-install.sh: a buildbox without the program patch stops it" \
    "seed_install_data && cd '$install_sandbox' && rm -f composer.log && COMPOSER_LOG=composer.log APP_DIR=\"\$PWD/app\" PATH='$stub_dir/without-patch' ./scripts/build/composer-install.sh" \
    1 'run "make build" first'
run_test \
    "composer-install.sh: a buildbox without the program patch keeps composer from running" \
    "cd '$install_sandbox' && test ! -e composer.log && test -f $install_data/media/kept" \
    0

# A script that is stopped while composer still runs must not put data/ back
# under the running composer, which replaces the package when it finishes.
run_test \
    "install-application.sh: a stop while composer runs keeps the data parked" \
    "seed_install_data && cd '$install_sandbox' && rm -f composer.started && { COMPOSER_MARKER=composer.started COMPOSER_SLEEP=2 ./scripts/build/install-application.sh >/dev/null 2>&1 & install_pid=\$!; for try in \$(seq 100); do test -e composer.started && break; sleep 0.1; done; test -e composer.started; started=\$?; kill -TERM \$install_pid; wait \$install_pid 2>/dev/null; sleep 3; test \$started -eq 0; } && test -f app/webtrees-data.kept/media/kept" \
    0

# ──────────────────────────────────────────────────────────────────────
# build/update-languages.sh
# ──────────────────────────────────────────────────────────────────────

# The git stub hangs in the subcommand that GIT_HANGS names. The timeout stub
# keeps the real behavior and shortens the limit.
cp scripts/build/update-languages.sh "$install_sandbox/scripts/build/"
real_timeout=$(command -v timeout)
stub timeout "shift; exec '$real_timeout' 1 \"\$@\""
stub setfacl ''
# shellcheck disable=SC2016  # expansions belong to the generated git stub
stub git '[ "$1" != "${GIT_HANGS:-}" ] || exec sleep 20
[ "$1" != "${GIT_FAILS:-}" ] || exit 1
[ "$1" != clone ] || mkdir -p "${@: -1}/resources/lang/de"
[ "$1" != sparse-checkout ] || [ "$*" != "sparse-checkout set --no-cone /resources/lang" ] || touch sparse
[ "$1" != checkout ] || [ ! -f sparse ] || touch resources/lang/de/messages.po'
mkdir "$install_sandbox/tmp" "$install_sandbox/webtrees-languages"
touch "$install_sandbox/webtrees-languages/kept"
languages_run="rm -rf '$install_sandbox/$install_data/../resources' && cd '$install_sandbox' && TMPDIR=\"\$PWD/tmp\" APP_DIR=./app LOCAL_GROUP_NAME=staff"
languages_left="test -f '$install_sandbox/webtrees-languages/kept' && test -z \"\$(ls -A '$install_sandbox/tmp')\""

run_test \
    "update-languages.sh: the language files arrive in the package" \
    "$languages_run ./scripts/build/update-languages.sh && test -f app/vendor/fisharebest/webtrees/resources/lang/de/messages.po" \
    0
run_test \
    "update-languages.sh: a directory webtrees-languages stays, the checkout goes" \
    "$languages_left" \
    0
run_test \
    "update-languages.sh: a failed git sparse-checkout ends the run" \
    "$languages_run GIT_FAILS=sparse-checkout ./scripts/build/update-languages.sh" \
    1
run_test \
    "update-languages.sh: a failed git sparse-checkout leaves no checkout behind" \
    "$languages_left" \
    0
# The run fails inside the checkout, from where a relative path does not lead to it.
run_test \
    "update-languages.sh: a failed run with a relative TMPDIR ends" \
    "$languages_run TMPDIR=./tmp GIT_HANGS=checkout ./scripts/build/update-languages.sh" \
    1 "git checkout failed or took longer than"
run_test \
    "update-languages.sh: a relative TMPDIR keeps no checkout" \
    "$languages_left" \
    0
for git_step in clone checkout; do
    run_test \
        "update-languages.sh: a git $git_step that hangs ends the run" \
        "$languages_run GIT_HANGS=$git_step ./scripts/build/update-languages.sh" \
        1 "git $git_step failed or took longer than"
    run_test \
        "update-languages.sh: a failed git $git_step leaves no checkout behind" \
        "$languages_left" \
        0
done

# ──────────────────────────────────────────────────────────────────────
# scripts/workflow/check-smoke-image.sh
# ──────────────────────────────────────────────────────────────────────

reset_stubs
stub docker 'echo "8.5.12 2.2.6 8.5.12"'
stub curl 'echo "HTTP should not run when the versions differ" >&2; exit 99'
run_test "smoke: rejects the wrong running PHP minor" \
    "./scripts/workflow/check-smoke-image.sh 2.2.6 8.4 18080" \
    1 "running PHP and webtrees versions are 8.5.12 2.2.6"
run_test "smoke: rejects the wrong running webtrees release" \
    "./scripts/workflow/check-smoke-image.sh 2.2.5 8.5 18080" \
    1 "expected 8.5 2.2.5"

stub docker 'echo "8.5.12 2.2.6 8.5.0"'
run_test "smoke: rejects packages resolved for another PHP release" \
    "./scripts/workflow/check-smoke-image.sh 2.2.6 8.5 18080" \
    1 "packages are resolved for PHP 8.5.0, but the image runs 8.5.12"

stub docker 'echo "8.5.12 2.2.6 "'
run_test "smoke: rejects packages without a recorded PHP release" \
    "./scripts/workflow/check-smoke-image.sh 2.2.6 8.5 18080" \
    1 "packages are resolved for PHP (not recorded)"

stub docker 'echo "8.5.12 2.2.6 8.5.12"'
stub curl 'printf "%s\n" "<meta name=\"generator\" content=\"webtrees 2.2.5\"><h1>Sign in</h1>"'
run_test "smoke: rejects a sign-in page from a different release" \
    "./scripts/workflow/check-smoke-image.sh 2.2.6 8.5 18080" \
    1 "does not contain the webtrees 2.2.6 sign-in page"

stub curl 'printf "%s\n" "<meta name=\"generator\" content=\"webtrees 2.2.60\"><h1>Sign in</h1>"'
run_test "smoke: rejects a release that only starts with the expected one" \
    "./scripts/workflow/check-smoke-image.sh 2.2.6 8.5 18080" \
    1 "does not contain the webtrees 2.2.6 sign-in page"

stub curl 'printf "%s\n" "<meta name=\"generator\" content=\"webtrees 2.2.6\"><h1>Sign in</h1>"'
run_test "smoke: accepts the expected sign-in page" \
    "./scripts/workflow/check-smoke-image.sh 2.2.6 8.5 18080" \
    0 "Verified webtrees 2.2.6 with PHP 8.5"

stub curl 'printf "%s\n" "<meta name=\"generator\" content=\"webtrees 2.2.6\"><h1>Error</h1>"'
run_test "smoke: rejects a page of the right release without a sign-in form" \
    "./scripts/workflow/check-smoke-image.sh 2.2.6 8.5 18080" \
    1 "does not contain the webtrees 2.2.6 sign-in page"

run_test "smoke: shows the page that it rejects" \
    "./scripts/workflow/check-smoke-image.sh 2.2.6 8.5 18080" \
    1 "<h1>Error</h1>"

stub docker 'echo "8.4.29 2.1.27 8.4.29"'
stub curl 'printf "%s\n" "<title>Setup wizard for webtrees</title>"'
run_test "smoke: rejects the setup page of webtrees" \
    "./scripts/workflow/check-smoke-image.sh 2.1.27 8.4 18080" \
    1 "does not contain the webtrees 2.1.27 sign-in page"

# ──────────────────────────────────────────────────────────────────────
# scripts/workflow/audit-bundled-packages.sh
# ──────────────────────────────────────────────────────────────────────

reset_stubs
audit_log="$stub_dir/audit.log"
php_digest=$(sed -n 's/^8\.5=//p' dev/php_digests.lock)

# Records every call of docker. AUDIT_FAIL names the docker command that fails. A
# build writes the id of its image into the file that --iidfile names.
stub docker "printf '%s\n' \"\$*\" >> '$audit_log'
previous=
for argument; do
    [ \"\$previous\" != --iidfile ] || echo sha256:built >\"\$argument\"
    previous=\$argument
done
[ \"\$1\" != \"\${AUDIT_FAIL:-}\" ]"

run_test "audit: accepts a cell without an open advisory" \
    "./scripts/workflow/audit-bundled-packages.sh core 2.2.6 8.5" \
    0
run_test "audit: builds the core stage for the exact releases of the cell" \
    "grep '^build ' '$audit_log' | grep -- '--target webtrees-build ' | grep -- '--build-arg PHP_VERSION=8.5 ' | grep -- '--build-arg WEBTREES_VERSION=2.2.6 '" \
    0 "PHP_DIGEST_REF=@$php_digest "
run_test "audit: audits the lock file of the image that it built" \
    "grep '^run ' '$audit_log' | grep -- '--workdir /opt/webtrees-dist/html ' | grep -F -- ' sha256:built composer audit --locked'" \
    0

: > "$audit_log"
run_test "audit: builds the full stage for the full edition" \
    "./scripts/workflow/audit-bundled-packages.sh full 2.1.27 8.5 && cat '$audit_log'" \
    0 "target webtrees-build-full "
run_test "audit: fails on an open advisory" \
    "AUDIT_FAIL=run ./scripts/workflow/audit-bundled-packages.sh core 2.2.6 8.5" \
    1

: > "$audit_log"
run_test "audit: fails when the stage does not build" \
    "AUDIT_FAIL=build ./scripts/workflow/audit-bundled-packages.sh core 2.2.6 8.5" \
    1
run_test "audit: audits nothing after a failed build" \
    "! grep '^run ' '$audit_log'" \
    0
run_test "audit: rejects an unknown edition" \
    "./scripts/workflow/audit-bundled-packages.sh demo 2.2.6 8.5" \
    1 "::error::unexpected edition: demo"
run_test "audit: rejects a PHP minor without a pinned digest" \
    "./scripts/workflow/audit-bundled-packages.sh core 2.2.6 7.4" \
    1 "::error::dev/php_digests.lock has no entry for PHP 7.4"

# ──────────────────────────────────────────────────────────────────────
# Summary
# ──────────────────────────────────────────────────────────────────────

echo
echo "${pass} passed, ${fail} failed"
[ "$fail" -eq 0 ]
