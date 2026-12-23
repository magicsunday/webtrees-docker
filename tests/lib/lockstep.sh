# shellcheck shell=bash
# Helpers for the case files in tests/lockstep/. A case file sources this
# file, changes its own checkout and runs a check in it.
# The caller sets errexit, nounset and pipefail.

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." >/dev/null && pwd)
# shellcheck source=scripts/lib/images.env
source "$repo/scripts/lib/images.env"
worktree_parent=$(mktemp -d)
worktree="${worktree_parent}/lockstep"

pass=0
fail=0
results=()

# Print the results and fail when a case failed or none ran. This is the EXIT
# trap and not a call at the end, so that no case file can leave it out.
finish() {
    local status=$?
    rm -rf -- "$worktree_parent" || status=1
    printf '%s\n' '' "${results[@]}"
    printf '\n%s\n' "$pass passed, $fail failed"
    if [ "$status" -eq 0 ] && { [ "$fail" -gt 0 ] || [ "$pass" -eq 0 ]; }; then
        status=1
    fi
    exit "$status"
}
trap finish EXIT

# Copy every pending addition and modification from the live repo into the checkout:
# tracked-modified + staged-new + truly-untracked. Called once at setup
# and again after each restore_worktree so the in-progress edit is
# visible to every test.
apply_overlay() {
    {
        git -C "$repo" diff --name-only -z HEAD
        git -C "$repo" ls-files --others --exclude-standard -z
    } | sort -uz | while IFS= read -r -d '' path; do
        [ -f "$repo/$path" ] || continue
        target_dir="$worktree/$(dirname "$path")"
        mkdir -p "$target_dir"
        cp -a "$repo/$path" "$target_dir/"
    done
}

# A clone and not a linked git worktree, so that parallel case files share no
# writable git state with each other or with the live repo.
git clone --quiet --shared "$repo" "$worktree"
apply_overlay

# Run a make target inside the checkout and capture exit code + stderr.
# Echoes "PASS" / "FAIL" + records into the result table.
#
# `cd "$worktree"` instead of `make -C` because some recipes substitute
# `$(PWD)` for the docker bind-mount source; Make's `$(PWD)` is
# inherited from the parent shell and is NOT updated by `-C`, so a
# `make -C` run would mount the original repo into docker even after a
# successful cwd change.
assert_lockstep_fails() {
    local name=$1 target=$2 expect_in_stderr=$3
    local stderr_out exit_code

    set +e
    stderr_out=$(cd "$worktree" && make "$target" 2>&1 >/dev/null)
    exit_code=$?
    set -e

    if [ "$exit_code" -eq 0 ]; then
        echo "FAIL  $name: expected non-zero exit, got 0"
        fail=$((fail + 1))
        results+=("FAIL  $name")
        return
    fi

    if ! grep -qF "$expect_in_stderr" <<<"$stderr_out"; then
        echo "FAIL  $name: stderr does not contain '${expect_in_stderr}'"
        echo "      actual stderr (last 5 lines):"
        printf '%s\n' "$stderr_out" | tail -5 | sed 's/^/        /'
        fail=$((fail + 1))
        results+=("FAIL  $name")
        return
    fi

    echo "PASS  $name"
    pass=$((pass + 1))
    results+=("PASS  $name")
}

# Positive-control: the recipe must exit 0 after the mutation of the checkout.
# Used when the test asserts that a defensive code path (e.g. type
# guard, natural sort) keeps a malformed-but-recoverable input
# acceptable.
assert_lockstep_passes() {
    local name=$1 target=$2 expect_in_stderr=${3:-}
    local stderr_out exit_code

    set +e
    stderr_out=$(cd "$worktree" && make "$target" 2>&1 >/dev/null)
    exit_code=$?
    set -e

    if [ "$exit_code" -ne 0 ]; then
        echo "FAIL  $name: expected exit 0, got $exit_code"
        echo "      actual stderr (last 5 lines):"
        printf '%s\n' "$stderr_out" | tail -5 | sed 's/^/        /'
        fail=$((fail + 1))
        results+=("FAIL  $name")
        return
    fi

    # Optional positive-control assertion on stderr content. Lets a
    # caller distinguish e.g. "exited 0 via short-circuit" from "exited
    # 0 via full execution" — otherwise a regression that renames an
    # env-var guard would silently fall through to the normal happy
    # path and the test would still pass.
    if [ -n "$expect_in_stderr" ] && ! grep -qF "$expect_in_stderr" <<<"$stderr_out"; then
        echo "FAIL  $name: stderr does not contain '${expect_in_stderr}'"
        echo "      actual stderr (last 5 lines):"
        printf '%s\n' "$stderr_out" | tail -5 | sed 's/^/        /'
        fail=$((fail + 1))
        results+=("FAIL  $name")
        return
    fi

    echo "PASS  $name"
    pass=$((pass + 1))
    results+=("PASS  $name")
}

