#!/usr/bin/env bash
# shellcheck disable=SC2329  # test functions are invoked indirectly via run_test
# Tests that the build scripts put the ready-made hooks into the Homebrew app
# before it is signed, and leave them out of the App Store one.
#
# run_app.sh and build_release.sh run here from start to end in a small copy of
# the repository. What compiles, signs or packs is a stand-in; the one for
# codesign keeps the Resources folder as it is at the moment of signing, since
# a file added later would break the signature.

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

mkdir -p "$WORK/bin"
stub() { cat >"$WORK/bin/$1"; chmod +x "$WORK/bin/$1"; }
stub swift <<'EOF'
#!/bin/bash
for dir in .build .build-appstore; do
    mkdir -p "$dir/release"; echo program >"$dir/release/MeetingTranscriber"
done
EOF
stub codesign <<'EOF'
#!/bin/bash
case " $* " in *" --sign "*) cp -Rp "${!#}/Contents/Resources" "$AT_SIGNING" ;; esac
EOF
# No certificate in the keychain, and a DMG nobody looks at.
stub security </dev/null
stub hdiutil </dev/null

ROOT="$WORK/repo"
SPM="$ROOT/app/MeetingTranscriber"
AT_SIGNING="$WORK/at-signing"
SIGNED_HOOKS="$AT_SIGNING/${BUNDLED_HOOKS_IN_APP#Contents/Resources/}"

stage() {
    local app="$REPO_ROOT/app/MeetingTranscriber"
    rm -rf "$ROOT" "$AT_SIGNING"
    mkdir -p "$ROOT/scripts" "$SPM/Sources" || return 1
    cp "$REPO_ROOT/VERSION" "$REPO_ROOT/LICENSE" "$ROOT/" || return 1
    cp -Rp "$REPO_ROOT/licenses" "$REPO_ROOT/bundled-hooks" "$ROOT/" || return 1
    cp "$REPO_ROOT/scripts/run_app.sh" "$REPO_ROOT/scripts/build_release.sh" "$ROOT/scripts/" || return 1
    cp -Rp "$REPO_ROOT/scripts/lib" "$ROOT/scripts/lib" || return 1
    cp "$app/Sources/Info.plist" "$SPM/Sources/" || return 1
    cp -Rp "$app/Entitlements" "$SPM/Entitlements" || return 1
    echo model >"$WORK/localvqe-test.gguf"
    printf '#!/bin/bash\necho "%s"\n' "$WORK/localvqe-test.gguf" >"$ROOT/scripts/fetch-localvqe-model.sh"
    # Says no, so a build that asks it does not go on.
    printf '#!/bin/bash\necho "asked: $*"\nexit 1\n' >"$ROOT/scripts/update-bundled-hooks.sh"
    chmod +x "$ROOT/scripts/fetch-localvqe-model.sh" "$ROOT/scripts/update-bundled-hooks.sh"
}

# build <script> [arguments]: runs it in the staged repository.
build() {
    local script="$1"; shift
    env -u DEVELOPER_ID AT_SIGNING="$AT_SIGNING" MT_SIGN_ADHOC=1 PATH="$WORK/bin:$PATH" \
        bash "$ROOT/scripts/$script" "$@" || { echo "  $script failed"; return 1; }
    [ -d "$AT_SIGNING" ] || { echo "  $script signed nothing"; return 1; }
}
dev_build() { build run_app.sh --build-only; }

test_the_dev_app_is_signed_with_them() { stage && dev_build && check_bundled_hooks "$SIGNED_HOOKS"; }

test_the_release_app_is_signed_with_them() {
    stage && build build_release.sh --no-notarize && check_bundled_hooks "$SIGNED_HOOKS"
}

test_the_app_store_app_has_none() {
    stage && build build_release.sh --appstore --no-notarize || return 1
    [ -f "$AT_SIGNING/LICENSE" ] || { echo "  no resources at all"; return 1; }
    [ ! -e "$SIGNED_HOOKS" ] || { echo "  it has a hooks folder"; return 1; }
}

