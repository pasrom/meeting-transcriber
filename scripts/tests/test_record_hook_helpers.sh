#!/bin/bash
# Tests of what the record-only lane needs for its hook: the hook program, the
# check of the payload it got, and putting the user's hook list back, which is
# stored as data. The payload is the documented sample, so a change of the
# contract that the lane does not follow is red here and not on the runner.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/e2e-helpers.sh
source "$ROOT/scripts/lib/e2e-helpers.sh"

TMP="$(cd "$(mktemp -d)" && pwd -P)"
# Set at the very end; see test_kill_and_verify_gone.sh for why a `set -u`
# abort would otherwise read as a pass.
COMPLETED=0
cleanup() {
    local rc=$?
    rm -rf "$TMP"
    if [ "$COMPLETED" -ne 1 ]; then
        echo "FAIL: the test aborted before reaching its end" >&2
        exit 1
    fi
    exit "$rc"
}
trap cleanup EXIT
PASSED=0
ok()  { echo "$1 ... PASS"; PASSED=$(( PASSED + 1 )); }
bad() { echo "$1 ... FAIL: $2"; exit 1; }
expect() {
    local name="$1" expected="$2" actual="$3"
    if [ "$actual" = "$expected" ]; then ok "$name"; else bad "$name" "expected '$expected', got '$actual'"; fi
}

# --- the payload against the sidecar -----------------------------------------

STEM=20260115_110003
SIDECAR="$TMP/${STEM}_meta.json"
jq -n --arg stem "$STEM" '{version: 3, startedAt: "2026-01-15T10:00:03Z", stoppedAt: "2026-01-15T10:46:02Z",
    files: {mix: "\($stem)_mix.wav", app: null, mic: "\($stem)_mic.wav"}}' >"$SIDECAR"
GOOD="$TMP/good.json"
sed "s#/Users/me/Meetings/recordings#$TMP#g" "$ROOT/docs/hooks/recording.finished-record-only.json" >"$GOOD"
COPIES="$TMP/good.input"
mkdir "$COPIES"
for track in mix mic; do
    echo "$track" >"$TMP/${STEM}_$track.wav"
    cp "$TMP/${STEM}_$track.wav" "$COPIES/$track.wav"
done
cp "$SIDECAR" "$COPIES/sidecar.json"
expect the_documented_sample_matches "" "$(record_hook_violation "$GOOD" "$SIDECAR")"

expect_violation() {
    local name="$1" edit="$2" wants="$3" got
    jq -c "$edit" "$GOOD" >"$TMP/bad.json"
    got="$(record_hook_violation "$TMP/bad.json" "$SIDECAR")"
    case "$got" in *"$wants"*) ok "$name" ;; *) bad "$name" "got '$got'" ;; esac
}
expect_violation another_event '.event = "notes.finished"' "event is notes.finished"
expect_violation a_job '.job_id = "x"' "job_id is x"
expect_violation another_mode '.recording.mode = "processed"' "mode is processed"
expect_violation no_files '.recording.files = null' "files.mix is null"
expect_violation another_mix '.recording.files.mix.path = "/a_mix.wav"' "files.mix is {"
expect_violation a_track_nobody_recorded '.recording.files.app.path = "/a_app.wav"' "files.app is {"
expect_violation a_track_left_out '.recording.files.mic.path = null' "files.mic is {"
expect_violation a_track_without_a_copy '.recording.files.mic.input_path = null' "files.mic is {"
expect_violation another_sidecar '.recording.files.sidecar.path = "/a_meta.json"' "files.sidecar is {"
expect_violation another_start '.capture.started_at = "2026-01-15T10:00:05.112Z"' "capture.started_at is"
expect_violation the_end_of_the_mix '.capture.ended_at = "2026-01-15T10:46:14.020Z"' "capture.ended_at is"
expect_violation no_capture '.capture = null' "could not be read"
jq . "$GOOD" >"$TMP/bad.json"
expect more_than_one_line "the payload is not one line" "$(record_hook_violation "$TMP/bad.json" "$SIDECAR")"
echo other >"$COPIES/mic.wav"
expect another_copy "the hook could not read a copy of files.mic" "$(record_hook_violation "$GOOD" "$SIDECAR")"
rm "$COPIES/mic.wav"
expect no_copy "the hook could not read a copy of files.mic" "$(record_hook_violation "$GOOD" "$SIDECAR")"

# --- the hook program ---------------------------------------------------------

mkdir "$TMP/hook"
HOOK="$(write_record_hook "$TMP/hook")"
ID="$(jq -r .event_id "$GOOD")"
touch "$TMP/hook/hold"
mkdir -p "$TMP/run/input"
echo copy >"$TMP/run/input/mix.wav"
(cd "$TMP/run" && exec "$HOOK" <"$GOOD") &
HOOK_PID=$!
got_payload() { [ -f "$TMP/hook/$ID.json" ]; }
poll_until 10 0.1 got_payload || bad the_hook_keeps_the_payload "no file"
if cmp -s "$GOOD" "$TMP/hook/$ID.json"; then ok the_hook_keeps_the_payload; else bad the_hook_keeps_the_payload "other bytes"; fi
expect the_hook_keeps_the_copies copy "$(cat "$TMP/hook/$ID.input/mix.wav")"
sleep 0.5
if [ ! -e "$TMP/hook/$ID.done" ] && kill -0 "$HOOK_PID"; then ok the_hook_is_held; else bad the_hook_is_held "it ended"; fi
rm "$TMP/hook/hold"
if wait "$HOOK_PID" && [ -e "$TMP/hook/$ID.done" ]; then ok the_hook_ends_when_let_go; else bad the_hook_ends_when_let_go "no mark"; fi

# --- the user's hook list -----------------------------------------------------

BUNDLE=test.e2e.hooks
PLIST="$TMP/$BUNDLE.plist"
dev_standard_plist() { printf '%s' "$PLIST"; }
dev_container_plist() { printf '%s' "$TMP/none.plist"; }
hex() { printf '%s' "$1" | xxd -p | tr -d '\n'; }
stored() { /usr/bin/defaults export "$PLIST" - | plutil -extract hooks raw -o - - | base64 -D; }
# Long enough that a property list breaks it over several lines.
USERS='[{"id":"11111111-1111-4111-8111-111111111111","path":"/Users/me/bin/archive-notes","enabled":true,"events":["notes.finished"]}]'
write_dev_default "$BUNDLE" hooks "$(hex "$USERS")" data
expect the_list_is_written_as_data "$USERS" "$(stored)"
dev_defaults_record "$TMP/record" "$BUNDLE" hooks || bad the_list_is_recorded "refused"
write_dev_default "$BUNDLE" hooks "$(hex '[]')" data
defaults_mark_lane_values "$TMP/record"
expect the_lane_has_its_own_list "[]" "$(stored)"
defaults_restore_record "$TMP/record" || bad the_users_list_comes_back "restore failed"
expect the_users_list_comes_back "$USERS" "$(stored)"

COMPLETED=1
echo "$PASSED passed"
