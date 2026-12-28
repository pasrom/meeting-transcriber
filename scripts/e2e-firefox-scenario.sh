#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app: a call in a real Firefox,
# from the question before recording to the end of the recording. Firefox
# raises no WebRTC power assertion, so it is detected by the microphone it
# holds (docs/architecture/detection.md, Firefox browser meetings), which is
# why the page opens the real input device: getUserMedia on BlackHole 2ch, no
# fake media stream. Its far end is a 440 Hz tone over a loopback WebRTC
# connection (scripts/fixtures/browser-call.html).
#
# Made for a throwaway VM (scripts/vm/run-gui-e2e.sh --lane firefox), which
# installs the pinned Firefox and grants it the microphone in macOS. The
# page's own permission comes from a preference in a fresh profile.
#
# Steps, all in one Firefox with one tab open throughout:
#   no call    Firefox open, then the page playing the tone without a
#              microphone: no question
#   call 1     the question parks and nothing is recorded; after a yes the app
#              track carries the tone; muted with track.enabled = false it
#              keeps recording and no wait for the end begins; left with the
#              tab open it ends after the minute a browser meeting is waited
#              for, not before
#   call 2     the page releases the microphone while muted. Reported, not
#              judged: what the app does then follows from the detection rule
#   call 3     joined with "Detect meetings in browsers" off: no question;
#              switched on during the same call: the question, which is the
#              counter-test for the silence before it. Answered with "Don't
#              Record": no recording and no second question, also not for a
#              call joined anew within the pause
#
# Each call prints which processes hold the audio input and output
# (scripts/audio-processes.swift) and Firefox's power assertions.
#
# Usage: bash scripts/e2e-firefox-scenario.sh [--app PATH] [--firefox PATH]
#            [--bundle-id ID]
#   --app      the installed dev app, relaunched once for its settings;
#   APP_PATH in the environment does the same
#   --firefox  default ~/Applications/Firefox.app
#
# Exit: 0 all checks passed, 1 a check failed, 2 usage, 3 the host lacks the
# Accessibility grant.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
APP_PATH="${APP_PATH:-}" FIREFOX="$HOME/Applications/Firefox.app"
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP_PATH="$2"; shift ;;
        --firefox) FIREFOX="$2"; shift ;;
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done
[ -d "$APP_PATH" ] || { echo "--app PATH or APP_PATH (the installed dev app) is required" >&2; exit 2; }
[ -d "$FIREFOX" ] || { echo "no Firefox at $FIREFOX" >&2; exit 2; }

# A recording is written to STAGING; record-only then puts its tracks and
# sidecar under the output folder.
STAGING="$HOME/Library/Application Support/MeetingTranscriber/recordings"
# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"
AP="$(swift_tool "$ROOT/scripts/audio-processes.swift")" || { echo "audio-processes.swift did not build"; exit 1; }
WORK="$(mktemp -d)"
SERVER_PID="" FIREFOX_PID=""
# Long enough for the polls to notice a microphone let go of; shorter than the
# minute a browser meeting is waited for, so call 2 goes on without a question.
MUTE_SECONDS=25
# Several detection rounds (a poll every 3 s, two in a row to count).
QUIET_SECONDS=25

