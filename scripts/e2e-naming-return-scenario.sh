#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app: what plain Return does in
# the speaker naming dialog, with real key and mouse events. The rule
# (docs/architecture/pipeline.md, speaker naming window): Return confirms only
# after a click in the dialog, and the click counts only while the window keeps
# the focus. The unit tests send synthetic events to a hosted window; the way
# from the keyboard to the key window, and a real change of the front app,
# exist only here.
#
#   1. Text and two Returns with no click: nothing is confirmed, the dialog
#      says how to, and the name field keeps its text.
#   2. A click, then another app: its Return arrives there and confirms
#      nothing, and neither does one in the dialog after it is back in front.
#   3. A click, then Return: the dialog confirms with the typed name.
#
# "Nothing is confirmed" is never read right after the Return, when the app may
# not have seen it yet: a digit typed behind it has to show up first, and a
# confirm takes the job out of speakerNamingPending within the same event.
# Digits, because a text view may capitalize or correct a word.
#
# Counter-tests, each a build that has to fail here: one from before the rule
# fails steps 1, 2 and 3 (no hint, Return confirms nothing), one that keeps the
# click when the window loses the focus fails step 2, and step 3 with it, since
# the dialog is gone by then.
# scripts/tests/test_naming_return_scenario.sh runs this script against a
# stand-in for the app with these defects.
#
# Made for a throwaway VM (scripts/vm/run-gui-e2e.sh --lane naming-return): it
# moves the pointer, clicks, types into whatever is in front, and leaves the
# job, its transcript, the learned voice and TextEdit behind. It refuses to
# start outside a VM, where its keys would go to somebody's own windows.
#
# Usage: bash scripts/e2e-naming-return-scenario.sh [--bundle-id ID]
#
# Exit: 0 all checks passed, 1 a check failed, 2 usage or not in a VM, 3 the
# host lacks the Accessibility grant.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
while [ $# -gt 0 ]; do
    case "$1" in
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done

if [ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" != 1 ]; then
    echo "not in a VM: this scenario clicks and types into whatever is in front (scripts/vm/run-gui-e2e.sh --lane naming-return)" >&2
    exit 2
fi

# Seconds the app gets to answer a key or a click. The test against the
# stand-in, which answers at once, sets 0.
WAIT="${NAMING_RETURN_WAIT:-5}"
FIXTURE="$ROOT/app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav"
# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
set +e

JOB="" FIELD="" WAITING=speakerNamingPending
job_field() { rpc GET "/v1/jobs/$JOB" | jq -r "$1 // empty" 2>/dev/null; }
job_state_is() { [ "$(job_field .state)" = "$1" ]; }
job_left_naming() { local s; s="$(job_field .state)"; [ -n "$s" ] && [ "$s" != "$WAITING" ]; }
# Holds too when the job ended without waiting for names, so that is not
# waited out.
job_waits_or_ended() { job_state_is "$WAITING" || job_state_is "done" || job_state_is error; }
still_waiting() { job_state_is "$WAITING" && pass "$1" || fail "$1: the job is '$(job_field .state)'"; }

# in_dialog COMMAND ID ARGS...: a driver command on an element of the dialog.
in_dialog() { local c="$1" id="$2"; shift 2; gd "$c" --id "$id" --window speaker-naming "$@"; }
field_text() { in_dialog value "$FIELD" | sed -n 's/^value=//p'; }
hint_shown() { gd wait-element --id naming-return-hint --window speaker-naming --timeout "$WAIT" >/dev/null; }
# hint_gone TIMEOUT: with 0, whether it is absent now.
hint_gone() { gd wait-element --id naming-return-hint --window speaker-naming --gone --timeout "$1" >/dev/null; }
# keys KEY...: real key events to whatever window is key.
keys() { local k; for k in "$@"; do gd key --key "$k" --global >/dev/null; done; }
click_dialog() { in_dialog click "$FIELD" >/dev/null; }
in_front() { "$G" windows --bundle-id "$1" | grep '^frontmost=true' >/dev/null; }

NOTE="$WORK/note.txt" TEXTEDIT=com.apple.TextEdit
# note COMMAND ARGS...: a driver command on TextEdit's text, found by its role:
# the note is the only document, and its text area the only one.
note() { local c="$1"; shift; "$G" "$c" --role AXTextArea "$@" --bundle-id "$TEXTEDIT"; }

# Without a waiting job and its dialog no later step can say anything.
give_up() { fail "$1"; summary; }

preflight
step "a job waits for names and its dialog is in front"
await_pred "$PIPELINE_IDLE" 10 && pass "the pipeline is idle" || give_up "the pipeline is busy before the scenario"
cp "$FIXTURE" "$WORK/naming_return.wav"
JOB="$(rpc_json POST /v1/jobs "$(jq -nc --arg p "$WORK/naming_return.wav" '{paths: [$p]}')" | jq -r '.jobIDs[0] // empty')"
[ -n "$JOB" ] || give_up "POST /v1/jobs gave no job"
POLL_INTERVAL=1 poll 300 "the job to wait for names" job_waits_or_ended
job_state_is "$WAITING" && pass "the job waits for names" || give_up "the job is '$(job_field .state)', not waiting for names"
LABEL="$(rpc GET "/v1/jobs/$JOB/naming" | jq -r '[.speakers[].label] | sort | first // empty')"
[ -n "$LABEL" ] || give_up "the job's naming lists no speaker"
FIELD="speaker-name-$LABEL"
gd wait-window speaker-naming --timeout 15 >/dev/null || give_up "the dialog did not open"
# The buttons are locked at first. Past that, a Return that confirms nothing
# was refused by the rule and not by the lock.
gd wait-value --id confirm-button --window speaker-naming --enabled true --timeout 10 >/dev/null \
    || give_up "Confirm was never enabled"
poll "$WAIT" "the app in front" in_front "$BUNDLE_ID" && pass "the dialog is up, Confirm is enabled, the app is in front" \
    || give_up "the app is not in front"

step "1. text and Return twice, without a click"
in_dialog type "$FIELD" --clear --text 123 >/dev/null
[ "$(field_text)" = 123 ] && pass "before: the field reads 123" || fail "before: the field reads '$(field_text)', not 123"
hint_gone 0 && pass "before: no hint" || fail "before: the hint is there without any Return"
keys return return 4
# A field that had answered the Return would have selected its text, and the 4
# replaced it.
in_dialog wait-value "$FIELD" --value 1234 --timeout "$WAIT" >/dev/null \
    && pass "after: the next digit went behind the text" || fail "after: the field reads '$(field_text)', not 1234"
hint_shown && pass "after: the dialog says how to confirm" || fail "after: no hint"
still_waiting "after: nothing was confirmed"

step "2. a click, then another app and back"
click_dialog && hint_gone "$WAIT" && pass "before: the click counted, it took the hint away" \
    || fail "before: the click did not take the hint away"
still_waiting "before: the click confirmed nothing"
: >"$NOTE"
open -b "$TEXTEDIT" "$NOTE"
poll 20 "TextEdit in front" in_front "$TEXTEDIT" && ! in_front "$BUNDLE_ID" || give_up "before: TextEdit is not in front"
note wait-element --timeout 10 >/dev/null || give_up "before: TextEdit is in front, but its text area was not found"
pass "before: TextEdit is in front with an empty note"
keys 1 return 2
note wait-value --value $'1\n2' --timeout "$WAIT" >/dev/null \
    && pass "after: TextEdit got its Return" || fail "after: TextEdit reads '$(note value | sed -n '/^value=/,/^enabled=/p')'"
hint_gone 0 && pass "after: the dialog did not answer it" || fail "after: the dialog answered TextEdit's Return"
still_waiting "after: TextEdit's Return confirmed nothing"

gd front >/dev/null
poll "$WAIT" "the app in front" in_front "$BUNDLE_ID" && pass "before: the app is in front again, without a click" \
    || give_up "before: the app did not come back to the front"
BEFORE="$(field_text)"
[ -n "$BEFORE" ] || give_up "before: the name field is empty or could not be read"
keys return 5
in_dialog wait-value "$FIELD" --value "$BEFORE" --not --timeout "$WAIT" >/dev/null \
    && pass "after: the dialog got the keys" || fail "after: the digit behind the Return did not arrive in the dialog"
hint_shown && pass "after: the earlier click no longer counts" || fail "after: no hint for a Return with an old click"
still_waiting "after: an old click confirmed nothing"

step "3. a click, then Return"
NAME="$(field_text)"
[ -n "$NAME" ] && pass "before: the field reads $NAME" || give_up "before: the field is empty"
click_dialog && hint_gone "$WAIT" && pass "before: the click counted" || fail "before: the click did not take the hint away"
still_waiting "before: the job waits for names"
in_front "$BUNDLE_ID" || give_up "before: the app is not in front"
keys return
if poll "$WAIT" "the job to leave naming" job_left_naming; then
    pass "after: Return confirmed"
    gd wait-window speaker-naming --gone --timeout 10 >/dev/null \
        && pass "after: the dialog closed" || fail "after: the dialog is still open"
    POLL_INTERVAL=1 poll 300 "the job to end" job_state_is "done"
    TRANSCRIPT="$(job_field .transcriptPath)"
    grep -qF "$NAME: " "$TRANSCRIPT" 2>/dev/null && pass "after: the transcript has the speaker $NAME" \
        || fail "after: no speaker $NAME in '$TRANSCRIPT' (job '$(job_field .state)')"
else fail "after: Return confirmed nothing"; fi

summary
