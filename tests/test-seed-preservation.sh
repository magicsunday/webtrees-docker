#!/usr/bin/env bash
# A failed seed keeps application data and user modules. A data path that is
# no directory and a linked seed marker are refused.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib/seed-fixture.sh
source "$(dirname "$0")/lib/seed-fixture.sh"

app="$tmp/app"
make_kept_volume "$app"
# A module the user keeps below vendor/, for example through a bind mount.
mkdir -p "$app/vendor/modules_v4"
printf 'user module\n' > "$app/vendor/modules_v4/mine.php"

# Every file of the code is there.
assert_complete() {
    local file
    for file in public/index.php vendor/autoload.php composer.json; do
        cmp "$dist/html/$file" "$1/$file"
    done
    test -f "$1/data/.htaccess"
}

assert_seeded() {
    assert_complete "$1"
    test "$(cat "$1/.webtrees-bundled-version")" = "$WEBTREES_VERSION"
}

# Fail on vendor/, after data/ and before the files of public/ have been copied.
# shellcheck disable=SC2329  # called by the sourced seed function
cp() {
    if [[ "${*: -2:1}" == "$dist/html/vendor" ]]; then
        return 1
    fi
    command cp "$@"
}
if setup_webtrees_dist "$app" "$dist"; then
    echo "Expected seed to fail on vendor copy" >&2
    exit 1
fi
unset -f cp

test ! -e "$app/.webtrees-bundled-version"
test ! -e "$app/public/index.php"
test "$(cat "$app/vendor/modules_v4/mine.php")" = 'user module'
assert_data_kept "$app"

# A retry must install the code without altering any of the saved data.
setup_webtrees_dist "$app" "$dist"
test "$(cat "$app/.webtrees-bundled-version")" = "$WEBTREES_VERSION"
test -f "$app/public/index.php"
assert_data_kept "$app"
test "$(stat -c %a "$app/.webtrees-bundled-version")" = 644

# A data/ that is a symlink or a plain file is refused before anything is copied.
mkdir "$tmp/linked" "$tmp/plain" "$tmp/elsewhere"
ln -s "$tmp/elsewhere" "$tmp/linked/data"
printf 'not a directory\n' > "$tmp/plain/data"
printf 'own manifest\n' > "$tmp/plain/composer.json"
for volume in "$tmp/linked" "$tmp/plain"; do
    if setup_webtrees_dist "$volume" "$dist"; then
        echo "Expected the seed to refuse $volume/data" >&2
        exit 1
    fi
    test ! -e "$volume/public"
    test ! -e "$volume/.webtrees-bundled-version"
done
test ! -e "$tmp/linked/composer.json"
test "$(cat "$tmp/plain/composer.json")" = 'own manifest'
test -z "$(ls -A "$tmp/elsewhere")"
# A marker that is a link is refused, so nothing is written through it.
mkdir "$tmp/marked"
ln -s "$tmp/marker-target" "$tmp/marked/.webtrees-bundled-version"
if setup_webtrees_dist "$tmp/marked" "$dist" >"$tmp/marked.out" 2>&1; then
    echo "Expected the seed to refuse a linked marker" >&2
    exit 1
fi
grep -q 'installed version of webtrees is unknown' "$tmp/marked.out"
test ! -e "$tmp/marker-target"
test ! -e "$tmp/marked/public"
# A link to an existing file is refused too, so it is never read as a marker.
mkdir -p "$tmp/read/public"
printf 'entry point\n' > "$tmp/read/public/index.php"
printf '%s\n' "$WEBTREES_VERSION" > "$tmp/version-file"
ln -s "$tmp/version-file" "$tmp/read/.webtrees-bundled-version"
if setup_webtrees_dist "$tmp/read" "$dist"; then
    echo "Expected the seed to refuse a marker linking to a file" >&2
    exit 1
fi
# A link planted while the seed runs is replaced, never followed. A missing
# target must stay missing, and nothing may be written into a FIFO.
mkfifo "$tmp/target-fifo"
exec 3<> "$tmp/target-fifo"
for kind in dangling fifo; do
    race_volume="$tmp/raced-$kind"
    race_target="$tmp/target-$kind"
    mkdir "$race_volume"
    planted=
    # shellcheck disable=SC2329  # called by the sourced seed function
    cp() {
        command cp "$@"
        if [[ "${*: -1}" == "$race_volume/" && ! -L "$race_volume/.webtrees-bundled-version" ]]; then
            ln -s "$race_target" "$race_volume/.webtrees-bundled-version"
            planted=yes
        fi
    }
    setup_webtrees_dist "$race_volume" "$dist"
    unset -f cp
    test "$planted" = yes
    test -f "$race_volume/.webtrees-bundled-version"
    test ! -L "$race_volume/.webtrees-bundled-version"
    test "$(cat "$race_volume/.webtrees-bundled-version")" = "$WEBTREES_VERSION"
done
test ! -e "$tmp/target-dangling"
if read -r -t 1 -u 3 _; then
    echo "Expected nothing to be written through the link to the FIFO" >&2
    exit 1
fi
exec 3>&-
# A link to a file at the name of the new file fails the write and is not followed.
# SRANDOM is a plain variable once it was unset, so the name is known here.
printf 'private\n' > "$tmp/private"
ln -s "$tmp/private" "$tmp/swapped-marker.777"
swapped_status=0
(unset SRANDOM && SRANDOM=7 && write_marker "$tmp/swapped-marker" value) || swapped_status=$?
if [[ "$(cat "$tmp/private")" != private ]]; then
    echo "Expected nothing to be written through the link at the new file" >&2
    exit 1