restore() {
    [ -z "$FIREFOX_PID" ] || kill "$FIREFOX_PID" 2>/dev/null || true
    [ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null || true
    rpc_json POST /v1/watch '{"action":"stop"}' >/dev/null 2>&1 || true
    defaults delete "$BUNDLE_ID" recordOnly >/dev/null 2>&1 || true
    defaults delete "$BUNDLE_ID" watchBrowserMeetings >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap restore EXIT
# From here a failed call is a failed check, not the end of the run.
set +e

# ---- the page --------------------------------------------------------------

page_reported() { [ "$(curl -s -m 5 "$URL/status" | jq -r '.n // -1')" = "$1" ]; }
# page COMMAND: gives the page a command and waits until it carried it out.
page() {
    local n error
    n="$(curl -s -m 5 -X POST "$URL/command/$1" | jq -r .n)"
    poll 30 "the page to $1" page_reported "$n" || { fail "page: $1 not carried out"; return 1; }
    error="$(curl -s -m 5 "$URL/status" | jq -r '.error // empty')"
    [ -z "$error" ] || { fail "page: $1: $error"; return 1; }
    echo "  page after $1: $(curl -s -m 5 "$URL/status")"
}

# ---- what macOS sees -------------------------------------------------------

# Prints the audio processes and Firefox's power assertions as evidence.
show_audio() {
    echo "  audio processes, $1:"
    "$AP" | sed 's/^/    /'
    echo "  Firefox's power assertions, $1:"
    pmset -g assertions | grep -i "(firefox)\|(plugin-container)" | sed 's/^ */    /' || echo "    none"
}
# The bundle IDs of Firefox's processes that run audio input, one per line.
# Whatever Firefox starts lives inside its bundle.
input_holders() { "$AP" | grep '^in=1 ' | grep -F "$FIREFOX/" | sed -E 's/.* pid=([0-9]+) bundle=([^ ]*) .*/\1 \2/'; }
holds_input() { [ -n "$(input_holders)" ]; }
holds_no_input() { local all; all="$("$AP")" && ! grep '^in=1 ' <<<"$all" | grep -qF "$FIREFOX/"; }

# ---- what the app does -----------------------------------------------------

# stays SECS PRED: the jq predicate holds on every read of /state for SECS
# seconds. A silent app is a failure, not a pass.
stays() {
    local deadline=$((SECONDS + $1))
    while [ $SECONDS -lt $deadline ]; do
        state_matches "$2" || { echo "  no longer: $2 ($(jstate '{watchState, pendingConsentApp}' | tr -d '\n '))"; return 1; }
        sleep 0.5
    done
}
NOT_ASKED='.watchState == "watching" and .pendingConsentApp == null'
# not_asked MARK WHAT: QUIET_SECONDS without a question.
not_asked() {
    stays "$QUIET_SECONDS" "$NOT_ASKED" && log_lacks "asking for consent" "$1" \
        && pass "$2: no question in ${QUIET_SECONDS}s" || fail "$2: the app asked, or did not answer"
}
asked() {
    await_state .pendingConsentApp Firefox 30 && pass "$1: the question is parked for Firefox" || fail "$1: no question"
}
RECORDINGS=0
answer_yes() {
    RECORDINGS=$((RECORDINGS + 1))
    [ "$(rpc_json POST /action/confirmBrowserConsent '{"granted":true}' | jq -r .resolved)" = true ] \
        && pass "answered yes" || fail "no question took the answer"
    await_state .watchState recording 20 && pass "recording" || fail "no recording after the yes"
}
new_files() { find "$STAGING" "$FINISHED" -name '*.wav' -newer "$MARK_FILE" 2>/dev/null; }
sidecars() { find "$FINISHED" -name '*_meta.json' -newer "$WORK/start" 2>/dev/null; }
# Every recording answered with a yes so far has arrived in the output folder.
all_finished() { [ "$(sidecars | wc -l)" -eq "$RECORDINGS" ]; }
# set_browser_switch 0|1: through the switch in Settings > Meetings.
set_browser_switch() {
    local want=false
    [ "$1" = 1 ] && want=true
    open_settings || fail "Settings window did not open"
    gd select-row --id settings-tab-meetings --window settings >/dev/null
    gd wait-element --id watchBrowserToggle --window settings --timeout 5 >/dev/null
    state_is .settings.detection.watchBrowserMeetings "$want" || gd press --id watchBrowserToggle --window settings >/dev/null
    await_state .settings.detection.watchBrowserMeetings "$want" 5 \
        && pass "\"Detect meetings in browsers\" is $want" || fail "\"Detect meetings in browsers\" is not $want"
    rpc POST /action/closeSettings >/dev/null
}

# ---- setup -----------------------------------------------------------------

preflight
step "setup: record-only, watching, browser meetings on"
quit_app_from_menu && pass "quit from the menu" || fail "the app did not quit"
# The tracks are what this scenario reads; no speech model has to load.
defaults write "$BUNDLE_ID" recordOnly -bool true
launch_app && await_state .settings.recording.recordOnly true 10 && pass "relaunched, record-only" \
    || fail "the relaunched app is not record-only"
set_browser_switch 1
rpc_json POST /v1/watch '{"action":"start"}' >/dev/null
await_state .watchState watching 20 && pass "watching" || fail "watching did not start"
FINISHED="$(jstate .settings.output.directory)/recordings"
MARK_FILE="$WORK/mark"
touch "$WORK/start" "$MARK_FILE" "$WORK/server.log"

python3 "$ROOT/scripts/fixtures/browser-call-server.py" >"$WORK/server.log" 2>&1 &
SERVER_PID=$!
poll 10 "the page's server" grep -q '^port ' "$WORK/server.log" || { cat "$WORK/server.log"; exit 1; }
URL="http://127.0.0.1:$(sed -n 's/^port //p' "$WORK/server.log")"

# The microphone permission of the page (macOS's own is the VM's business),
# sound without a click, no first-run pages. Not media.navigator.streams.fake:
# a fake stream opens no device. The loopback connection gets the VM's plain
# addresses instead of mDNS names, which nothing there would resolve.
PROFILE="$WORK/profile"
mkdir "$PROFILE"
cat >"$PROFILE/user.js" <<'EOF'
user_pref("media.navigator.permission.disabled", true);
user_pref("media.autoplay.default", 0);
user_pref("media.autoplay.blocking_policy", 0);
user_pref("media.peerconnection.ice.obfuscate_host_addresses", false);
user_pref("media.peerconnection.ice.loopback", true);
user_pref("browser.aboutwelcome.enabled", false);
user_pref("browser.preonboarding.enabled", false);
user_pref("browser.shell.checkDefaultBrowser", false);
user_pref("datareporting.policy.dataSubmissionEnabled", false);
user_pref("toolkit.telemetry.reportingpolicy.firstRun", false);
EOF

step "Firefox open, no call"
LOG="$(log_mark)"
open -n "$FIREFOX" --args -no-remote -profile "$PROFILE" "$URL/"
poll 60 "the page to load in Firefox" page_reported 0 && pass "Firefox has the page open" \
    || { fail "Firefox did not load the page"; summary; }
FIREFOX_PID="$(pgrep -f "^$FIREFOX/Contents/MacOS/firefox .*-profile $PROFILE" | head -1)"
echo "  Firefox $(defaults read "$FIREFOX/Contents/Info.plist" CFBundleShortVersionString), main process ${FIREFOX_PID:-not found}"
[ -n "$FIREFOX_PID" ] || fail "Firefox's main process was not found"
not_asked "$LOG" "Firefox open"

step "the page plays, without a microphone"
LOG="$(log_mark)"
page listen
show_audio "playing only"
not_asked "$LOG" "playing only"
page leave

# ---- call 1 ----------------------------------------------------------------

step "call 1: the question"
LOG="$(log_mark)"
page join
asked "call 1"
show_audio "in the call"
HOLDERS="$(input_holders)"
echo "  Firefox processes that hold the input (pid bundle): ${HOLDERS:-none}"
[ "$HOLDERS" = "$FIREFOX_PID org.mozilla.firefox" ] && pass "the main process holds the input, no other of Firefox's" \
    || fail "the input is not held by the main process $FIREFOX_PID alone"
stays 10 '.watchState == "watching" and .pendingConsentApp == "Firefox"' && [ -z "$(new_files)" ] \
    && pass "10 s unanswered: nothing recorded" || fail "recorded without an answer: $(new_files)"

step "call 1: yes"
answer_yes
RECORDING_SINCE=$SECONDS
log_lines "$LOG" | grep -F "App audio tap: " | sed 's/^/  /'
log_has "firefox($FIREFOX_PID)" "$LOG" && pass "the tap holds Firefox's main process" || fail "the tap does not name firefox($FIREFOX_PID)"
stays 10 '.watchState == "recording"' || fail "the recording ended by itself"
# Also the control for every "nothing recorded": the same search finds a file.
[ -n "$(new_files)" ] && pass "tracks are being written" || fail "no track found while recording"

step "call 1: muted for ${MUTE_SECONDS}s with track.enabled = false"
LOG="$(log_mark)"
page mute
stays "$MUTE_SECONDS" '.watchState == "recording"' && log_lacks "grace period" "$LOG" \
    && pass "still recording, no grace period started" || fail "muting ended the recording or started the grace period"
show_audio "muted"
holds_input && pass "Firefox still holds the input" || fail "Firefox released the input while muted"
page unmute

step "call 1: left, the tab stays open"
LOG="$(log_mark)"
TONE_SECONDS=$((SECONDS - RECORDING_SINCE))
page leave
LEFT=$SECONDS
poll 10 "Firefox to release the input" holds_no_input && pass "Firefox released the input" || fail "Firefox still holds the input"
await_pred '.watchState != "recording"' 100 && pass "the recording ended $((SECONDS - LEFT))s after leaving" \
    || fail "still recording 100s after leaving"
[ $((SECONDS - LEFT)) -ge 58 ] && pass "not before the minute a browser meeting is waited for" || fail "ended within the minute"
log_lines "$LOG" | grep -iE "grace period|ending recording" | sed 's/^/  /'
kill -0 "$FIREFOX_PID" 2>/dev/null && page_reported "$(curl -s "$URL/command" | jq -r .n)" \
    && pass "Firefox and the page are still open" || fail "Firefox is gone"

step "call 1: the app track"
if poll 30 "the recording's sidecar" all_finished; then
    SIDECAR="$(sidecars)"
    echo "  sidecar: $(jq -c '{title, appName, trigger}' "$SIDECAR")"
    RUNS="$(python3 "$ROOT/scripts/lib/tone_track.py" "${SIDECAR%_meta.json}_app.wav" --freqs 440)"
    printf '%s\n' "$RUNS" | sed 's/^/  /'
    TONED="$(awk '$3 == "tone:440" { s += $2 - $1 } END { printf "%d", s }' <<<"$RUNS")"
    # The far end sounds for the whole call; a tenth is left for its start.
    [ "$TONED" -ge $((TONE_SECONDS * 9 / 10)) ] && pass "the tone for ${TONED}s of the ${TONE_SECONDS}s in the call" \
        || fail "the tone for ${TONED}s of the ${TONE_SECONDS}s in the call"
    echo "  microphone track (BlackHole, nothing plays into it):"
    python3 "$ROOT/scripts/lib/tone_track.py" "${SIDECAR%_meta.json}_mic.wav" --freqs 440 | sed 's/^/  /'
else
    fail "no sidecar; files: $(new_files)"
fi

# ---- call 2 ----------------------------------------------------------------

step "call 2: the page releases the microphone while muted (reported only)"
page join
asked "call 2"
answer_yes
LOG="$(log_mark)"
page stop-mic
STOPPED=$SECONDS
sleep 3
show_audio "microphone released"
if await_pred '.watchState != "recording"' "$MUTE_SECONDS"; then
    echo "  OBSERVED the recording ended $((SECONDS - STOPPED))s after the page released the microphone"
else
    echo "  OBSERVED still recording ${MUTE_SECONDS}s after the page released the microphone"
fi
log_lines "$LOG" | grep -iE "grace period|ending recording" | sed 's/^/  /'
LOG="$(log_mark)"
page start-mic
if await_state .pendingConsentApp Firefox 20; then
    echo "  OBSERVED the app asks again once the page takes the microphone back"
    rpc_json POST /action/confirmBrowserConsent '{"granted":true}' >/dev/null
    RECORDINGS=$((RECORDINGS + 1))
    await_state .watchState recording 20
fi
page leave
await_pred "$NOT_ASKED" 100 && pass "back to watching" || fail "not back to watching"

# ---- call 3 ----------------------------------------------------------------

step "call 3: \"Detect meetings in browsers\" off"
set_browser_switch 0
# Nothing of the calls before may still arrive after the mark.
poll 30 "the recordings of call 2" all_finished || fail "$RECORDINGS recordings expected, found: $(sidecars)"
touch "$MARK_FILE"
LOG="$(log_mark)"
page join
holds_input && pass "Firefox holds the input" || fail "Firefox does not hold the input, so the silence proves nothing"
not_asked "$LOG" "switch off"

step "call 3: switched on during the call"
set_browser_switch 1
asked "switch on"

step "call 3: \"Don't Record\""
LOG="$(log_mark)"
gd pick --title "Don't Record" >/dev/null || echo "  menu: $(gd menu | tr '\n' ';')"
await_pred "$NOT_ASKED" 10 && pass "declined from the menu" || fail "the question is still parked"
await_log "Consent for Firefox resolved: declined" "$LOG" 10 && pass "logged as declined" || fail "no decline in the log"
LOG="$(log_mark)"
holds_input || fail "Firefox released the input, so the silence proves nothing"
not_asked "$LOG" "after the no, same call"
page leave
poll 10 "Firefox to release the input" holds_no_input
# Two detection rounds without the microphone, so the next call is a new one.
sleep 8
page join
holds_input || fail "Firefox does not hold the input, so the silence proves nothing"
not_asked "$LOG" "after the no, joined anew"
[ -z "$(new_files)" ] && pass "nothing was recorded" || fail "recorded: $(new_files)"
page leave

summary
