#!/usr/bin/env bash
#
# Tests how the entrypoint replaces the webtrees code when data/ and modules/
# are mounts of their own. The code follows the image, both mounts are kept.
#
# Usage:
#   TEST_IMAGE=<image> ./tests/test-code-replacement.sh

set -o errexit -o nounset -o pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)

# The checks run as root in one container, so the mounts live through several
# starts. Each case has its own directory with its own mounts.
mounts=()
for case in fresh first owner foreign private unknown old below nomodules linked named readonly scans pictures link; do
    mounts+=(--tmpfs "/t/$case/html:mode=0755" --tmpfs "/t/$case/data:mode=0755")
    case "$case" in
        nomodules) ;;
        readonly) mounts+=(--tmpfs "/t/$case/modules:ro,mode=0755") ;;
        *) mounts+=(--tmpfs "/t/$case/modules:mode=0755") ;;
    esac
done

docker run --rm -i --network none --entrypoint bash "${mounts[@]}" --tmpfs /t/below/html/data/media \
    --tmpfs /t/scans/data/media/scans --tmpfs /t/pictures/data/media:mode=0755 \
    -v "$repo/rootfs/docker-entrypoint.sh:/docker-entrypoint.sh:ro" \
    -v "$repo/tests/lib/check.sh:/check.sh:ro" \
    "${TEST_IMAGE:?name the image to test}" -s <<'CHECKS'
# shellcheck source=/dev/null
source /docker-entrypoint.sh
# The functions run as in main(), where a failure is handled by the caller.
set +o errexit

# shellcheck source=/dev/null
source /check.sh
refused() { ! "$@" >/tmp/out 2>&1; }
says() { grep -q -- "$1" /tmp/out; }
owner() { stat -c %u:%g "$1"; }

export WEBTREES_AUTO_SEED=true
webtrees=vendor/fisharebest/webtrees

# image <dir> <id>
image() {
    mkdir -p "$1/html/data" "$1/html/public" "$1/html/$webtrees/modules_v4"
    echo "$2" > "$1/code-id"
    echo "front $2" > "$1/html/public/index.php"
    echo "only in $2" > "$1/html/only-$2.php"
    echo deny > "$1/html/data/.htaccess"
    echo guard > "$1/html/data/index.php"
    echo readme > "$1/html/$webtrees/modules_v4/README.md"
    ln -s ../../../data "$1/html/$webtrees/data"
}
image /one one
image /two two

w=/t/fresh
chown 82:82 $w/html
chmod 1777 $w/html
check "an empty volume is filled" replace_webtrees_code $w /one
check "the front controller arrives" test "$(cat $w/html/public/index.php)" = "front one"
check "webtrees finds the data mount" test $w/html/$webtrees/data/.htaccess -ef $w/data/.htaccess
echo module > $w/modules/mine.php
check "webtrees finds the modules mount" test $w/html/$webtrees/modules_v4/mine.php -ef $w/modules/mine.php
check "the code belongs to root" test "$(owner $w/html/public/index.php)" = 0:0
check "www-data cannot change the code directory" test "$(stat -c %u:%a $w/html)" = 0:755
check "an empty data directory goes to www-data" test "$(owner $w/data)" = 82:82
check "an empty modules directory goes to www-data" test "$(owner $w/modules)" = 82:82
check "the default files go to www-data" test "$(owner $w/data/.htaccess)" = 82:82

mkdir $w/data/media
echo config > $w/data/config.ini.php
chown -R 82:82 $w/data
echo photo > $w/data/media/photo.jpg
echo custom > $w/data/index.php
# The files of the code, without the parts that belong to the mounts.
code() {
    (cd "$1/html" && find . \( -path ./data -o -name modules_v4 -o -name .webtrees-code-id \) -prune \
        -o -type f -exec sha256sum {} + | sort)
}
sums() { (cd $w && find data modules -type f -exec sha256sum {} + | sort); }
before=$(sums)
file=$(stat -c %i $w/html/public/index.php)
check "the same image starts again" replace_webtrees_code $w /one
check "the same image leaves the code alone" test "$(stat -c %i $w/html/public/index.php)" = "$file"

