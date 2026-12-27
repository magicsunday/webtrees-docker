#!/usr/bin/env bash
#
# Tests which files of a stack the image brings along for an installation.
#
# Usage:
#   ./tests/test-stack-files.sh

set -o errexit -o nounset -o pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
stack=$(mktemp -d)
trap 'rm -rf -- "$stack" "$stack.tar"' EXIT

docker build --quiet --target stack-files --output "type=tar,dest=$stack.tar" "$repo_root" >/dev/null
tar -xf "$stack.tar" -C "$stack"

# The script and every compose file belong to an installation, except the files for
# development and the own changes of a user.
expected=$(cd "$repo_root" && for file in compose*.yaml; do
    case "$file" in
        compose.development.yaml | compose.external.yaml | compose.modules.yaml | compose.override.yaml | compose.pma.yaml) ;;
        *) echo "$file" ;;
    esac
done
echo webtrees)
actual=$(cd "$stack" && find . -type f | sed 's|^\./||' | LC_ALL=C sort)

if [[ "$actual" != "$(LC_ALL=C sort <<<"$expected")" ]]; then
    printf 'FAIL  the image brings other files along\nexpected:\n%s\nactual:\n%s\n' "$expected" "$actual"
    exit 1
fi
echo "PASS  the image brings the files of an installation along"

while IFS= read -r file; do
    if ! cmp -s "$repo_root/$file" "$stack/$file"; then
        echo "FAIL  $file differs from the one in the repository"
        exit 1
    fi
    mode=-rw-r--r--
    [[ "$file" != webtrees ]] || mode=-rwxr-xr-x
    if [[ "$(tar -tvf "$stack.tar" "$file" | cut -c 1-10)" != "$mode" ]]; then
        echo "FAIL  $file takes its mode from the checkout"
        exit 1
    fi
done <<<"$actual"
echo "PASS  the files are the ones of the repository, readable for everybody"
