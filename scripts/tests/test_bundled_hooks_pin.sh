#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329  # stand-ins hold $ literally; tests are invoked indirectly via run_test
# Tests for the copy of the ready-made hooks in bundled-hooks/: that it is what
# its pin says, that the check behind that answer notices every way it can be
# off, and that scripts/update-bundled-hooks.sh writes a copy that passes.
#
# No network: the update runs against a repository made here, which git is told
# to use in place of the public address.

set -uo pipefail   # NOT -e: harness keeps running on test failure

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=scripts/lib/bundled-hooks.sh
source "$REPO_ROOT/scripts/lib/bundled-hooks.sh" || exit 1

WORK="$(cd "$(mktemp -d)" && pwd -P)" || exit 1
# Set at the very end: on the system bash 3.2 a `set -u` abort under an EXIT
# trap exits 0, so without this a half-run file would read as a pass.
COMPLETED=0
finish() {
    local rc=$?
    rm -rf "$WORK"
    if [ "$COMPLETED" -ne 1 ]; then
        echo "FAIL: the test aborted before reaching its end" >&2
        exit 1
    fi
    exit "$rc"
}
trap finish EXIT

FAILED=0

run_test() {
    local name="$1"
    printf '%s ... ' "$name"
    if "$2" >"$WORK/out" 2>&1; then
        printf 'PASS\n'
    else
        printf 'FAIL\n'
        sed 's/^/    /' "$WORK/out"
        FAILED=1
    fi
}

# rejects <reason> <cmd...>: the command must fail and say <reason>, a fixed
# string. A crash fails as well and must not count as a rejection.
rejects() {
    local reason="$1" out; shift
    if out="$("$@" 2>&1)"; then
        echo "  expected a rejection, got success:"; echo "$out"
        return 1
    fi
    if ! grep -qF -- "$reason" <<<"$out"; then
        echo "  rejected, but not with '$reason':"; echo "$out"
        return 1
    fi
}

SCRIPTS=(copy-notes/copy-notes.sh obsidian/obsidian.sh webhook/webhook.sh)

# --- the committed copy ------------------------------------------------------

test_the_copy_is_what_its_pin_says() { fresh; check_copy; }

test_the_pin_names_the_commit_the_scripts_and_the_licence() {
    local pin="$REPO_ROOT/bundled-hooks/PINNED" path
    grep -qxE 'commit [0-9a-f]{40}' "$pin" || { echo "  no commit in the pin"; return 1; }
    for path in LICENSE "${SCRIPTS[@]}"; do
        grep -qxE "[0-9a-f]{40} $path" "$pin" || { echo "  not in the pin: $path"; return 1; }
    done
}

# --- the check ---------------------------------------------------------------

# A copy of the committed folder to damage, without what the umask of the
# checkout let others write to.
fresh() { rm -rf "$WORK/copy"; cp -Rp "$REPO_ROOT/bundled-hooks" "$WORK/copy"; chmod -R go-w "$WORK/copy"; }
check_copy() { check_bundled_hooks "$WORK/copy"; }

