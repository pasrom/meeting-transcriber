#!/usr/bin/env bash
# Shared by the unattended scenarios that drive the RUNNING dev app
# (scripts/e2e-*-scenario.sh, run by scripts/vm/run-gui-e2e.sh): the
# out-of-process driver, the debug RPC client, the app's own log, quitting
# and relaunching the app, the step report and the polls every step waits
# through.
#
# Source this, don't execute it. Expects ROOT (the checkout) to be set; gd
# reads BUNDLE_ID and the app helpers APP_PATH at call time.

TOKEN_FILE="$HOME/Library/Application Support/MeetingTranscriber/.rpc-token"
BASE="http://127.0.0.1:9876"
CACHE="${TMPDIR:-/tmp}/meetingtranscriber-gui-drive"

# Compiled once per source change: `swift script.swift` pays a few seconds of
# startup per call, and a scenario makes dozens of calls. No -O: the driver
# waits on AX round trips, and in a fresh VM the compile itself is the cost.
mkdir -p "$CACHE"
# swift_tool SRC: the path of SRC's binary in the cache, compiled if missing.
# Keyed on the source, so another checkout's build is never picked up.
swift_tool() {
    local bin
    bin="$CACHE/$(basename "$1" .swift)-$(shasum -a 256 "$1" | cut -c1-16)"
    [ -x "$bin" ] || { swiftc -o "$bin.$$" "$1" && mv -f "$bin.$$" "$bin"; } || return 1
    echo "$bin"
}
G="$(swift_tool "$ROOT/scripts/gui-drive.swift")"
gd() { "$G" "$@" --bundle-id "$BUNDLE_ID"; }

FAILS=0
# Whole seconds since the scenario started, per step: the guest's /bin/bash is
# 3.2, without a sub-second clock.
step() { printf '\n== %s [+%ss]\n' "$*" "$SECONDS"; }
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; FAILS=$((FAILS + 1)); }

# curl with the app's bearer token. Re-read per call: the app writes a new one at
# every server start. The header comes from a pipe, so the token is not in
# curl's arguments, which the process list shows.
rpc_curl() { curl -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$TOKEN_FILE" 2>/dev/null)") "$@"; }
rpc() {
    local method="$1" path="$2"
    rpc_curl -s -m 10 -X "$method" "$BASE$path"
}
# rpc_json METHOD PATH BODY: the same with a JSON body (the /v1 control routes).
rpc_json() {
    rpc_curl -s -m 30 -X "$1" \
        -H "Content-Type: application/json" -d "$3" "$BASE$2"
}
# rpc_json_status METHOD PATH BODY OUT: the same, the response body into OUT
# and the HTTP status printed, for a check on a refusal's code.
rpc_json_status() {
    rpc_curl -s -m 30 -o "$4" -w '%{http_code}' -X "$1" \
        -H "Content-Type: application/json" -d "$3" "$BASE$2"
}
state() { rpc GET /state; }
jstate() { state | jq -r "$1"; }

# Every wait on the app's state is a poll with a timeout, never a fixed sleep:
# poll TIMEOUT WHAT CMD... runs CMD every POLL_INTERVAL seconds until it
# succeeds; on timeout it prints what it waited for and returns 1. `sleep` here
# is only the poll period, which bounds how late a met condition is seen.
POLL_INTERVAL=0.1
poll() {
    local timeout="$1" what="$2"; shift 2
    local deadline=$((SECONDS + timeout))
    while :; do
        "$@" && return 0
        [ $SECONDS -lt $deadline ] || break
        sleep "$POLL_INTERVAL"
    done
    echo "  timed out after ${timeout}s waiting for $what"
    return 1
}

# Fails when /state does not answer, so an expected empty value is never
# read from a silent app.
state_is() {
    local s got
    s="$(state)" && [ -n "$s" ] || return 1
    got="$(jq -r "$1" <<<"$s" 2>/dev/null)" || return 1
    [ "$got" = "$2" ]
}
state_matches() { state | jq -e "$1" >/dev/null 2>&1; }

# Polls a jq expression on /state until it prints the expected value.
await_state() {
    local expr="$1" want="$2" timeout="${3:-10}"
    poll "$timeout" "/state $expr = '$want'" state_is "$expr" "$want" \
        || { echo "  /state $expr is '$(jstate "$expr" 2>/dev/null)'"; return 1; }
}

# Polls until the jq predicate holds on /state (jq -e: true and not null).
await_pred() {
    local pred="$1" timeout="${2:-10}"
    poll "$timeout" "/state to satisfy: $pred" state_matches "$pred"
}

rpc_healthy() { [ "$(rpc GET /healthz)" = "ok" ]; }