check "another image replaces the code" replace_webtrees_code $w /two
check "the new code runs" test "$(cat $w/html/public/index.php)" = "front two"
check "code that the new image lacks is gone" test ! -e $w/html/only-one.php
check "data and modules are unchanged" test "$(sums)" = "$before"

# killed <dir> <image> <command> <call>, a start that is killed in that call of the
# command. The calls are counted in a file, because write_marker runs in a subshell.
killed() {
    : > /tmp/calls
    {
        (
            start=$BASHPID
            eval "$3() { echo >> /tmp/calls; (( \$(wc -l < /tmp/calls) != $4 )) || kill -KILL $start \$BASHPID; command $3 \"\$@\"; }"
            replace_webtrees_code "$1" "$2"
        ) >/dev/null
        [[ $? == 137 ]]
    } 2>/dev/null
}

# A start that breaks off at each of the steps, then a complete one.
for step in find rm ln cp mv; do
    for call in 1 2 3; do
        image="/one"
        [[ "$(cat $w/html/.webtrees-code-id)" == one ]] && image="/two"
        broken=yes
        killed $w $image $step $call || broken=no
        check "a kill in call $call of $step: the next start completes" replace_webtrees_code $w $image
        check "a kill in call $call of $step: the code is the one of the image" \
            test "$(code $w)" = "$(code $image)"
        check "a kill in call $call of $step: data and modules are unchanged" test "$(sums)" = "$before"
        [[ "$broken" == yes ]] || break
    done
    check "$step is part of the replacement" test "$call" -gt 1
done

# The earlier image after a break, and a break before the volume has an id.
replace_webtrees_code $w /one >/dev/null 2>&1
check "the change to another image is killed" killed $w /two cp 2
check "the earlier image starts again" replace_webtrees_code $w /one
check "the code is the one of the earlier image" test "$(code $w)" = "$(code /one)"
w=/t/first
for step in find ln cp mv; do
    find $w/html $w/data -mindepth 1 -delete
    check "the first start is killed at $step" killed $w /one $step 1
    check "a first start that was killed at $step is completed" replace_webtrees_code $w /one
    check "a first start that was killed at $step: the code is complete" test "$(code $w)" = "$(code /one)"
done
w=/t/fresh

cp() { [[ "$*" == *vendor* ]] && return 1; command cp "$@"; }
image=/one
[[ "$(cat $w/html/.webtrees-code-id)" == one ]] && image=/two
check "a failed copy stops the start" refused replace_webtrees_code $w $image
unset -f cp
check "a failed copy: the next start completes" replace_webtrees_code $w $image

w=/t/owner
chown 1000:1000 $w/data $w/modules
chmod 0755 $w/data $w/modules
check "data that www-data cannot write stops the start" refused replace_webtrees_code $w /one
check "the message names the user id" says LOCAL_USER_ID
check "the owner of data is kept" test "$(owner $w/data)" = 1000:1000
chmod 0777 $w/data
mkdir $w/data/media
chown 1000:1000 $w/data/media
check "modules of the host user are fine" replace_webtrees_code $w /one
check "the owner of the pictures is kept" test "$(owner $w/data/media)" = 1000:1000
check "the owner of modules is kept" test "$(owner $w/modules)" = 1000:1000

w=/t/foreign
echo old > $w/data/webtrees.sqlite
chown 82:82 $w/data
chmod 0644 $w/data/webtrees.sqlite
check "a file that www-data cannot write does not stop the start" replace_webtrees_code $w /one
replace_webtrees_code $w /one >/tmp/out 2>&1
check "a file that www-data cannot write is reported" says webtrees.sqlite

# Docker creates the missing data/media as root when only a folder below is a mount.
w=/t/scans
check "a mount below data/media is fine" replace_webtrees_code $w /one
check "webtrees can store pictures next to it" as_www_data 'touch "$1"' $w/data/media/picture.jpg
check "the mount below keeps its owner" test "$(owner $w/data/media/scans)" = 0:0
w=/t/link
mkdir /elsewhere
ln -s /elsewhere $w/data/media
check "a link in place of the folder is fine" replace_webtrees_code $w /one
check "its target keeps the owner" test "$(owner /elsewhere)" = 0:0
w=/t/pictures
check "an own folder for pictures is fine" replace_webtrees_code $w /one
check "it keeps its owner" test "$(owner $w/data/media)" = 0:0

