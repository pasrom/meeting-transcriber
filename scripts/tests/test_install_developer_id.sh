#!/usr/bin/env bash
# Regression test for .github/actions/install-developer-id.
#
# Pins the rule the action states: the signing key is imported so that only
# codesign can use it, no password is passed as a program argument, and the
# keychain locks itself after an hour. The step's script is taken out of
# action.yml and run as it is, with `security`, `codesign` and the search-list
# script replaced by fakes, so no keychain is touched here. That the real
# `security` accepts these commands shows only in a workflow run.

set -uo pipefail   # NOT -e: harness keeps running on test failure

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ACTION="$REPO_ROOT/.github/actions/install-developer-id/action.yml"

FAILED=0
TMP=$(mktemp -d)
# See test_kill_and_verify_gone.sh for why an aborted run needs this.
COMPLETED=0
finish() {
    local rc=$?
    rm -rf "$TMP"
    if [ "$COMPLETED" -ne 1 ]; then
        echo "FAIL: the test aborted before reaching its end" >&2
        exit 1
    fi
    exit "$rc"
}
trap finish EXIT

run_test() {
    local name="$1"
    printf '%s ... ' "$name"
    if "$name"; then printf 'PASS\n'; else printf 'FAIL\n'; FAILED=1; fi
}

# The block under the step's `run: |`, without its indentation.
awk '/^      run: \|$/ {on=1; next} on {sub(/^        /, ""); print}' "$ACTION" > "$TMP/step.sh"
[ -s "$TMP/step.sh" ] || { echo "FAIL: no script found in $ACTION" >&2; COMPLETED=1; exit 1; }

# The fake `security` keeps its arguments in $STATE/args and every command it
# was given, by argument or on stdin, in $STATE/commands with one word per
# line. shlex reads quotes and backslashes the way `security -i` does.
mkdir -p "$TMP/bin" "$TMP/workspace/scripts"
cat > "$TMP/bin/security" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STATE/args"
env >> "$STATE/environment"
if [ "${1:-}" = "-i" ]; then
    python3 -I -c 'import shlex, sys
for word in shlex.split(sys.stdin.read()): print(word)' > "$STATE/words"
else
    printf '%s\n' "$@" > "$STATE/words"
fi
command=$(head -1 "$STATE/words")
{ echo "== $command"; cat "$STATE/words"; } >> "$STATE/commands"
[ "$command" != "${FAIL_ON:-}" ] || exit 1
[ "$command" != "${END_ON:-}" ] || kill -TERM "$PPID"
case "$command" in
    create-keychain) touch "$KEYCHAIN" ;;
    delete-keychain) rm -f "$KEYCHAIN" ;;
    import) [ -f "$(sed -n 2p "$STATE/words")" ] || exit 1 ;;
    set-key-partition-list)
        printf '    0x0000000E <uint32>=0x00000001 \n' ;;
    find-identity)
        echo '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: Example"'
        echo "     ${IDENTITIES:-1} valid identities found" ;;
esac
EOF
# HANG: codesign waits for an answer that does not come. The step's own waiting
# is made short by a `sleep` that returns at once.
cat > "$TMP/bin/codesign" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "$STATE/codesign"
echo "$$" > "$STATE/codesign.pid"
[ -z "${HANG:-}" ] || exec /bin/sleep 20 >/dev/null 2>&1
exit "${CODESIGN_RC:-0}"
EOF
printf '#!/bin/bash\nexec /bin/sleep 0.01\n' > "$TMP/bin/sleep"
cat > "$TMP/workspace/scripts/keychain-prepend.sh" <<'EOF'
#!/bin/bash
echo "$1" > "$STATE/prepended"
EOF
chmod +x "$TMP/bin/"* "$TMP/workspace/scripts/keychain-prepend.sh"

# Spaces, quotes and backslashes: what has to survive the way through stdin.
# shellcheck disable=SC2016  # the dollar sign and backquotes are meant literally
PASSWORD='p a"s\s'\''$x`y`#;1'