# Opens the menu of the picker LOC locates (an array of locator arguments the
# scenario sets) and waits for ITEM in it. A press that lands while the tab is
# still being laid out can open nothing (seen once on the pane of the notes
# settings), so the press is repeated, up to three times, until the item is there.
open_menu_for() {
    local item="$1" try
    for try in 1 2 3; do
        gd press "${LOC[@]}" >/dev/null
        gd wait-element --title "$item" --role AXMenuItem --window settings --timeout 3 >/dev/null && return 0
        echo "  no menu item '$item' after press $try"
    done
    return 1
}
# choose_in_menu ITEM: picks ITEM in that menu and waits until the picker shows it.
choose_in_menu() {
    open_menu_for "$1" && gd press --title "$1" --role AXMenuItem --window settings >/dev/null \
        && gd wait-value "${LOC[@]}" --value "$1" --timeout 5 >/dev/null
}

# A mark is now twice: whole epoch seconds, so a read asks the route for no
# more than the seconds since the mark (it walks the store for all of them),
# and the time as GET /log dates its entries (UTC, milliseconds), so a step
# compares with them as text and reads only what it caused.
log_mark() {
    python3 -c 'import datetime as d, time; t = time.time(); print("%d %s" % (t, d.datetime.fromtimestamp(t, d.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"))'
}
# The app's own diagnostic-log lines (GET /log) since MARK, one
# "category: message" per line. The route reads the current process only, so
# a relaunch starts it empty. Fails when the route does not answer with
# entries, so an absence or a count is never read from a silent app, and when
# it cut the oldest entries (truncated), since those may hold the line.
log_lines() {
    local body
    body="$(rpc GET "/log?since=$(($(date +%s) - ${1%% *} + 5))&limit=5000")"
    jq -e '.entries and (.truncated != true)' >/dev/null 2>&1 <<<"$body" || return 1
    jq -r --arg mark "${1#* }" '.entries[] | select(.date >= $mark) | "\(.category): \(.message)"' <<<"$body"
}
# Not `log_lines | grep -q`: under pipefail, grep quitting at the first match
# can fail the pipeline through jq's SIGPIPE.
log_has() { local lines; lines="$(log_lines "$2")" && grep -qF -- "$1" <<<"$lines"; }
# The route answered and no line since MARK contains TEXT.
log_lacks() { local lines; lines="$(log_lines "$2")" && ! grep -qF -- "$1" <<<"$lines"; }
# How many lines since MARK contain TEXT, or "unanswered".
log_count() {
    local lines
    lines="$(log_lines "$2")" || { echo unanswered; return; }
    grep -cF -- "$1" <<<"$lines" || true
}
# Polls until a line since MARK contains TEXT. Every read walks the app's log
# store, so it polls at half a second, not at POLL_INTERVAL.
await_log() {
    POLL_INTERVAL=0.5 poll "${3:-15}" "a log line containing '$1'" log_has "$1" "$2"
}

# The running instances of the dev app, by the executable inside APP_PATH.
# A trailing slash on APP_PATH would put "//" in the pattern and match nothing.
app_pids() { pgrep -f "${APP_PATH%/}/Contents/MacOS/" || true; }
app_gone() { [ -z "$(app_pids)" ]; }
# Starts APP_PATH with the debug RPC server, the way scripts/vm/run-gui-e2e.sh
# does, and waits until it answers.
launch_app() {
    open -n "$APP_PATH" --env MEETINGTRANSCRIBER_DEBUG_RPC=1
    poll 60 "the relaunched app's RPC /healthz" rpc_healthy
}
# A clean AppKit quit, the menu's own Quit item, and the wait until the
# process is gone (a quit waits for a recording to be stopped and enqueued).
quit_app_from_menu() {
    gd menubar >/dev/null && gd pick --title Quit >/dev/null || return 1
    poll 60 "the app to quit" app_gone
}
# A float clock for durations; bash 3.2 counts whole seconds only.
now() { python3 -c 'import time; print("%.3f" % time.time())'; }
# elapsed FROM [TO]: seconds from one now() reading to another, or to now.
elapsed() { awk -v a="$1" -v b="${2:-$(now)}" 'BEGIN { printf "%.2f\n", b - a }'; }

# The notification bodies posted with TITLE since this launch, as a jq
# expression on /state, newest last.
notification_bodies() { printf '[.notifications[] | select(.title == "%s") | .body]' "$1"; }

# shellcheck disable=SC2034  # read by the scenarios
PIPELINE_IDLE='.pipeline.activeJobCount == 0 and .pipeline.waitingJobCount == 0 and .pipeline.pendingNamingJobCount == 0'
# Skips speaker naming when a job waits for it (/action/skipNaming), so a
# scenario drives the jobs it causes to their end unattended.
skip_pending_naming() {
    if state_matches '.pipeline.pendingNamingJobCount > 0'; then rpc POST /action/skipNaming >/dev/null; fi
}