fi
test "$swapped_status" -ne 0
test ! -e "$tmp/swapped-marker"
# The marker keeps the owner and mode it was created with. A change by name could
# reach the target of a link that www-data puts there.
mkdir "$tmp/named"
(
    # shellcheck disable=SC2329  # called by the stubs below
    record_change() {
        [[ "${*: -1}" != "$tmp/named/.webtrees-bundled-version"* ]] || touch "$tmp/changed-by-name"
    }
    # shellcheck disable=SC2329  # called by the seed function on a regression
    chown() { record_change "$@"; }
    # shellcheck disable=SC2329  # called by the seed function on a regression
    chmod() { record_change "$@"; }
    setup_webtrees_dist "$tmp/named" "$dist"
)
test -f "$tmp/named/.webtrees-bundled-version"
test ! -e "$tmp/changed-by-name"
# The new file sits next to the marker under a random name. The name needs no
# command but mv, whose arguments are visible to www-data only after the write.
# Without their special meaning RANDOM and the clock variables are unbound.
move_command=$(command -v mv)
for _ in first second; do
    (
        # shellcheck disable=SC2329  # called by the sourced marker function
        mv() {
            printf '%s\n' "${*: -2:1}" >> "$tmp/new-names"
            "$move_command" "$@"
        }
        unset RANDOM EPOCHREALTIME EPOCHSECONDS
        # shellcheck disable=SC2123  # no command may be found here
        PATH="$tmp/no-commands"
        write_marker "$tmp/random-marker" value
    )
done
test "$(grep -F "$tmp/random-marker." "$tmp/new-names" | sort -u | wc -l)" -eq 2
# A failed write removes a link planted during the seed, because it would stop
# the next start.
mkdir "$tmp/failed"
# shellcheck disable=SC2329  # called by the sourced seed function
cp() {
    command cp "$@"
    ln -sfn "$tmp/elsewhere" "$tmp/failed/.webtrees-bundled-version"
}
# shellcheck disable=SC2329  # called by the sourced marker function
mv() {
    [[ "${*: -1}" != "$tmp/failed/.webtrees-bundled-version" ]] && command mv "$@"
}
if setup_webtrees_dist "$tmp/failed" "$dist"; then
    echo "Expected the seed to fail when the marker cannot be renamed" >&2
    exit 1
fi
unset -f cp mv
test ! -e "$tmp/failed/public/index.php"
test -z "$(find "$tmp/failed" -maxdepth 1 -name '.webtrees-bundled-version*')"
setup_webtrees_dist "$tmp/failed" "$dist"
assert_seeded "$tmp/failed"

# A failed change of the owner is repeated by the next start.
make_kept_volume "$tmp/unowned"
printf '%s\n' '#!/bin/sh' 'exit 1' > "$tmp/bin/chown"
if setup_webtrees_dist "$tmp/unowned" "$dist"; then
    echo "Expected the seed to fail when the owner cannot be changed" >&2
    exit 1
fi
printf '%s\n' '#!/bin/sh' "printf '%s\\n' \"\$*\" >> '$tmp/owned'" > "$tmp/bin/chown"
test ! -e "$tmp/unowned/public/index.php"
setup_webtrees_dist "$tmp/unowned" "$dist"
assert_seeded "$tmp/unowned"
assert_data_kept "$tmp/unowned"
# The front controller already has its owner when it is put in place.
grep -q 'www-data:www-data .*unowned/.webtrees-front-controller' "$tmp/owned"

# A start that is killed at any copy or rename is completed by the next one.
for step in cp mv; do
    for call in 1 2 3 4 5 6 7 8; do
        volume="$tmp/killed-$step-$call"
        make_kept_volume "$volume"
        status=0
        : > "$tmp/calls"
        {
            (
                start=$BASHPID
                # Counts in a file, because write_marker runs in a subshell.
                # shellcheck disable=SC2329  # called through the function made here
                stop_at_call() {
                    echo >> "$tmp/calls"
                    (($(wc -l < "$tmp/calls") != call)) || kill -KILL "$start" "$BASHPID"
                    command "$@"
                }
                eval "$step() { stop_at_call $step \"\$@\"; }"
                setup_webtrees_dist "$volume" "$dist"
            ) || status=$?
        } 2>/dev/null
        [[ "$status" -eq 137 ]] || break
        # A kill between the front controller and the marker leaves a complete tree
        # without a marker.
        setup_webtrees_dist "$volume" "$dist"
        assert_complete "$volume"
        assert_data_kept "$volume"
    done
    test "$call" -gt 1
done

# An entry of the user is never removed because of its name.
make_kept_volume "$tmp/staged"
printf 'mine\n' > "$tmp/staged/data/.webtrees-seed-staging"
setup_webtrees_dist "$tmp/staged" "$dist"
test "$(cat "$tmp/staged/data/.webtrees-seed-staging")" = mine
test -z "$(find "$tmp/staged/data" -maxdepth 1 -name '.webtrees-seed-staging.*')"
# A directory at the marker path fails the seed and receives no stray file.
mkdir -p "$tmp/occupied/.webtrees-bundled-version"
if setup_webtrees_dist "$tmp/occupied" "$dist"; then
    echo "Expected the seed to refuse a directory at the marker path" >&2
    exit 1
fi
test -z "$(ls -A "$tmp/occupied/.webtrees-bundled-version")"
test -z "$(find "$tmp/occupied" -maxdepth 1 -name '.webtrees-bundled-version.*')"
echo "PASS: failed seed and retry preserve pre-existing app data"