# Runs the step; NAME=value arguments steer the fake. Sets RC and OUT.
install() {
    STATE="$TMP/state"
    rm -rf "$STATE" "$TMP/runner temp"
    mkdir -p "$STATE" "$TMP/runner temp"
    KEYCHAIN="$TMP/runner temp/signing.keychain-db"
    OUT=$(env "$@" PATH="$TMP/bin:$PATH" STATE="$STATE" KEYCHAIN="$KEYCHAIN" \
        RUNNER_TEMP="$TMP/runner temp" GITHUB_WORKSPACE="$TMP/workspace" GITHUB_OUTPUT="$STATE/output" \
        KEYCHAIN_NAME=signing.keychain-db DEVELOPER_ID_CERT="$(printf 'cert' | base64)" \
        DEVELOPER_ID_CERT_PASSWORD="${CERT_PASSWORD-$PASSWORD}" /bin/bash "$TMP/step.sh" 2>&1)
    RC=$?
}

# The words of one command, one per line.
words_of() { awk -v c="== $1" '/^== / {on = ($0 == c); next} on' "$STATE/commands"; }
# The word after an option of a command.
value_of() { words_of "$1" | grep -A1 -xF -- "$2" | tail -1; }

# The tests up to the failing runs all look at one run that succeeds.
test_succeeds_and_hands_on_the_keychain() {
    [ "$RC" -eq 0 ] && [ -f "$KEYCHAIN" ] \
        && [ "$(cat "$STATE/output")" = "keychain-path=$KEYCHAIN" ] \
        && [ "$(cat "$STATE/prepended")" = "$KEYCHAIN" ]
}

test_the_attributes_of_the_key_are_not_logged() {
    ! grep -q '0x0000000E' <<< "$OUT"
}

test_only_codesign_may_use_the_key() {
    [ "$(words_of import | grep -cxF -- -T)" -eq 1 ] \
        && [ "$(value_of import -T)" = /usr/bin/codesign ] \
        && ! words_of import | grep -qxF -- -A \
        && [ "$(value_of set-key-partition-list -S)" = "apple:" ]
}

test_no_password_is_an_argument() {
    local keychain_password
    keychain_password=$(value_of create-keychain -p)
    [ "${#keychain_password}" -ge 40 ] \
        && ! grep -qF -- "$keychain_password" "$STATE/args" \
        && ! grep -qF -- "$PASSWORD" "$STATE/args"
}

test_the_certificate_is_not_in_the_environment_of_programs() {
    [ -s "$STATE/environment" ] && ! grep -q '^DEVELOPER_ID_CERT' "$STATE/environment" \
        && ! grep -qF -- "$PASSWORD" "$STATE/environment"
}

test_passwords_arrive_unchanged() {
    [ "$(value_of import -P)" = "$PASSWORD" ] \
        && [ "$(value_of unlock-keychain -p)" = "$(value_of create-keychain -p)" ] \
        && [ "$(value_of set-key-partition-list -k)" = "$(value_of create-keychain -p)" ]
}

test_keychain_locks_after_an_hour() {
    [ "$(value_of set-keychain-settings -lut)" = 3600 ]
}

# A step that failed or was ended hands on no path, so no later step could
# clean up.
test_a_step_without_an_outcome_leaves_nothing_behind() {
    local how
    for how in FAIL_ON=import FAIL_ON=set-key-partition-list END_ON=set-keychain-settings IDENTITIES=0 CODESIGN_RC=1; do
        install "$how"
        if [ -s "$STATE/output" ] || ! grep -q '^== create-keychain' "$STATE/commands" \
            || [ -n "$(ls -A "$TMP/runner temp")" ]; then
            echo "after $how"
            return 1
        fi
    done
}

test_the_key_is_tried_before_it_is_handed_on() {
    grep -qxF 0123456789ABCDEF0123456789ABCDEF01234567 "$STATE/codesign" \
        && grep -qxF -- --timestamp=none "$STATE/codesign" \
        && [ "$(grep -A1 -xF -- --keychain "$STATE/codesign" | tail -1)" = "$KEYCHAIN" ]
}

test_a_codesign_that_waits_is_ended() {
    install HANG=1
    [ "$RC" -ne 0 ] && grep -q '::error::.*two minutes' <<< "$OUT" && [ ! -s "$STATE/output" ] \
        && ! kill -0 "$(cat "$STATE/codesign.pid")" 2>/dev/null && [ -z "$(ls -A "$TMP/runner temp")" ]
}