test_a_changed_byte_fails() {
    fresh; printf ' ' >>"$WORK/copy/webhook/webhook.sh"
    rejects "differs from its pin: webhook/webhook.sh" check_copy
}
test_a_missing_script_fails() {
    fresh; rm "$WORK/copy/obsidian/obsidian.sh"
    rejects "missing, or not a regular file: obsidian/obsidian.sh" check_copy
}
test_a_link_fails() {
    fresh; mv "$WORK/copy/obsidian/obsidian.sh" "$WORK/elsewhere.sh"
    ln -s "$WORK/elsewhere.sh" "$WORK/copy/obsidian/obsidian.sh"
    rejects "missing, or not a regular file: obsidian/obsidian.sh" check_copy
}
test_a_script_that_is_not_executable_fails() {
    fresh; chmod a-x "$WORK/copy/copy-notes/copy-notes.sh"
    rejects "not executable: copy-notes/copy-notes.sh" check_copy
}
test_a_script_others_may_write_to_fails() {
    local who
    for who in g o; do
        fresh; chmod "$who+w" "$WORK/copy/webhook/webhook.sh"
        rejects "others may write to it: webhook/webhook.sh" check_copy || return 1
    done
}
# An empty pin would agree with an empty folder, and a path that leads out of the
# folder with the file it leads to.
OTHER_FILES="does not name exactly the files of BUNDLED_HOOK_FILES"
test_a_pin_of_other_files_fails() {
    local pin="$WORK/copy/PINNED" outside
    fresh; sed -i.bak -E '/^[0-9a-f]{40} /d' "$pin"; rm "$pin.bak"
    BUNDLED_HOOKS_SOURCE="$WORK/copy" rejects "$OTHER_FILES" check_copy || return 1
    fresh; echo outside >"$WORK/outside.sh"; chmod 755 "$WORK/outside.sh"
    outside="$(git hash-object --no-filters "$WORK/outside.sh")"
    echo "$outside ../outside.sh" >>"$pin"
    BUNDLED_HOOKS_SOURCE="$WORK/copy" rejects "$OTHER_FILES" check_copy
}
test_a_linked_folder_fails() {
    fresh; ln -sfn "$WORK/copy" "$WORK/linked"
    rejects "no hooks at" check_bundled_hooks "$WORK/linked"
}
# In the folder that is checked, and in the one it is compared with.
test_a_linked_pin_fails() {
    fresh; mv "$WORK/copy/PINNED" "$WORK/elsewhere.pin"; ln -s "$WORK/elsewhere.pin" "$WORK/copy/PINNED"
    rejects "differs from its pin: PINNED" check_copy || return 1
    BUNDLED_HOOKS_SOURCE="$WORK/copy" rejects "$OTHER_FILES" check_copy
}
# One name with a line break in it, and each of its lines is a file of the list.
TWO_LINES=$'LICENSE\n./LICENSE'
test_a_name_of_two_lines_fails() {
    fresh; mkdir "$WORK/copy/${TWO_LINES%/*}"; : >"$WORK/copy/$TWO_LINES"
    rejects "not in the pin: LICENSE" check_copy
}
# What cannot be listed is not empty.
test_a_failing_find_fails() (
    set +o pipefail   # the check must not depend on its caller for this
    fresh
    # Only the list of the folder, then only the question about one script.
    find() { [ "$1" != . ] || return 1; command find "$@"; }
    rejects "cannot be listed" check_copy || return 1
    find() { [ "$1" = . ] || return 1; command find "$@"; }
    rejects "others may write to it: webhook/webhook.sh" check_copy
)
test_a_file_the_pin_does_not_name_fails() {
    fresh; : >"$WORK/copy/webhook/extra.sh"
    rejects "not in the pin: webhook/extra.sh" check_copy
}
test_another_pin_fails() {
    fresh; echo "# edited" >>"$WORK/copy/PINNED"
    rejects "differs from its pin: PINNED" check_copy
}
test_no_folder_fails() { rejects "no hooks at" check_bundled_hooks "$WORK/nothing"; }

# --- the update --------------------------------------------------------------

UPSTREAM="$WORK/upstream"
up() { git -C "$UPSTREAM" -c user.name=Example -c user.email=mail@example.com -c commit.gpgsign=false "$@"; }

# An upstream with two commits on main and one on a branch.
make_upstream() {
    local path
    git init -q -b main "$UPSTREAM" || return 1
    for path in LICENSE README.md webhook/README.md .github/workflows/ci.yml "${SCRIPTS[@]}"; do
        mkdir -p "$(dirname "$UPSTREAM/$path")"
        echo "first $path" >"$UPSTREAM/$path"
    done
    (cd "$UPSTREAM" && chmod 755 "${SCRIPTS[@]}") || return 1
    up add . && up commit -qm first || return 1
    FIRST="$(up rev-parse HEAD)"
    # A CRLF, and no newline at the end: both have to arrive as they are.
    printf 'second\r\nno newline' >"$UPSTREAM/webhook/webhook.sh"
    up commit -qam second || return 1
    SECOND="$(up rev-parse HEAD)"
    up checkout -q -b proposal || return 1
    echo proposal >"$UPSTREAM/webhook/webhook.sh"
    up commit -qam proposal || return 1
    PROPOSAL="$(up rev-parse HEAD)"
    up checkout -q main || return 1
    # Files of its tests are no hooks.
    mkdir "$UPSTREAM/tests" && echo test >"$UPSTREAM/tests/run.sh" && chmod 755 "$UPSTREAM/tests/run.sh"
    up add tests && up commit -qm tests || return 1
    WITH_TESTS="$(up rev-parse HEAD)"
}