w=/t/private
chown 1000:1000 $w/modules
chmod 0700 $w/modules
replace_webtrees_code $w /one >/tmp/out 2>&1
check "modules that www-data cannot read are reported" says "$w/modules"

w=/t/readonly
check "modules that nobody can write are fine" replace_webtrees_code $w /one

# These volumes are refused and stay as they are.
refuses() {
    local before
    before=$(find "$2" -exec stat -c '%n %i %s %u' {} + | sort)
    check "$1 is refused" refused replace_webtrees_code "$2" /one
    check "$1 is left alone" test "$(find "$2" -exec stat -c '%n %i %s %u' {} + | sort)" = "$before"
}
mkdir /t/old/html/data
echo config > /t/old/html/data/config.ini.php
refuses "a volume that holds its data" /t/old
echo mine > /t/unknown/html/index.php
refuses "a volume with unknown files" /t/unknown
# The code of an earlier image lies there, so nothing but the mount stops the replacement.
cp -a /one/html/. /t/below/html/
echo one > /t/below/html/.webtrees-code-id
echo photo > /t/below/html/data/media/photo.jpg
check "a mount below the code stops another image" refused replace_webtrees_code /t/below /two
check "the message names the mount" says "nothing may be mounted in it: /t/below/html/data/media"
check "the files in the mount are kept" test "$(cat /t/below/html/data/media/photo.jpg)" = photo
check "the code around the mount is kept" test "$(cat /t/below/html/public/index.php)" = "front one"
refuses "a missing modules mount" /t/nomodules
mkdir /t/named/html/.webtrees-code-id.1backup
echo mine > /t/named/html/.webtrees-code-id.1backup/file
refuses "a directory with a name like the id file" /t/named
rm -r /t/named/html/.webtrees-code-id.1backup
echo mine > /t/named/html/.webtrees-code-id.backup
refuses "a file with a name like the id file" /t/named
ln -s /t/linked/target /t/linked/html/.webtrees-code-id
refuses "a linked id file" /t/linked
check "the message names the link" says "is a symlink"
check "the message names what a removal leads to" says "use an empty code volume"

# Some of these ids belong to groups of the image. Re-derive with
# docker run --rm --entrypoint cat <image> /etc/group
remapped() {
    LOCAL_USER_ID=$1 LOCAL_GROUP_ID=$2 remap_www_data >/dev/null || return 1
    touch /tmp/file
    chown www-data:www-data /tmp/file
    [[ "$(owner /tmp/file)" == "$1:$2" && "$(as_www_data 'echo "$(id -u):$(id -g)"')" == "$1:$2" ]] \
        && php-fpm -t 2>/dev/null
}
for ids in 1026:100 1000:10 1000:82 1234801103:1234800513 4294967294:4294967294 1000:1000; do
    check "www-data gets the ids $ids" remapped "${ids%:*}" "${ids#*:}"
done
LOCAL_USER_ID=me
check "a name instead of a user id is refused" refused remap_www_data
check "the ids stay after the refusal" test "$(id -u www-data):$(id -g www-data)" = 1000:1000
LOCAL_USER_ID=0
check "the user root is ignored" remap_www_data
LOCAL_USER_ID=00
check "another spelling of the user root is refused" refused remap_www_data
LOCAL_USER_ID=4294967295
check "the user id behind the last one is refused" refused remap_www_data
LOCAL_USER_ID=4294967296
check "a user id beyond the range of Linux is refused" refused remap_www_data
LOCAL_USER_ID=18446744073709551616
check "a user id that Bash takes for 0 is refused" refused remap_www_data
LOCAL_USER_ID=1000 LOCAL_GROUP_ID=4294967295
check "the group id behind the last one is refused" refused remap_www_data
LOCAL_GROUP_ID=4294967296
check "a group id beyond the range of Linux is refused" refused remap_www_data
LOCAL_GROUP_ID=18446744073709551616
check "a group id that Bash takes for 0 is refused" refused remap_www_data
LOCAL_USER_ID=1000 LOCAL_GROUP_ID=0
check "the group root is refused" refused remap_www_data
check "the ids stay for root" test "$(id -u www-data):$(id -g www-data)" = 1000:1000

exit "$fail"
CHECKS