test_a_line_break_in_the_password_stops_with_a_message() {
    CERT_PASSWORD=$'first-half\nsecond-half' install A=1
    [ "$RC" -ne 0 ] && grep -q '::error::.*line break' <<< "$OUT" \
        && ! grep -q 'half' <<< "$OUT" && [ ! -e "$STATE/commands" ]
}

test_the_certificate_file_is_gone_after_success() {
    [ "$(ls -A "$TMP/runner temp")" = signing.keychain-db ]
}

# Whether the driver a workflow runs signs for the last time before it starts
# its meeting. Everything up to there is a build of a few minutes.
signs_only_before_its_meeting() {
    local driver last_signature meeting
    driver=$(sed -nE 's/^ *bash (scripts\/e2e-[a-z-]+\.sh).*/\1/p' "$1")
    [ -f "$REPO_ROOT/$driver" ] || return 1
    last_signature=$(grep -nE '^[^#]*(--redeploy-only|resign_deployed_bundle|codesign |run_app\.sh)' "$REPO_ROOT/$driver" | tail -1 | cut -d: -f1)
    meeting=$(grep -n '^log "Starting meeting-simulator' "$REPO_ROOT/$driver" | head -1 | cut -d: -f1)
    [ -n "$last_signature" ] && [ -n "$meeting" ] && [ "$last_signature" -lt "$meeting" ]
}

# Every job that signs has to end before the keychain locks, or sign for the
# last time early.
test_no_signing_job_outlasts_the_keychain() {
    local f minutes bad=0 seen=0
    while IFS= read -r f; do
        seen=$((seen + 1))
        minutes=$(awk '/^    timeout-minutes: / {print $2}' "$f" | sort -n | tail -1)
        if { [ -z "$minutes" ] || [ "$minutes" -ge 60 ]; } && ! signs_only_before_its_meeting "$f"; then
            echo "$f: ${minutes:-no} minutes"
            bad=1
        fi
    done < <(grep -l 'uses: ./.github/actions/install-developer-id' "$REPO_ROOT"/.github/workflows/*.yml)
    [ "$seen" -gt 0 ] && [ "$bad" -eq 0 ]
}

# The keychain goes after the last step that signs or reads a signature, so that
# nothing they read depends on it being there, and before the release. It also
# goes when a step before it failed.
test_release_deletes_the_keychain_between_signing_and_publishing() {
    awk '/^      - (name|uses): / {step = $0; sub(/^      - (name|uses): /, "", step); next}
        /^ *#/ {next}
        /build_release\.sh|release-signing-gate\.sh|codesign |bundle_has_time_sensitive|lib\/signing\.sh|security (cms|find-identity)/ {print "signs " step}
        /security delete-keychain/ {print "cleans " step}
        /ncipollo\/release-action|gh release/ {print "publishes " step}' "$REPO_ROOT/.github/workflows/release.yml" \
        | awk '{print $1}' | uniq | tr '\n' ' ' > "$TMP/order"
    [ "$(cat "$TMP/order")" = "signs cleans publishes " ] || { cat "$TMP/order"; return 1; }
    grep -B2 'security delete-keychain' "$REPO_ROOT/.github/workflows/release.yml" | grep -q '^ *if: always() '
}

install A=1
run_test test_succeeds_and_hands_on_the_keychain
run_test test_only_codesign_may_use_the_key
run_test test_the_attributes_of_the_key_are_not_logged
run_test test_no_password_is_an_argument
run_test test_the_certificate_is_not_in_the_environment_of_programs
run_test test_passwords_arrive_unchanged
run_test test_keychain_locks_after_an_hour
run_test test_the_certificate_file_is_gone_after_success
run_test test_the_key_is_tried_before_it_is_handed_on
run_test test_a_step_without_an_outcome_leaves_nothing_behind
run_test test_a_codesign_that_waits_is_ended
run_test test_a_line_break_in_the_password_stops_with_a_message
run_test test_no_signing_job_outlasts_the_keychain
run_test test_release_deletes_the_keychain_between_signing_and_publishing

COMPLETED=1
exit "$FAILED"
