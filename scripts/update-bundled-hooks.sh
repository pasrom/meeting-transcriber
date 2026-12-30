#!/usr/bin/env bash
# Set bundled-hooks/ to the scripts of one commit of
# https://github.com/pasrom/meeting-transcriber-hooks, and write their pin.
#
# Usage: ./scripts/update-bundled-hooks.sh <commit> [<local clone>]
#        ./scripts/update-bundled-hooks.sh --verify
#
#   <commit>        The full commit id. It has to be on main there: GitHub
#                   answers for a commit of anybody's fork under the same address.
#   <local clone>   Take the commit from this clone instead, to try one that is
#                   not merged yet. Whether it is on main is then not checked,
#                   so run this again with the merged commit before a merge here.
#   --verify        Change nothing. Download the pinned commit and fail unless
#                   the pin and every file read as an update to it would write
#                   them. What runs this is in docs/architecture/hooks.md.
#
# After an update read `git diff bundled-hooks` and commit it.
# scripts/tests/test_bundled_hooks_pin.sh checks the copy without network.
#
# A new hook goes into BUNDLED_HOOK_FILES in lib/bundled-hooks.sh. The update
# stops at a file it does not know.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/bundled-hooks.sh
source "$SCRIPT_DIR/lib/bundled-hooks.sh"

REPOSITORY="https://github.com/pasrom/meeting-transcriber-hooks"

die() { echo "update-bundled-hooks: $*" >&2; exit 1; }

[ $# -eq 1 ] || [ $# -eq 2 ] || { echo "usage: $0 <commit> [<local clone>] | --verify" >&2; exit 2; }
verify=false
commit="$1"
if [ "$*" = --verify ]; then
    verify=true
    commit="$(sed -n 's/^commit //p' "$BUNDLED_HOOKS_SOURCE/PINNED")"
fi
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "'$commit' is not a full commit id"

# Next to bundled-hooks/, so that swapping the two folders is a rename.
work="$(mktemp -d "$BUNDLED_HOOKS_SOURCE.XXXXXX")"
finish() {
    # Stopped in the middle of the swap: the old copy goes back.
    [ -e "$BUNDLED_HOOKS_SOURCE" ] || [ ! -e "$work/old" ] || mv "$work/old" "$BUNDLED_HOOKS_SOURCE" || return
    rm -rf "$work"
}
trap finish EXIT

if [ $# -eq 2 ]; then
    from="$2"
    echo "WARNING: taken from $from. Pin a commit that is on main of $REPOSITORY before this is merged." >&2
else
    from="$work/hooks.git"
    # Without the prompt for a password, a repository that is gone is an error.
    GIT_TERMINAL_PROMPT=0 git clone --quiet --bare --single-branch --branch main "$REPOSITORY.git" "$from" \
        || die "$REPOSITORY could not be downloaded, so nothing was compared or changed"
    git -C "$from" merge-base --is-ancestor "$commit" main 2>/dev/null \
        || die "$commit is not on main of $REPOSITORY"
fi

# A hook the list does not name, or a file one of the hooks reads, would be left
# out without a word.
git -C "$from" ls-tree -r -z --name-only "$commit" >"$work/files" || die "cannot list the files of $commit"
while IFS= read -r -d '' path; do
    case "$path" in
        README.md | */README.md | tests/* | .github/* | .gitignore | CONTRIBUTING.md | SECURITY.md) continue ;;
    esac
    is_bundled_hook_file "$path" \
        || die "$path is not in BUNDLED_HOOK_FILES: add it there, or to what this check leaves out"
done <"$work/files"

# Complete in a folder of its own first, so a commit that lacks a file changes
# nothing here.
new="$work/bundled-hooks"
mkdir "$new"
{
    echo "# Written by scripts/update-bundled-hooks.sh. Do not edit this folder by hand."
    echo "repository $REPOSITORY"
    echo "commit $commit"
} >"$new/PINNED"
for path in "${BUNDLED_HOOK_FILES[@]}"; do
    case "$path" in
        *.sh) want=100755 kind=executable mode=755 ;;
        *) want=100644 kind=plain mode=644 ;;
    esac
    entry="$(git -C "$from" ls-tree "$commit" -- "$path")"
    read -r has _ blob _ <<<"$entry"
    [ "$has" = "$want" ] || die "$commit has no $kind $path"
    mkdir -p "$(dirname "$new/$path")"
    git -C "$from" cat-file blob "$blob" >"$new/$path"
    chmod "$mode" "$new/$path"
    echo "$blob $path" >>"$new/PINNED"
done

if [ "$verify" = true ]; then
    diff -r -x .DS_Store "$new" "$BUNDLED_HOOKS_SOURCE" || die "bundled-hooks/ is not what $commit holds"
    echo "bundled-hooks/ is what $commit on main of $REPOSITORY holds"
    exit 0
fi

BUNDLED_HOOKS_SOURCE="$new" check_bundled_hooks "$new"
[ ! -e "$BUNDLED_HOOKS_SOURCE" ] || mv "$BUNDLED_HOOKS_SOURCE" "$work/old"
mv "$new" "$BUNDLED_HOOKS_SOURCE" || die "bundled-hooks/ could not be replaced"
echo "bundled-hooks/ is at $commit"