# A repository root with the committed copy, for the update to change.
APP="$WORK/app"
stage() {
    rm -rf "$APP"
    mkdir -p "$APP/scripts/lib"
    cp "$REPO_ROOT/scripts/update-bundled-hooks.sh" "$APP/scripts/" || return 1
    cp "$REPO_ROOT/scripts/lib/bundled-hooks.sh" "$APP/scripts/lib/" || return 1
    cp -Rp "$REPO_ROOT/bundled-hooks" "$APP/bundled-hooks"
}
update() {
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$UPSTREAM.insteadOf" \
        GIT_CONFIG_VALUE_0="https://github.com/pasrom/meeting-transcriber-hooks.git" \
        bash "$APP/scripts/update-bundled-hooks.sh" "$@"
}
unchanged() {
    diff -r "$REPO_ROOT/bundled-hooks" "$APP/bundled-hooks" || { echo "  the copy was changed"; return 1; }
}

test_an_update_copies_the_commit() {
    local path
    stage && update "$FIRST" || return 1
    grep -qx "commit $FIRST" "$APP/bundled-hooks/PINNED" || { echo "  the pin names another commit"; return 1; }
    for path in LICENSE "${SCRIPTS[@]}"; do
        up show "$FIRST:$path" | cmp - "$APP/bundled-hooks/$path" || return 1
    done
    [ ! -e "$APP/bundled-hooks/README.md" ] || { echo "  it copied more than the hooks"; return 1; }
    # The check of the updated tree, against the updated pin.
    bash -c 'source "$1/scripts/lib/bundled-hooks.sh" && check_bundled_hooks "$1/bundled-hooks"' _ "$APP"
}
test_an_update_keeps_every_byte() {
    stage && update "$SECOND" || return 1
    cmp "$UPSTREAM/webhook/webhook.sh" "$APP/bundled-hooks/webhook/webhook.sh"
}
# Running it again for the pinned commit is how to prove the pin itself.
test_an_update_to_the_same_commit_changes_nothing() {
    stage && update "$SECOND" && cp -Rp "$APP/bundled-hooks" "$WORK/before" && update "$SECOND" || return 1
    diff -r "$WORK/before" "$APP/bundled-hooks"
}
# GitHub hands out commits of a fork under the address of the original too.
test_a_commit_that_is_not_on_main_is_refused() {
    stage && rejects "is not on main" update "$PROPOSAL" && unchanged
}
test_a_local_clone_can_give_a_commit_that_is_not_on_main() {
    stage || return 1
    update "$PROPOSAL" "$UPSTREAM" >"$WORK/said" 2>&1 || { cat "$WORK/said"; return 1; }
    grep -q "WARNING" "$WORK/said" || { echo "  it did not warn"; return 1; }
    [ "$(<"$APP/bundled-hooks/webhook/webhook.sh")" = proposal ]
}
test_a_short_commit_is_refused() {
    stage && rejects "full commit id" update "${FIRST:0:9}" && unchanged
}
test_a_commit_without_a_script_changes_nothing() {
    local gone
    up rm -q obsidian/obsidian.sh && up commit -qm gone || return 1
    gone="$(up rev-parse HEAD)"
    stage && rejects "no executable obsidian/obsidian.sh" update "$gone" && unchanged
}
test_a_file_the_list_does_not_name_stops_the_update() {
    local file
    stage && update "$WITH_TESTS" || return 1
    # A script, a file one of the hooks could read, a name git prints quoted, and
    # one with a line that is in the list.
    for file in notion/notion.sh webhook/template.json webhook/café.sh $'x\nwebhook/webhook.sh'; do
        up checkout -q --detach "$WITH_TESTS" && mkdir -p "$UPSTREAM/${file%/*}" || return 1
        echo new >"$UPSTREAM/$file"
        up add . && up commit -qm new || return 1
        stage && rejects "${file##*$'\n'} is not in BUNDLED_HOOK_FILES" update "$(up rev-parse HEAD)" "$UPSTREAM" && unchanged || return 1
    done
    up checkout -q main
}

