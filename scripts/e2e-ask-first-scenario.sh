#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app: what each choice under
# Settings > Meetings > Apps to Watch does when a call comes in. The call is a
# simulated Microsoft Teams call (scripts/simulate-teams-call.swift, run under
# the process name Teams has, but not signed by Microsoft, so the app does not
# know it as Teams and asks about it even without "Ask first"), the choice is made in the Settings window, and
# the question is answered over the debug RPC.
#
#   relaunch              "Ask first" chosen in the list is still chosen after a
#                         quit from the menu and a new start
#   Ask first, no         nothing is recorded while the question is open, nor
#                         after the no, and the same call is not asked about again
#   Ask first, yes        the next call asks again; a yes makes one recording
#   Record automatically  asked about all the same, since the process is not
#                         known; a yes makes one recording
#   Off                   no question and no recording
#   Ask first, no answer  the same call, so it was there to be found all along:
#                         the question closes after five minutes, is asked again
#                         a minute later and is withdrawn when the call ends;
#                         nothing is recorded
#
# "Recorded" is read from the disk: files in the staging folder while a
# recording runs, and one sidecar per finished recording in the output folder,
# whose files have to hold the audio of the call. Record-only mode is on, so no
# speech model is needed. A failed check saves /state, the app's log and a
# listing of both folders to $EVIDENCE, which run-gui-e2e.sh copies out.
#
# Made for a throwaway VM (scripts/vm/run-gui-e2e.sh --lane ask-first): it
# changes settings, leaves recordings behind and quits and starts the app. It
# takes about ten minutes, six of them the unanswered question.
#
# A build without the "Ask first" choice fails at once and says so.
#
# Usage: bash scripts/e2e-ask-first-scenario.sh --app PATH [--bundle-id ID]
#   --app  the installed dev app, started again after the quit;
#   APP_PATH in the environment does the same
#
# Exit: 0 all checks passed, 1 a check failed, 2 usage, 3 the host lacks the
# Accessibility grant.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
APP_PATH="${APP_PATH:-}"
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP_PATH="$2"; shift ;;
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done
[ -d "$APP_PATH" ] || { echo "--app PATH or APP_PATH (the installed dev app) is required" >&2; exit 2; }

# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"
FIXTURE="$ROOT/app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav"
STAGING="$HOME/Library/Application Support/MeetingTranscriber/recordings"
EVIDENCE="${EVIDENCE:-/tmp/mt-e2e-evidence}"
APP_NAME="Microsoft Teams"
D=.settings.detection
OUTPUT=""
WORK="$(mktemp -d)"
MARK="$WORK/mark"
CALL_PID=""

# The folders are listed with sizes and times, hidden files too: a finished
# recording is first written there under a temporary name.
save_evidence() {
    local to="$EVIDENCE/$1"
    mkdir -p "$to"
    state >"$to/state.json" || true
    rpc GET "/log?since=$((SECONDS + 5))&limit=5000" >"$to/log.json" || true
    { ls -laT "$STAGING"; ls -laT "$OUTPUT/recordings"; } >"$to/files.txt" 2>&1 || true
    echo "  saved to $to"
}
fail() {
    printf 'FAIL %s\n' "$*"
    FAILS=$((FAILS + 1))
    save_evidence "failure-$FAILS"
}