# A microphone track is 16 kHz mono 16-bit (MicCaptureHandler converts to
# 16 kHz mono): 32000 bytes a second after the 4 KB header AVAudioFile writes
# (DualSourceRecorder.emptyTrackBytes).
TRACK_HEADER_BYTES=4096 TRACK_BYTES_PER_SECOND=32000
# start_mic_recording MARK: starts a microphone recording and waits for its
# _mic.wav in $RECORDINGS (newer than the file MARK, which it creates). Sets
# T_START, MIC and STEM; the caller waits for what the track has to hold.
# shellcheck disable=SC2034  # T_START and STEM are read by the scenarios
start_mic_recording() {
    STEM="" MIC=""
    touch "$1"
    T_START="$(now)"
    rpc_json POST /v1/record '{"action":"start"}' >/dev/null
    await_state .isManualRecording true 15 || { fail "no recording started"; return 1; }
    poll 10 "the recording's _mic.wav" new_mic_track "$1" || { fail "no _mic.wav appeared in staging"; return 1; }
    STEM="$(basename "${MIC%_mic.wav}")"
}
new_mic_track() { MIC="$(find "$RECORDINGS" -maxdepth 1 -name '*_mic.wav' -newer "$1" | head -1)"; [ -n "$MIC" ]; }
# track_holds SECS: the track at MIC holds SECS seconds of audio.
track_holds() { [ "$(stat -f %z "$MIC")" -ge $((TRACK_HEADER_BYTES + TRACK_BYTES_PER_SECOND * $1)) ]; }

# wav_head SRC DST SECS: the first SECS seconds of the WAV SRC, as DST.
wav_head() {
    python3 -c '
import sys, wave
with wave.open(sys.argv[1], "rb") as r:
    p = r.getparams(); f = r.readframes(int(p.framerate * float(sys.argv[3])))
with wave.open(sys.argv[2], "wb") as w:
    w.setparams(p); w.writeframes(f)
' "$1" "$2" "$3"
}

# The guest's output into BlackHole 2ch, whose input is the microphone the app
# records, so what a scenario plays is what the microphone hears.
# restore_output, from the scenario's EXIT trap, puts the device back.
SWITCH=/opt/homebrew/bin/SwitchAudioSource
OUTPUT0=""
route_output_to_blackhole() {
    OUTPUT0="$("$SWITCH" -t output -c)"
    "$SWITCH" -t output -s "BlackHole 2ch" >/dev/null
}
restore_output() { [ -z "$OUTPUT0" ] || "$SWITCH" -t output -s "$OUTPUT0" >/dev/null 2>&1 || true; }

ax_value() { gd value "$@" | sed -n 's/^value=//p'; }

# shellcheck disable=SC2034  # read by the scenarios
SETTINGS_VISIBLE='[.windows[] | select(.id=="settings") | .isVisible] | first // false'
# Opens Settings from the menu bar extra's menu and waits for its window.
open_settings() {
    gd pick --title 'Settings...' >/dev/null && gd wait-window settings --timeout 10 >/dev/null
}

# panel_go_to PATH: in the open panel on screen, Go to Folder to PATH and wait
# until Open is enabled. The one step that needs HID key events and the app
# frontmost: the panel takes Cmd-Shift-G only through the HID tap. Prints why
# and returns 1 when the sheet or Open does not come.
panel_go_to() {
    gd key --key g --mods cmd,shift --front --global >/dev/null
    gd wait-element --id PathTextField --window open-panel --timeout 5 >/dev/null \
        || { echo "  no Go to Folder sheet"; return 1; }
    gd set-value --id PathTextField --window open-panel --value "$1" >/dev/null
    gd wait-value --id PathTextField --window open-panel --value "$1" --timeout 5 >/dev/null
    # Return closes the sheet and selects the item, which enables Open.
    gd key --key return --front --global >/dev/null
    gd wait-element --id PathTextField --window open-panel --gone --timeout 5 >/dev/null
    gd wait-value --id OKButton --window open-panel --enabled true --timeout 5 >/dev/null \
        || { echo "  Open never enabled for $1"; return 1; }
}
# panel_choose PATH: panel_go_to, then Open, and the wait for the panel to close.
panel_choose() {
    panel_go_to "$1" || return 1
    gd press --id OKButton --window open-panel >/dev/null
    gd wait-window open-panel --gone --timeout 10 >/dev/null || { echo "  the panel stayed open"; return 1; }
}

# Exits 3 unless this process may use Accessibility, 1 unless the app answers
# and shows its menu bar extra.
preflight() {
    step "preflight"
    if ! "$G" trusted >/dev/null; then
        echo "HOST: this process is not trusted for Accessibility; grant the responsible app"
        echo "      (Privacy & Security > Device Control and Data Access on macOS 27)."
        exit 3
    fi
    poll 10 "RPC /healthz on $BASE" rpc_healthy || exit 1
    gd windows | grep '^statusItem=true' >/dev/null || { echo "no menu bar extra found for $BUNDLE_ID"; exit 1; }
    pass "Accessibility trusted, RPC healthy, status item present"
}

# Prints the result and exits 1 if any step failed.
summary() {
    step "summary"
    if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED"; exit 1; fi
}
