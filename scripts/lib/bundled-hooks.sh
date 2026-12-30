#!/usr/bin/env bash
# The ready-made hooks: the copy of them in bundled-hooks/ and the check of it.
#
# bundled-hooks/ holds scripts of another repository, byte for byte. PINNED in
# it names that repository, the commit, and for each file the id git gives its
# content, which is the id in the tree of that commit too. So the files alone
# tell, without network, whether the copy and the pin agree. Whether the pin is
# right is for scripts/update-bundled-hooks.sh --verify, which asks the other
# repository; that script is also the only thing that writes the folder.
#
# Source this, don't execute it.

BUNDLED_HOOKS_SOURCE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/bundled-hooks"

# What is copied from there, and in this order in PINNED. The pin does not decide
# it: a path in it could lead out of the folder.
BUNDLED_HOOK_FILES=(LICENSE copy-notes/copy-notes.sh obsidian/obsidian.sh webhook/webhook.sh)

# is_bundled_hook_file <path>: it is one of them. Not with grep, which takes each
# line of a name with a line break in it for a pattern of its own.
is_bundled_hook_file() {
    local file
    for file in "${BUNDLED_HOOK_FILES[@]}"; do [ "$1" != "$file" ] || return 0; done
    return 1
}

# check_bundled_hooks_pin: PINNED is no link and names exactly those files.
check_bundled_hooks_pin() {
    local pin="$BUNDLED_HOOKS_SOURCE/PINNED"
    [ ! -L "$pin" ] && [ "$(sed -nE 's/^[0-9a-f]{40} //p' "$pin")" = "$(printf '%s\n' "${BUNDLED_HOOK_FILES[@]}")" ] \
        || { echo "  $pin does not name exactly the files of BUNDLED_HOOK_FILES"; return 1; }
}

# check_bundled_hooks <folder>: the folder holds PINNED of this repository, the
# files it names and nothing else, each file unchanged, no link, and every script
# executable and not open to changes by others. Names every problem it finds.
check_bundled_hooks() {
    local dir="$1" pin="$BUNDLED_HOOKS_SOURCE/PINNED" bad=0 path writable found
    if [ -L "$dir" ] || [ ! -d "$dir" ]; then echo "  no hooks at $dir"; return 1; fi
    check_bundled_hooks_pin || return 1
    if [ -L "$dir/PINNED" ] || ! cmp -s "$pin" "$dir/PINNED"; then echo "  differs from its pin: PINNED"; bad=1; fi
    for path in "${BUNDLED_HOOK_FILES[@]}"; do
        if [ -L "$dir/$path" ] || [ ! -f "$dir/$path" ]; then
            echo "  missing, or not a regular file: $path"; bad=1; continue
        fi
        # --no-filters: the bytes as they are, whatever git is set to convert.
        grep -qxF -- "$(git hash-object --no-filters -- "$dir/$path") $path" "$pin" \
            || { echo "  differs from its pin: $path"; bad=1; }
        case "$path" in
            *.sh)
                [ -x "$dir/$path" ] || { echo "  not executable: $path"; bad=1; }
                writable="$(find "$dir/$path" \( -perm -020 -o -perm -002 \))" || writable=unknown
                [ -z "$writable" ] || { echo "  others may write to it: $path"; bad=1; }
                ;;
        esac
    done
    # One name a line: a line break in a name becomes a character no file here has.
    found="$(set -o pipefail; cd "$dir" && find . ! -type d -print0 | tr '\n\0' '?\n')" || { echo "  cannot be listed: $dir"; return 1; }
    while IFS= read -r path; do
        [ "$path" = ./PINNED ] || is_bundled_hook_file "${path#./}" || { echo "  not in the pin: ${path#./}"; bad=1; }
    done <<<"$found"
    return "$bad"
}
