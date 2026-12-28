#!/usr/bin/env bash
#
# Tests the user and group that the buildbox entrypoint of this checkout sets up.
# The given image has the userland of the buildbox. The package shadow is added at
# the start, because the buildbox installs it on top of the PHP image.
#
# Usage:
#   TEST_IMAGE=<image> ./tests/test-user-entrypoint.sh

set -o errexit -o nounset -o pipefail

if [[ -z "${TEST_IMAGE:-}" ]]; then
    echo "TEST_IMAGE is not set" >&2
    exit 2
fi

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# The output of the program under test, which check() shows on a failure. The
# other host tests run at the same time.
OUT=$work/out
chmod 0755 "$work"
printf '[user]\n\tname = Test\n' >"$work/gitconfig"
chmod 0644 "$work/gitconfig"

# shellcheck source=tests/lib/check.sh
source "$repo/tests/lib/check.sh"

# Runs the entrypoint with the given ids and names, then a command as that user.
# The output and the status of the run are kept in "$OUT" and $status.
run_entrypoint() {
    local uid=$1 gid=$2 user=$3 group=$4
    status=0
    docker run --rm \
        -e LOCAL_USER_ID="$uid" -e LOCAL_GROUP_ID="$gid" \
        -e LOCAL_USER_NAME="$user" -e LOCAL_GROUP_NAME="$group" \
        -v "$repo/rootfs/opt/user-entrypoint.sh":/entrypoint.sh:ro \
        -v "$work/gitconfig":/root/.gitconfig:ro \
        --entrypoint sh "$TEST_IMAGE" -c \
        'apk add --no-cache shadow >/dev/null 2>&1 && mkdir -p /work && cd /work && exec bash /entrypoint.sh sh -c "id -u; id -g; stat -c %u:%g \"\$HOME\"; stat -c bashrc:%u:%g \"\$HOME/.bashrc\""' \
        >"$OUT" 2>&1 || status=$?
}

# expect <description> <uid> <gid> <user name> <group name>
expect() {
    LAYOUT=$1
    run_entrypoint "$2" "$3" "$4" "$5"
    check "the run ends well" test "$status" -eq 0
    check "the user id is $2" grep -qx -- "$2" "$OUT"
    check "the group id is $3" grep -qx -- "$3" "$OUT"
    check "the home folder belongs to $2:$3" grep -qx -- "$2:$3" "$OUT"
    check "the profile belongs to $2:$3" grep -qx -- "bashrc:$2:$3" "$OUT"
}

# refuse <description> <uid> <gid> <user name> <text of the message>
refuse() {
    LAYOUT=$1
    run_entrypoint "$2" "$3" "$4" www-data
    check "the run fails" test "$status" -ne 0
    check "the message names $5" grep -qF -- "$5" "$OUT"
    check "no environment is set up" test -z "$(grep -F "Setting up user environment" "$OUT")"
}

expect "ids of macOS" 501 20 developer staff
expect "usual ids" 1000 1000 developer developer
expect "root" 0 0 root root
expect "a group id of the image" 1000 10 developer www-data
expect "a group name of the image with another id" 1000 1234 developer www-data

# The image has the user guest with the id 405 and the user ftp.
refuse "a user id of the image" 405 82 developer "LOCAL_USER_ID"
refuse "a user name of the image" 1000 82 ftp "LOCAL_USER_NAME"
# The web server user of the image, by its name and by its id.
refuse "the name of the web server user" 1000 1000 www-data "LOCAL_USER_NAME"
refuse "the ids of the web server user" 82 82 www-data "LOCAL_USER_ID"

exit "$fail"