# with_stub <program> <line>: runs an update to $SECOND with a stand-in for that
# program, which runs the line and then the real one.
with_stub() {
    rm -rf "$WORK/stubs"; mkdir "$WORK/stubs"
    printf '#!/bin/bash\n%s\nexec "%s" "$@"\n' "$2" "$(command -v "$1")" >"$WORK/stubs/$1"
    chmod +x "$WORK/stubs/$1"
    PATH="$WORK/stubs:$PATH" update "$SECOND"
}
test_a_failing_list_of_the_commit_changes_nothing() {
    stage && rejects "cannot list the files" with_stub git 'case " $* " in *" ls-tree -r "*) exit 1 ;; esac' && unchanged
}
# The new folder is there and cannot take its place.
test_a_failed_swap_puts_the_old_copy_back() {
    stage && rejects "could not be replaced" with_stub mv '[ "${1##*/}" != bundled-hooks ] || [ "${2##*/}" != bundled-hooks ] || exit 1' \
        && unchanged || return 1
    [ "$(cd "$APP" && echo bundled-hooks*)" = bundled-hooks ] || { echo "  it left files behind"; return 1; }
}
# On another volume a rename would be a copy that can stop halfway.
test_the_new_copy_is_built_next_to_the_old_one() {
    stage && with_stub mv 'echo "$1" >>"'"$WORK"'/moved"' || return 1
    grep -qE "^$APP/bundled-hooks\.[^/]+/bundled-hooks\$" "$WORK/moved" || { cat "$WORK/moved"; return 1; }
}

# --- the check of the pin itself ---------------------------------------------

test_verify_accepts_the_commit_and_changes_nothing() {
    stage && update "$SECOND" && echo finder >"$APP/bundled-hooks/.DS_Store" || return 1
    cp -Rp "$APP/bundled-hooks" "$WORK/verified" && update --verify || return 1
    diff -r "$WORK/verified" "$APP/bundled-hooks"
}
# The offline check cannot see this one: file and pin agree.
test_verify_refuses_a_script_edited_with_its_pin() {
    local script="$APP/bundled-hooks/webhook/webhook.sh" was
    stage && update "$SECOND" || return 1
    was="$(git hash-object --no-filters "$script")"; echo "# edited" >>"$script"
    sed -i.bak "s/$was/$(git hash-object --no-filters "$script")/" "$APP/bundled-hooks/PINNED"
    rm "$APP/bundled-hooks/PINNED.bak"
    bash -c 'source "$1/scripts/lib/bundled-hooks.sh" && check_bundled_hooks "$1/bundled-hooks"' _ "$APP" \
        || { echo "  the offline check was to pass"; return 1; }
    rejects "is not what $SECOND holds" update --verify
}
test_verify_refuses_a_commit_that_is_not_on_main() {
    stage && update "$PROPOSAL" "$UPSTREAM" && rejects "is not on main" update --verify
}
test_a_failed_download_fails_as_one() {
    stage && update "$SECOND" && mv "$UPSTREAM" "$WORK/away" || return 1
    rejects "could not be downloaded" update --verify; local rc=$?
    mv "$WORK/away" "$UPSTREAM"
    return "$rc"
}

