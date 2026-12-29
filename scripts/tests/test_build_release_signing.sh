#!/usr/bin/env bash
# Regression test for scripts/build_release.sh: codesign-identity detection and
# making the DMG.
#
# Bug history:
#   `SIGN_HASH=$(security find-identity ... | grep | head -1)` aborted under
#   `set -euo pipefail` when no codesign identity existed (grep exits 1 on
#   no match → pipefail → set -e). Fixed by appending `|| true`.
#
# This test sources build_release.sh and calls detect_sign_hash() directly
# with a PATH-stubbed `security` to simulate "no identity installed".

set -uo pipefail   # NOT -e: harness keeps running on test failure

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

FAILED=0

run_test() {
    local name="$1"
    printf '%s ... ' "$name"
    if "$name"; then printf 'PASS\n'; else printf 'FAIL\n'; FAILED=1; fi
}

# Creates a stub PATH directory containing a no-op `security` and prints its path.
# Caller is responsible for cleanup.
make_security_stub() {
    local dir
    dir=$(mktemp -d)
    cat > "$dir/security" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$dir/security"
    printf '%s' "$dir"
}

test_detect_sign_hash_empty_when_no_identity() {
    local stub_dir result rc
    stub_dir=$(make_security_stub)
    # Expand $stub_dir now (single command string), not at RETURN time —
    # the local goes out of scope when the function returns.
    trap "rm -rf -- '$stub_dir'" RETURN

    result=$(PATH="$stub_dir:$PATH" bash -c "set -euo pipefail; source '$REPO_ROOT/scripts/build_release.sh'; detect_sign_hash")
    rc=$?

    if [ "$rc" -ne 0 ]; then
        echo
        echo "  detect_sign_hash aborted with exit $rc under set -euo pipefail"
        return 1
    fi
    if [ -n "$result" ]; then
        echo
        echo "  expected empty result, got: $result"
        return 1
    fi
    return 0
}

# Read off the script, since making a DMG here would need a built app. The order
# matters: a signature added after Apple has seen the DMG would void its ticket.
test_the_dmg_is_signed_between_making_and_notarizing_it() {
    local build="$REPO_ROOT/scripts/build_release.sh" created signed submitted
    created="$(grep -n '^make_dmg ' "$build" | cut -d: -f1)"
    # shellcheck disable=SC2016  # the pattern holds $ literally
    signed="$(grep -nE '^\[ "\$NOTARIZE" = false \] \|\| codesign .*--timestamp "\$DMG_PATH"$' "$build" | cut -d: -f1)"
    submitted="$(grep -nF 'notarytool submit "$DMG_PATH"' "$build" | cut -d: -f1)"
    if [ -z "$created" ] || [ -z "$signed" ] || [ -z "$submitted" ] \
        || [ "$created" -ge "$signed" ] || [ "$signed" -ge "$submitted" ]; then
        echo
        echo "  made in line '$created', signed in '$signed', submitted in '$submitted'"
        return 1
    fi
}

# Runs make_dmg under the script's own shell options with an hdiutil that fails
# the first $1 times, and prints its exit code and how often hdiutil ran.
make_dmg_with_failures() {
    local dir rc
    dir=$(mktemp -d)
    cat > "$dir/hdiutil" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
[ "$(wc -l < "$CALLS")" -gt "$FAILURES" ]
EOF
    printf '#!/usr/bin/env bash\n' > "$dir/sleep"
    chmod +x "$dir/hdiutil" "$dir/sleep"
    CALLS="$dir/calls" FAILURES="$1" PATH="$dir:$PATH" \
        bash -c "set -euo pipefail; source '$REPO_ROOT/scripts/build_release.sh'; make_dmg from to.dmg" 2>/dev/null
    rc=$?
    echo "$rc $(wc -l < "$dir/calls" | tr -d ' ')"
    rm -rf -- "$dir"
}

test_a_busy_hdiutil_is_tried_again_up_to_five_times() {
    local failures got want
    for failures in 0 1 4 5; do
        case "$failures" in
            5) want="1 5" ;;
            *) want="0 $((failures + 1))" ;;
        esac
        got="$(make_dmg_with_failures "$failures")"
        if [ "$got" != "$want" ]; then
            echo
            echo "  $failures failures: exit code and tries '$got', expected '$want'"
            return 1
        fi
    done
}

run_test test_detect_sign_hash_empty_when_no_identity
run_test test_the_dmg_is_signed_between_making_and_notarizing_it
run_test test_a_busy_hdiutil_is_tried_again_up_to_five_times

exit "$FAILED"
