#!/usr/bin/env bash
#
# Runs the bump to a new webtrees release and then the lockstep checks on its
# result. The pull request of a bump merges only when these checks pass.
# tests/test-lockstep.sh runs it together with the other case files.

set -o errexit -o nounset -o pipefail

# shellcheck source=tests/lib/lockstep.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/lockstep.sh"

current=$(sed -n 's/^WEBTREES_VERSION=//p' "$worktree/.env.dist")
next="${current%.*}.$((${current##*.} + 1))"
# A release for each line of the catalog, so that the checks see a move of all.
releases=$(jq -r '.[].webtrees | split(".") | .[2] = (.[2] | tonumber + 1 | tostring) | join(".")' \
    "$worktree/dev/versions.json" | tr '\n' ' ')
replaced=$(jq -r '.[].webtrees' "$worktree/dev/versions.json")

# The stand-ins keep every call to GitHub away. The checkout has the live
# repository as its remote, so the git calls to a remote are cut off as well.
stubs="$worktree_parent/stubs"
mkdir "$stubs"
cat > "$stubs/git" <<EOF
#!/usr/bin/env bash
case "\$1" in
    push) exit 0 ;;
    ls-remote) [ "\$2" = --exit-code ] && exit 2; exec "$(command -v git)" rev-parse HEAD ;;
    *) exec "$(command -v git)" "\$@" ;;
esac
EOF
cat > "$stubs/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    "api repos/fisharebest/webtrees/releases"*) printf '%s\n' $RELEASES ;;
    "api graphql"* | "issue create"*) cat > /dev/null ;;
    *"/dispatches"*) echo 1 ;;
    *"/actions/runs/1"*) echo success ;;
    "pr create"*) echo https://example.invalid/pr/1 ;;
    "issue list"*) echo 0 ;;
esac
EOF
chmod +x "$stubs/git" "$stubs/gh"

# The commit of a bump holds the staged files only, so a changed file that is
# not staged would be missing in the pull request.
bump() (
    set -o errexit
    cd "$worktree"
    git add --all
    git -c user.name=test -c user.email=test@example.invalid -c commit.gpgSign=false \
        -c core.hooksPath=/dev/null commit --quiet --allow-empty --message "Pending changes"
    PATH="$stubs:$PATH" RELEASES="$releases" GH_TOKEN=stub GITHUB_REPOSITORY=o/r \
        AUTO_BUMP_SIGNOFF='Test User <test@example.invalid>' \
        ./scripts/workflow/batch-bump-webtrees-versions.sh
    git diff --exit-code
    [ -z "$(git ls-files --others --exclude-standard)" ]
    grep -qxF "# Default: $next" .env.dist
    for release in $replaced; do
        if grep -qF "\"webtrees\": \"$release\"" dev/versions.json; then
            exit 1
        fi
    done
)

echo "Setting up: the bump to $releases"
set +o errexit
bump
bump_status=$?
set -o errexit
if [ "$bump_status" -eq 0 ]; then
    pass=$((pass + 1))
    results+=("PASS  bump to a new release: stages every file that it changes")
else
    fail=$((fail + 1))
    results+=("FAIL  bump to a new release: stages every file that it changes")
fi

for target in \
    ci-php-versions-lockstep \
    ci-versions-latest-semver-max-lockstep \
    ci-readme-badge-lockstep \
    ci-env-dist-pins-lockstep \
    ci-dockerfile-arg-defaults-lockstep; do
    assert_lockstep_passes "bump to a new release: $target passes" "$target"
done