WORKFLOWS="$REPO_ROOT/.github/workflows"
# line <text>: the number of that step header in release.yml.
line() { grep -nxF -- "      - name: $1" "$WORKFLOWS/release.yml" | cut -d: -f1; }
# Word for word: every way to disarm the step is a change to it.
test_a_homebrew_build_verifies_the_pin_before_the_signing_key_is_there() {
    local name="Verify the ready-made hooks against their repository" step want
    step="$(awk -v want="      - name: $name" '$0 == want { f = 1; next } f && /^$/ { exit } f' "$WORKFLOWS/release.yml")"
    want="        if: matrix.variant == 'homebrew'
        timeout-minutes: 5
        run: ./scripts/update-bundled-hooks.sh --verify"
    [ "$step" = "$want" ] || { echo "  the step reads:"; echo "$step"; return 1; }
    [ "$(line "$name")" -lt "$(line 'Install Developer ID certificate')" ] \
        && [ "$(line "$name")" -lt "$(line 'Build .app and DMG')" ]
}
# That build has to run for a pull request that changes nothing but the copy, one
# from a fork included, and on main. Its job condition is pinned by
# test_required_checks_fail_closed.sh; here are the two filters before it.
test_a_change_of_the_copy_starts_that_build() {
    local on want path pattern patterns
    on="$(awk '$0 == "on:" { f = 1 } f && /^$/ { exit } f' "$WORKFLOWS/release.yml")"
    want='on:
  push:
    branches:
      - main
    tags:
      - "v*"
  pull_request:
    branches:
      - main
  workflow_dispatch:'
    [ "$on" = "$want" ] || { echo "  release.yml starts for:"; echo "$on"; return 1; }
    grep -qxF "  - '**'" "$REPO_ROOT/.github/filters.yml" || { echo "  the filter no longer takes every file"; return 1; }
    patterns="$(sed -n "s/^  - '!\(.*\)'$/\1/p" "$REPO_ROOT/.github/filters.yml")" \
        || { echo "  the filter could not be read"; return 1; }
    [ -n "$patterns" ] || { echo "  read no pattern from the filter"; return 1; }
    for path in PINNED LICENSE "${SCRIPTS[@]}"; do
        while IFS= read -r pattern; do
            # Unquoted: a pattern. Its * also matches a slash here, which only
            # makes this stricter.
            # shellcheck disable=SC2254
            case "bundled-hooks/$path" in $pattern) echo "  '!$pattern' leaves out bundled-hooks/$path"; return 1 ;; esac
        done <<<"$patterns"
    done
}

run_test "the copy is what its pin says" test_the_copy_is_what_its_pin_says
run_test "the pin names the commit, the scripts and the licence" test_the_pin_names_the_commit_the_scripts_and_the_licence
run_test "a changed byte fails" test_a_changed_byte_fails
run_test "a missing script fails" test_a_missing_script_fails
run_test "a link in place of a script fails" test_a_link_fails
run_test "a script that is not executable fails" test_a_script_that_is_not_executable_fails
run_test "a script others may write to fails" test_a_script_others_may_write_to_fails
run_test "a pin of other files fails" test_a_pin_of_other_files_fails
run_test "a linked folder fails" test_a_linked_folder_fails
run_test "a linked pin fails" test_a_linked_pin_fails
run_test "a name of two lines fails" test_a_name_of_two_lines_fails
run_test "a failing find fails" test_a_failing_find_fails
run_test "a file the pin does not name fails" test_a_file_the_pin_does_not_name_fails
run_test "another pin fails" test_another_pin_fails
run_test "no folder fails" test_no_folder_fails
if make_upstream >"$WORK/out" 2>&1; then
    run_test "an update copies the commit" test_an_update_copies_the_commit
    run_test "an update keeps every byte" test_an_update_keeps_every_byte
    run_test "an update to the same commit changes nothing" test_an_update_to_the_same_commit_changes_nothing
    run_test "a commit that is not on main is refused" test_a_commit_that_is_not_on_main_is_refused
    run_test "a local clone can give a commit that is not on main" test_a_local_clone_can_give_a_commit_that_is_not_on_main
    run_test "a short commit is refused" test_a_short_commit_is_refused
    run_test "a file the list does not name stops the update" test_a_file_the_list_does_not_name_stops_the_update
    run_test "a failing list of the commit changes nothing" test_a_failing_list_of_the_commit_changes_nothing
    run_test "a failed swap puts the old copy back" test_a_failed_swap_puts_the_old_copy_back
    run_test "the new copy is built next to the old one" test_the_new_copy_is_built_next_to_the_old_one
    run_test "verify accepts the commit and changes nothing" test_verify_accepts_the_commit_and_changes_nothing
    run_test "verify refuses a script edited with its pin" test_verify_refuses_a_script_edited_with_its_pin
    run_test "verify refuses a commit that is not on main" test_verify_refuses_a_commit_that_is_not_on_main
    run_test "a failed download fails as one" test_a_failed_download_fails_as_one
    run_test "a commit without a script changes nothing" test_a_commit_without_a_script_changes_nothing
else
    echo "the upstream for the update tests ... FAIL"; cat "$WORK/out"; FAILED=1
fi
run_test "a Homebrew build verifies the pin before the signing key is there" test_a_homebrew_build_verifies_the_pin_before_the_signing_key_is_there
run_test "a change of the copy starts that build" test_a_change_of_the_copy_starts_that_build

COMPLETED=1
exit "$FAILED"