restore_worktree() {
    # Revert tracked-file mutations only, then re-apply the pending-edit
    # overlay so tests 2..N exercise the same in-progress code as test 1.
    # `git checkout HEAD -- .` resets tracked files to HEAD, which would
    # erase any tracked-modified overlay (e.g. an edited Make/ci.mk);
    # the re-overlay step puts it back. We deliberately do NOT
    # `git clean -fd` here: it would sweep the untracked overlay files
    # (e.g. a not-yet-committed scripts/lockstep/parse-alpine-pin.sh).
    #
    # New tests creating untracked artefacts inside $worktree need their
    # own bespoke cleanup — this restore intentionally only handles the
    # tracked-mutation revert.
    git -C "$worktree" checkout HEAD -- . >/dev/null 2>&1
    apply_overlay
}

# Run scripts/lockstep/parse-alpine-pin.sh against an _alpine.py written from
# `fixture_content`, assert it prints `expected_pin` and exits 0.
assert_parser_outputs() {
    local name=$1 fixture_content=$2 expected_pin=$3
    local fixture_file="$worktree/installer/webtrees_installer/_alpine.py"
    local actual exit_code

    printf '%s\n' "$fixture_content" > "$fixture_file"

    set +e
    actual=$(cd "$worktree" && ./scripts/lockstep/parse-alpine-pin.sh 2>/dev/null)
    exit_code=$?
    set -e

    if [ "$exit_code" -ne 0 ]; then
        echo "FAIL  $name: parser exited $exit_code, expected 0"
        fail=$((fail + 1))
        results+=("FAIL  $name")
    elif [ "$actual" != "$expected_pin" ]; then
        echo "FAIL  $name: parser output '$actual', expected '$expected_pin'"
        fail=$((fail + 1))
        results+=("FAIL  $name")
    else
        echo "PASS  $name"
        pass=$((pass + 1))
        results+=("PASS  $name")
    fi
}

# Run scripts/lockstep/parse-alpine-pin.sh against an _alpine.py written from
# `fixture_content`, assert it exits non-zero with `expect_in_stderr`
# present in its stderr (mirrors assert_lockstep_fails' contract so a
# regression in the *specific* failure message surfaces, not just any
# non-zero exit).
assert_parser_fails() {
    local name=$1 fixture_content=$2 expect_in_stderr=$3
    local fixture_file="$worktree/installer/webtrees_installer/_alpine.py"
    local stderr_out exit_code

    printf '%s\n' "$fixture_content" > "$fixture_file"

    set +e
    stderr_out=$(cd "$worktree" && ./scripts/lockstep/parse-alpine-pin.sh 2>&1 >/dev/null)
    exit_code=$?
    set -e

    if [ "$exit_code" -eq 0 ]; then
        echo "FAIL  $name: expected non-zero exit, got 0"
        fail=$((fail + 1))
        results+=("FAIL  $name")
    elif ! grep -qF "$expect_in_stderr" <<<"$stderr_out"; then
        echo "FAIL  $name: stderr does not contain '${expect_in_stderr}'"
        echo "      actual stderr (last 5 lines):"
        printf '%s\n' "$stderr_out" | tail -5 | sed 's/^/        /'
        fail=$((fail + 1))
        results+=("FAIL  $name")
    else
        echo "PASS  $name"
        pass=$((pass + 1))
        results+=("PASS  $name")
    fi
}