restore() {
    [ -z "$CALL_PID" ] || kill "$CALL_PID" 2>/dev/null || true
    [ -n "$(app_pids)" ] || launch_app >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap restore EXIT

# ---- the simulated call ------------------------------------------------------

CALL_TOOL="$(swift_tool "$ROOT/scripts/simulate-teams-call.swift")"
cp "$CALL_TOOL" "$WORK/MSTeams"
call_is_up() { grep -q '^call ' "$WORK/call.log"; }
begin_call() {
    : >"$WORK/call.log"
    "$WORK/MSTeams" "$FIXTURE" >"$WORK/call.log" 2>&1 &
    CALL_PID=$!
    poll 15 "the simulated call" call_is_up || fail "no simulated call: $(cat "$WORK/call.log")"
}
end_call() {
    kill "$CALL_PID" 2>/dev/null || fail "the simulated call had already ended"
    wait "$CALL_PID" 2>/dev/null
    CALL_PID=""
}

# ---- what was recorded since MARK ----------------------------------------------

new_mark() { touch "$MARK"; }
# Only what a recording writes there (RecordingFileSuffix), finished or not.
staged() {
    find "$STAGING" -type f -newer "$MARK" \( -name '*_app.wav' -o -name '*_mic.wav' -o -name '*_mix.wav' \
        -o -name '*_mix.partial.wav' -o -name '*_app16k_raw.tmp' -o -name '*_recording.marker' \
        -o -name '*_mic_mute.json' \) 2>/dev/null
}
sidecars() { find "$OUTPUT/recordings" -type f -name '*_meta.json' -newer "$MARK" 2>/dev/null; }
has_staged() { [ -n "$(staged)" ]; }
has_sidecar() { [ -n "$(sidecars)" ]; }
nothing_recorded() { state_is .watchState watching && [ -z "$(staged)$(sidecars)" ]; }
# holds SECS QUESTION: for SECS seconds nothing is recorded, and the open
# question is the one about QUESTION ("null" for none).
holds() {
    local until=$((SECONDS + $1))
    while [ $SECONDS -lt $until ]; do
        nothing_recorded && state_is .pendingConsentApp "$2" || {
            echo "  $(state | jq -c '{watchState, pendingConsentApp}'), files: $(staged) $(sidecars)"
            return 1
        }
        sleep 0.5
    done
}
# holds_audio FILE: at least CALL_SECS seconds of WAV that are not all zero.
# The seconds, or what is wrong, are printed.
CALL_SECS=10
holds_audio() {
    python3 -c '
import array, sys, wave
with wave.open(sys.argv[1], "rb") as w:
    seconds = w.getnframes() / w.getframerate()
    peak = max(map(abs, array.array("h", w.readframes(w.getnframes()))), default=0) if w.getsampwidth() == 2 else -1
print("%.1f s, peak %d" % (seconds, peak))
sys.exit(0 if seconds >= float(sys.argv[2]) and peak > 0 else 1)
' "$1" "$CALL_SECS" 2>&1
}
# Lets the recorded call go on for CALL_SECS, ends it and checks that it left
# exactly one finished recording with its audio, and nothing in staging.
expect_one_recording() {
    local count sidecar track file held until=$((SECONDS + CALL_SECS))
    while [ $SECONDS -lt $until ]; do
        state_is .watchState recording || { fail "the recording stopped while the call went on"; break; }
        sleep 0.5
    done
    end_call
    await_state .watchState watching 90 || fail "the recording did not end with the call"
    poll 30 "the finished recording" has_sidecar
    count="$(sidecars | grep -c .)"
    [ "$count" = 1 ] && pass "one finished recording" || fail "$count finished recordings, expected 1"
    if [ "$count" -ge 1 ]; then
        sidecar="$(sidecars | head -1)"
        [ "$(jq -r '"\(.appName) \(.trigger)"' "$sidecar")" = "$APP_NAME auto" ] \
            && pass "it is the $APP_NAME call, found by the app" || fail "the sidecar says: $(jq -c . "$sidecar")"
        for track in mix app; do
            file="$(jq -r ".files.$track // empty" "$sidecar")"
            held="$([ -n "$file" ] && holds_audio "$(dirname "$sidecar")/$file")" \
                && pass "the $track file holds the call: $held" || fail "the $track file '$file' does not: $held"
        done
    fi
    has_staged && fail "left in the staging folder: $(staged)" || pass "nothing left in the staging folder"
}

# ---- the app ---------------------------------------------------------------------

asks() { await_state .pendingConsentApp "$APP_NAME" 45; }
answer() { rpc_json POST /action/confirmBrowserConsent "{\"granted\":$1}" | jq -e '.resolved == true' >/dev/null; }
# Watching is stopped for a choice and started after it, so that every step
# begins with a detector that has seen nothing.
start_watching() {
    rpc_json POST /v1/watch '{"action":"start"}' >/dev/null
    await_state .watchState watching 30 || fail "watching did not start"
}
stop_watching() {
    rpc_json POST /v1/watch '{"action":"stop"}' >/dev/null
    await_state .watchState null 30 || fail "watching did not stop"
}
LOC=(--id watchTeamsToggle --role AXPopUpButton --window settings)
open_meetings() {
    open_settings
    gd select-row --id settings-tab-meetings --window settings >/dev/null
    gd wait-element --id watchTeamsToggle --role AXPopUpButton --window settings --timeout 5 >/dev/null
}
# choose CHOICE WATCHED ASKING: picks CHOICE for Microsoft Teams in the list.
choose() {
    choose_in_menu "$1" || fail "the picker does not show '$1'"
    await_state "$D.watchTeams" "$2" 5 \
        && await_state "$D.askBeforeRecordingApps | index(\"$APP_NAME\") != null" "$3" 5 \
        && pass "$APP_NAME: $1" || fail "'$1' did not reach /state"
}

preflight
step "the build has the choice"
if ! state_matches "$D | has(\"askBeforeRecordingApps\")"; then
    fail "this build has no \"Ask first\" choice: /state$D has no askBeforeRecordingApps, so it cannot ask before recording a call of a native app"
    summary
fi
pass "/state$D has askBeforeRecordingApps"
OUTPUT="$(jstate .settings.output.directory)"
set +e

step "record-only mode, and \"Ask first\" for $APP_NAME"
open_settings || fail "Settings did not open"
gd select-row --id settings-tab-general --window settings >/dev/null
gd wait-element --id recordOnlyToggle --role AXCheckBox --window settings --timeout 5 >/dev/null
[ "$(jstate .settings.recording.recordOnly)" = true ] \
    || gd press --id recordOnlyToggle --role AXCheckBox --window settings >/dev/null
await_state .settings.recording.recordOnly true 5 && pass "record-only mode on" || fail "record-only mode is off"
open_meetings || fail "no $APP_NAME picker"
[ "$(ax_value "${LOC[@]}")" = "Record automatically" ] && pass "a new install records automatically" \
    || fail "the picker shows '$(ax_value "${LOC[@]}")'"
choose "Ask first" true true

step "the choice survives a quit and a new start"
quit_app_from_menu && pass "quit" || fail "the app did not quit"
launch_app && pass "started again" || fail "the app does not answer"
open_meetings || fail "no $APP_NAME picker after the new start"
[ "$(ax_value "${LOC[@]}")" = "Ask first" ] && pass "the picker shows 'Ask first'" \
    || fail "the picker shows '$(ax_value "${LOC[@]}")'"
state_matches "$D | .watchTeams and (.askBeforeRecordingApps | index(\"$APP_NAME\") != null)" \
    && pass "/state agrees" || fail "/state: $(state | jq -c "$D")"

step "Ask first: a call, answered with no"
start_watching
new_mark
begin_call
asks && pass "the app asks" || fail "no question about the call"
state_matches "$(notification_bodies "Record this call?") | last == \"A call is active in an app that goes by the name $APP_NAME.\"" \
    && pass "the notification names the app and that it is not known" || fail "notification: $(jstate "$(notification_bodies "Record this call?") | last")"
holds 12 "$APP_NAME" && pass "nothing recorded while the question is open" || fail "the app did not wait for the answer"
answer false && pass "answered: no" || fail "no question took the answer"
await_state .pendingConsentApp null 5
holds 15 null && pass "nothing recorded, and not asked again about this call" || fail "the no did not hold"
end_call

step "Ask first: the next call, answered with yes"
begin_call
asks && pass "the next call asks again" || fail "no question about the next call"
nothing_recorded && pass "nothing recorded so far" || fail "recorded: $(staged) $(sidecars)"
answer true && pass "answered: yes" || fail "no question took the answer"
await_state .watchState recording 30 && pass "recording" || fail "the yes started no recording"
poll 10 "files in the staging folder" has_staged && pass "its files are in the staging folder" || fail "no files in the staging folder"
state_is .pendingConsentApp null && pass "no question open" || fail "still asking"
expect_one_recording
stop_watching

step "Record automatically"
choose "Record automatically" true false
new_mark
start_watching
begin_call
asks && pass "the app asks, since the process is not signed by Microsoft" || fail "no question about the call"
nothing_recorded && pass "nothing recorded so far" || fail "recorded: $(staged) $(sidecars)"
answer true && pass "answered: yes" || fail "no question took the answer"
await_state .watchState recording 30 && pass "recording" || fail "the yes started no recording"
expect_one_recording
stop_watching

step "Off"
choose Off false false
new_mark
start_watching
begin_call
holds 25 null && pass "no question and no recording" || fail "Off did not keep the app out"
stop_watching

step "Ask first: the same call, and nobody answers"
choose "Ask first" true true
start_watching
asks && pass "the app asks about the call it left alone" || fail "no question about the call"
RECORDED=false
closed() { nothing_recorded || RECORDED=true; state_is .pendingConsentApp null; }
asked_again() { nothing_recorded || RECORDED=true; state_is .pendingConsentApp "$APP_NAME"; }
opened=$SECONDS
POLL_INTERVAL=1 poll 330 "the question to close" closed && [ $((SECONDS - opened)) -ge 280 ] \
    && pass "the question closed after $((SECONDS - opened)) s" \
    || fail "the question did not stay open for its five minutes ($((SECONDS - opened)) s)"
POLL_INTERVAL=1 poll 90 "the question to come back" asked_again \
    && pass "asked again while the call goes on" || fail "not asked again"
end_call
POLL_INTERVAL=1 poll 45 "the question to be withdrawn" closed \
    && pass "withdrawn when the call ended" || fail "the question outlived its call"
holds 10 null && ! $RECORDED && pass "nothing recorded" || fail "recorded without an answer: $(staged) $(sidecars)"
stop_watching

summary