# run_app.sh builds into the bundle of the build before.
test_a_hook_of_an_earlier_build_does_not_stay() {
    local old="$SPM/.build/MeetingTranscriber-Dev.app/$BUNDLED_HOOKS_IN_APP/old"
    stage && mkdir -p "$old" && echo old >"$old/old.sh" || return 1
    dev_build && check_bundled_hooks "$SIGNED_HOOKS"
}

# A checkout made with umask 002 gives files the group may write to, and one
# made with 077 files no other account of the Mac can read.
test_the_permissions_do_not_depend_on_the_checkout() {
    local mode got
    for mode in ug=rwX,o=rX u=rwX,go=; do
        stage && chmod -R "$mode" "$ROOT/bundled-hooks" && dev_build || return 1
        got="$(cd "$SIGNED_HOOKS" && stat -f '%Lp' . webhook webhook/webhook.sh LICENSE | tr '\n' ' ')"
        [ "$got" = "755 755 755 644 " ] || { echo "  from $mode: $got"; return 1; }
    done
}

# Finder leaves a .DS_Store in every folder somebody opens, and a downloaded
# file says where it is from.
test_only_what_the_pin_names_is_copied() {
    local name=com.example.origin
    stage && : >"$ROOT/bundled-hooks/.DS_Store" || return 1
    xattr -w "$name" web "$ROOT/bundled-hooks/webhook/webhook.sh" || return 1
    dev_build && check_bundled_hooks "$SIGNED_HOOKS" || return 1
    ! xattr "$SIGNED_HOOKS/webhook/webhook.sh" | grep -x "$name"
}

# The pin is a file like any other: it must not say where the build writes.
test_a_path_out_of_the_folder_is_not_copied() {
    stage && echo outside >"$ROOT/outside.sh" || return 1
    echo "$(git hash-object --no-filters "$ROOT/outside.sh") ../outside.sh" >>"$ROOT/bundled-hooks/PINNED"
    if dev_build; then echo "  the build went on"; return 1; fi
    # Refused before anything is copied, that file or another.
    set -- "$SPM/.build/MeetingTranscriber-Dev.app/Contents/Resources/"{outside.sh,hooks}
    if [ -e "$1" ] || [ -e "$2" ]; then echo "  something was copied"; return 1; fi
}

test_a_changed_copy_stops_the_build() {
    local args
    for args in "run_app.sh --build-only" "build_release.sh --no-notarize"; do
        stage || return 1
        echo "# edited" >>"$ROOT/bundled-hooks/webhook/webhook.sh"
        # shellcheck disable=SC2086  # a script and its argument
        if build $args; then echo "  $args went on"; return 1; fi
        [ ! -e "$AT_SIGNING" ] || { echo "  $args signed it"; return 1; }
    done
}

# The check against the hooks repository, before the long part of the build. The
# other builds here pass because they do not ask: they need no network.
test_a_build_to_be_notarized_verifies_the_pin_first() {
    local said
    stage || return 1
    if said="$(build build_release.sh 2>&1)"; then echo "  the build went on"; return 1; fi
    grep -qx "asked: --verify" <<<"$said" || { echo "  it did not ask:"; echo "$said"; return 1; }
    [ ! -e "$SPM/.build" ] || { echo "  it compiled first"; return 1; }
    # The App Store app carries none. Without an identity this one stops later.
    said="$(build build_release.sh --appstore 2>&1)"
    grep -q "DEVELOPER_ID not set" <<<"$said" && ! grep "asked:" <<<"$said"
}

run_test "the dev app is signed with the hooks in it" test_the_dev_app_is_signed_with_them
run_test "the release app is signed with the hooks in it" test_the_release_app_is_signed_with_them
run_test "the App Store app has none" test_the_app_store_app_has_none
run_test "a hook of an earlier build does not stay" test_a_hook_of_an_earlier_build_does_not_stay
run_test "the permissions do not depend on the checkout" test_the_permissions_do_not_depend_on_the_checkout
run_test "only what the pin names is copied" test_only_what_the_pin_names_is_copied
run_test "a path out of the folder is not copied" test_a_path_out_of_the_folder_is_not_copied
run_test "a changed copy stops the build" test_a_changed_copy_stops_the_build
run_test "a build to be notarized verifies the pin first" test_a_build_to_be_notarized_verifies_the_pin_first

COMPLETED=1
exit "$FAILED"
