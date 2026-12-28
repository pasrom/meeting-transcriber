#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app with some permissions
# denied: asserts the degraded behaviour the code and the docs promise for each
# permission in --expect-denied, and the unaffected behaviour for the rest.
# Every expectation names its source; none is taken from what a run showed.
#
# Made for a throwaway VM whose TCC rows were written with the same list
# (scripts/vm/run-gui-e2e.sh --lane permissions --deny LIST). Run against a
# clone with a different list it is a counter-test and has to fail.
#
# It records nothing it does not stop and changes nothing it does not put
# back: settings it flips, the watch loop, the output device and the helper
# processes are restored by the EXIT trap. A microphone recording that starts
# (the permission allows it) is stopped and its job left to the pipeline.
#
# Usage: bash scripts/e2e-permission-scenario.sh --expect-denied LIST
#            [--meeting] [--consent] [--bundle-id ID]
#   LIST       comma-separated: microphone, screen-capture, audio-capture,
#              notifications; or none
#   --meeting  also run a simulated meeting (tools/meeting-simulator, built on
#              first use; the build needs network): detection, the meeting
#              title and what the app track hears. Routes the guest's output
#              into BlackHole for the run, so the microphone hears the meeting.
#   --consent  also turn on browser meetings and hold a WebRTC power
#              assertion: the consent prompt parks and is answered from the menu
#
# Exit: 0 all checks passed, 1 a check failed, 2 usage, 3 the host lacks the
# Accessibility grant.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
DENIED="" MEETING=false CONSENT=false
while [ $# -gt 0 ]; do
    case "$1" in
        --expect-denied) DENIED="$2"; shift ;;
        --meeting) MEETING=true ;;
        --consent) CONSENT=true ;;
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done
[ -n "$DENIED" ] || { echo "--expect-denied LIST is required (none for a fully granted clone)" >&2; exit 2; }
for s in ${DENIED//,/ }; do
    case "$s" in microphone | screen-capture | audio-capture | notifications | none) ;;
        *) echo "unknown service in --expect-denied: $s" >&2; exit 2 ;;
    esac
done
denied() { case ",$DENIED," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

FIXTURE="$ROOT/app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav"
RECORDINGS="$HOME/Library/Application Support/MeetingTranscriber/recordings"
# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"


# Audio files under the recordings folder newer than the marker.
new_audio() { find "$RECORDINGS" -newer "$MARK" \( -name '*.wav' -o -name '*.flac' -o -name '*.caf' \) 2>/dev/null; }
MARK="$(mktemp)"

preflight
echo "  expecting denied: $DENIED; meeting=$MEETING consent=$CONSENT"
SETTINGS0="$(jstate "$SETTINGS_VISIBLE")"
WATCH0="$(rpc GET /v1/watch | jq -r .watching)"
BROWSER0="" SIM_PID="" HOLDER_PID=""

restore() {
    [ -z "$SIM_PID" ] || kill "$SIM_PID" 2>/dev/null || true
    [ -z "$HOLDER_PID" ] || kill "$HOLDER_PID" 2>/dev/null || true
    if [ "$(jstate .isManualRecording 2>/dev/null)" = true ]; then
        rpc_json POST /v1/record '{"action":"stop"}' >/dev/null 2>&1 || true
    fi
    if [ "$(rpc GET /v1/watch 2>/dev/null | jq -r .watching 2>/dev/null)" != "$WATCH0" ]; then
        rpc_json POST /v1/watch "{\"action\":\"$([ "$WATCH0" = true ] && echo start || echo stop)\"}" >/dev/null 2>&1 || true
    fi
    if [ "$BROWSER0" = true ] || [ "$BROWSER0" = false ]; then
        # Step 7 closed Settings after turning the switch on.
        open_settings >/dev/null 2>&1 || true
        gd select-row --id settings-tab-meetings --window settings >/dev/null 2>&1 || true
        gd wait-element --id watchBrowserToggle --window settings --timeout 5 >/dev/null 2>&1 || true
        [ "$(jstate .settings.detection.watchBrowserMeetings 2>/dev/null)" = "$BROWSER0" ] \
            || gd press --id watchBrowserToggle --window settings >/dev/null 2>&1 || true
    fi
    restore_output
    if [ "$SETTINGS0" != "true" ]; then rpc POST /action/closeSettings >/dev/null 2>&1 || true; fi
    rm -f "$MARK"
}
trap restore EXIT
# As in e2e-gui-scenario.sh: from here a failed call is a failed check, not
# the end of the run.
set +e

# ---- 1. permission health ---------------------------------------------------
#
# PermissionHealthCheck.swift: Screen Recording is the TCC verdict alone
# (checkScreenRecording, 203-205), so a denied row reads "denied"; a denied
# microphone row is AVAuthorizationStatus.denied, which checkMicrophone maps to
# .denied without probing (247-264, 338-345). isHealthy is false exactly when
# one of them is denied (problems, 126-148; Accessibility stays granted here).
# Audio Recording ("audio-capture") has no preflight API and is not modelled
# at all (PermissionProblem.blocksRecording), so denying it changes none of these fields.
# Notifications are reported apart and kept out of isHealthy
# (RPCStateSnapshot.swift, PermissionHealth.notifications).

step "permission health on /state"
await_pred '.permissionHealth.microphone != "unknown"' 30 || true
HEALTH="$(jstate .permissionHealth)"
health_is() {
    local field="$1" want="$2" got
    got="$(jq -r ".$field" <<<"$HEALTH")"
    [ "$got" = "$want" ] && pass "permissionHealth.$field = $want" || fail "permissionHealth.$field = $got, expected $want"
}
health_is microphone "$(denied microphone && echo denied || echo healthy)"
health_is screenRecording "$(denied screen-capture && echo denied || echo healthy)"
health_is accessibility healthy
health_is isHealthy "$({ denied microphone || denied screen-capture; } && echo false || echo true)"
# Seeded allowed or denied per run (guest-seed-notifications.sh).
health_is notifications "$(denied notifications && echo denied || echo authorized)"

# ---- 2. the permission notification ------------------------------------------
#
# PermissionsController.handle posts one notification per new problem set, its
# body one PermissionProblem.description per line. HealthCheckResult picks the
# title: "Permission Problem" with a denied microphone, "Optional Permission
# Off" when only Screen Recording is missing. The ring buffer on /state records
# the decision whether or not macOS shows it.

PROBLEM_TITLE="$(denied microphone && echo "Permission Problem" || echo "Optional Permission Off")"
step "'$PROBLEM_TITLE' notification"
PROBLEM_BODIES="$(notification_bodies "$PROBLEM_TITLE") | join(\"\\n\")"
ANY_TITLE_BODIES='[.notifications[] | select(.title | test("^(Permission Problem|Optional Permission|No Microphone)")) | .body] | join("\n")'
for triple in "microphone:Microphone:Microphone permission denied" "screen-capture:Screen Recording:Screen Recording is off."; do
    IFS=: read -r service name text <<<"$triple"
    if denied "$service"; then
        await_pred "($PROBLEM_BODIES) | contains(\"$text\")" 10 \
            && pass "notified: $text" || fail "no '$PROBLEM_TITLE' naming $name"
    else
        state_matches "($ANY_TITLE_BODIES) | contains(\"$text\") | not" \
            && pass "no notification about $name" || fail "notified about $name, which is granted"
    fi
done

# ---- 3. /v1/record reports the microphone -------------------------------------
#
# AppState+RPC.swift recordStatusDTO (193-211): microphoneHealthy is
# recordingBlockers(for: .micOnly).isEmpty, so false for a denied microphone
# and unaffected by Screen Recording (docs/automation-api.md, RecordStatusDTO).

step "GET /v1/record microphoneHealthy"
WANT_MIC_OK="$(denied microphone && echo false || echo true)"
GOT="$(rpc GET /v1/record | jq -r .microphoneHealthy)"
[ "$GOT" = "$WANT_MIC_OK" ] && pass "microphoneHealthy = $GOT" || fail "microphoneHealthy = $GOT, expected $WANT_MIC_OK"

# ---- 4. Settings > General: the Microphone row --------------------------------
#
# PermissionsSection.swift: the row's detail reads "Granted" for an
# authorized microphone and "Denied", then "click to open Settings", for a
# denied one, followed by the help button whose popover opens the Microphone
# pane (PermissionRow.swift).
# Matched with a pattern so the dash between the two halves needs no spelling
# here; "Granted" is the Microphone row's alone (the other rows' details are
# fixed texts).

step "Settings > General shows the microphone's state"
# Read once, then matched: piped straight into grep -q under pipefail, a tree
# print past one pipe buffer dies of SIGPIPE when the match comes early.
settings_text() { local t; t="$(gd tree --window settings)" && grep -Eq "label=$1( value=|$)" <<<"$t"; }
open_settings || fail "Settings window did not open"
gd select-row --id settings-tab-general --window settings >/dev/null
gd wait-element --id permissionsRefreshButton --window settings --timeout 5 >/dev/null \
    || fail "the General tab did not show"
# The row as AX exposes it, for the log.
gd tree --window settings | grep -A4 'label=Microphone value=' | sed 's/^ */    /'
if denied microphone; then
    poll 5 "the denied Microphone row" settings_text 'Denied .{1,3} click to open Settings' \
        && pass "Microphone row: Denied, click to open Settings" || fail "no denied Microphone row"
    # Read once and checked for content: a failed tree read is no absence.
    tree="$(gd tree --window settings)"
    [ -n "$tree" ] && ! grep -Eq "label=Granted( value=|$)" <<<"$tree" \
        && pass "no row reads Granted" || fail "a row still reads Granted, or the tree did not read"
    # PermissionRow puts the help button, whose popover offers "Open System
    # Settings" for the Microphone pane, right after the detail text.
    gd tree --window settings | grep -A1 -E 'label=Denied .{1,3} click to open Settings' | tail -1 | grep -q 'role=AXButton' \
        && pass "the row carries its help button (Open System Settings)" || fail "no help button after the denied row"
else
    poll 5 "the granted Microphone row" settings_text Granted \
        && pass "Microphone row: Granted" || fail "Microphone row does not read Granted"
fi

# ---- 5. a manual microphone recording ------------------------------------------
#
# WatchLoop.startManualRecording (280-296) asks the health check before the
# recorder exists and throws RecorderError.permissionDenied with the blocking
# problems; a microphone-only source is blocked by the microphone alone
# (PermissionProblem.blocksRecording, PermissionHealthCheck.swift), not
# by Screen Recording. WatchingController (530-540) posts the error as an
# "Recording Not Started" notification, "Permission problem: <reason>" (RecorderError.swift).
# POST /v1/record answers the same refusal with 412 (docs/automation-api.md).

step "Record Microphone from the menu"
gd pick --title 'Record Microphone' >/dev/null
if denied microphone; then
    await_pred "$(notification_bodies "Recording Not Started") | any(contains(\"Permission problem: Microphone permission denied\"))" 10 \
        && pass "refused: 'Permission problem: Microphone permission denied'" || fail "no refusal notification"
    [ "$(jstate .isManualRecording)" = false ] && [ "$(jstate .watchState)" != recording ] \
        && pass "no recording running" || fail "a recording is running"
    [ -z "$(new_audio)" ] && pass "no audio file written" || fail "audio written: $(new_audio)"

    step "POST /v1/record start"
    BODY="$(mktemp)"
    CODE="$(rpc_json_status POST /v1/record '{"action":"start"}' "$BODY")"
    [ "$CODE" = 412 ] && [ "$(jq -r .microphoneHealthy "$BODY")" = false ] \
        && pass "412, microphoneHealthy false" || fail "HTTP $CODE: $(cat "$BODY")"
    rm -f "$BODY"
    [ -z "$(new_audio)" ] && pass "still no audio file" || fail "audio written: $(new_audio)"
else
    if await_state .isManualRecording true 15; then
        pass "a microphone recording started"
        rpc_json POST /v1/record '{"action":"stop"}' >/dev/null
        await_state .isManualRecording false 30 && pass "stopped" || fail "did not stop"
    else
        fail "no recording started; notifications: $(jstate "$(notification_bodies "Recording Not Started") | last")"
    fi
fi
rpc POST /action/closeSettings >/dev/null

# ---- 6. a simulated meeting ----------------------------------------------------
#
# Detection needs no Screen Recording: PowerAssertionDetector reads IOKit power
# assertions (CLAUDE.md, Critical Notes; detection.md), and the simulator's
# pattern is always watched (PowerAssertionDetector.swift 187). The grant only
# sharpens the title: without it the window title is unreadable and the
# detector falls back to "<app> Call" (the e2e-app.sh title-source lane). The
# auto-detected path starts the recorder with no permission check
# (PermissionHealthCheck.swift 86-88). WatchingController (580-586) posts
# "Meeting Detected" with body "Recording: <title>".
#
# The app tap needs Audio Recording or, as a fallback, Screen Recording; with
# neither it returns noErr and delivers zeros from its first buffer (CLAUDE.md,
# issue #524). ChannelFaultMonitor reports that as "digitalSilence" once a
# window of asymmetricSilenceWarningSeconds has passed, only while the
# microphone carries signal (recording.md, channel fault vs. channel quiet), and
# ChannelHealthController posts "Capture Channel Silent". Hence the output goes
# into BlackHole, the guest's microphone, for this part.

if $MEETING; then
    step "simulated meeting: detection and title"
    SIM="$ROOT/tools/meeting-simulator/.build/release/meeting-simulator"
    if [ ! -x "$SIM" ]; then
        (cd "$ROOT/tools/meeting-simulator" && swift build -c release >"${TMPDIR:-/tmp}/meeting-simulator-build.log" 2>&1) \
            || { tail -20 "${TMPDIR:-/tmp}/meeting-simulator-build.log"; fail "meeting-simulator did not build"; }
    fi
    route_output_to_blackhole
    rpc_json POST /v1/watch '{"action":"start"}' >/dev/null
    await_state .watchState watching 20 || fail "watching did not start"
    WINDOW="$(jstate .settings.recording.asymmetricSilenceWarningSeconds | cut -d. -f1)"
    "$SIM" "$FIXTURE" --loop --duration $((WINDOW + 90)) >"${TMPDIR:-/tmp}/meeting-simulator.log" 2>&1 &
    SIM_PID=$!
    if await_state .watchState recording 60; then
        pass "meeting detected and recording"
    else
        fail "no recording started"
    fi
    if denied screen-capture; then WANT_TITLE="Recording: MeetingSimulator Call"
    else WANT_TITLE="Recording: Simulator Meeting | MeetingSimulator"; fi
    await_pred "$(notification_bodies "Meeting Detected") | last == \"$WANT_TITLE\"" 10 \
        && pass "Meeting Detected: $WANT_TITLE" \
        || fail "Meeting Detected: '$(jstate "$(notification_bodies "Meeting Detected") | last")', expected '$WANT_TITLE'"

    step "simulated meeting: what the app track hears"
    await_pred '.channelHealth.micSecondsSinceLastEnergy != null' 20 \
        && pass "the microphone hears the meeting (output into BlackHole)" \
        || fail "the microphone heard nothing, so silence on the app track cannot be corroborated"
    if denied screen-capture && denied audio-capture; then
        if await_pred '.channelHealth.appFault == "digitalSilence"' $((WINDOW + 30)); then
            pass "appFault digitalSilence after the ${WINDOW}s window"
        else
            fail "appFault '$(jstate .channelHealth.appFault)' after $((WINDOW + 30))s, expected digitalSilence"
        fi
        state_matches '.channelHealth.appSecondsSinceLastBuffer != null and .channelHealth.appSecondsSinceLastEnergy == null' \
            && pass "app buffers arrive and never carried signal" \
            || fail "app channel: $(jstate '.channelHealth | {appSecondsSinceLastBuffer, appSecondsSinceLastEnergy}' | tr -d '\n ')"
        await_pred "$(notification_bodies "Capture Channel Silent") | length > 0" 10 \
            && pass "'Capture Channel Silent' posted" || fail "no 'Capture Channel Silent' notification"
    else
        await_pred '.channelHealth.appSecondsSinceLastEnergy != null' 20 \
            && pass "the app track carries signal" || fail "the app track never carried signal"
    fi
    kill "$SIM_PID" 2>/dev/null; SIM_PID=""
    rpc_json POST /v1/watch '{"action":"stop"}' >/dev/null
fi

# ---- 7. the browser-meeting consent prompt ---------------------------------------
#
# detection.md (browser meetings, and the consent prompt's dependency on
# notifications): any process holding a power assertion named "WebRTC has
# active PeerConnections" is a browser meeting once browser meetings is on;
# it asks before recording, parks the question in /state.pendingConsentApp,
# mirrors it as menu items ("Record This Meeting" / "Don't Record", MenuBarView)
# and shows the userAction badge. NotificationManager.askToRecord (283-306)
# parks it whatever the notification permission, so with notifications denied
# the prompt is never seen but stays answerable from the menu. Settings >
# Meetings warns "Browser meetings cannot be recorded." for denied
# notifications (BrowserConsentReadiness.swift, evaluate and headline).

if $CONSENT; then
    step "browser meetings on: the notification warning"
    open_settings || fail "Settings window did not open"
    gd select-row --id settings-tab-meetings --window settings >/dev/null
    gd wait-element --id watchBrowserToggle --window settings --timeout 5 >/dev/null
    # The setting itself, not the control: a failed AX read would leave the
    # starting value empty, and the switch pressed but never put back.
    BROWSER0="$(jstate .settings.detection.watchBrowserMeetings)"
    [ "$BROWSER0" = true ] || [ "$BROWSER0" = false ] || fail "/state did not report watchBrowserMeetings"
    [ "$BROWSER0" = false ] && gd press --id watchBrowserToggle --window settings >/dev/null
    gd wait-value --id watchBrowserToggle --window settings --value 1 --timeout 5 >/dev/null \
        && pass "browser meetings on" || fail "browser meetings did not turn on"
    HEADLINE="Browser meetings cannot be recorded."
    if denied notifications; then
        gd wait-element --title "$HEADLINE" --window settings --timeout 5 >/dev/null \
            && pass "warning: $HEADLINE" || fail "no '$HEADLINE' warning"
    else
        gd wait-element --title "$HEADLINE" --window settings --timeout 3 >/dev/null 2>&1 \
            && fail "'$HEADLINE' shown with notifications allowed" || pass "no '$HEADLINE' warning"
    fi
    rpc POST /action/closeSettings >/dev/null

    step "a browser meeting: the prompt parks and is answered from the menu"
    rpc_json POST /v1/watch '{"action":"start"}' >/dev/null
    await_state .watchState watching 20 || fail "watching did not start"
    # Only files from here on count; step 5 may have recorded on purpose.
    touch "$MARK"
    # IOPMAssertionCreateWithName through ctypes: the assertion name is the
    # whole signal (detection.md), so any process will do.
    /usr/bin/python3 -c '
import ctypes, sys, time
cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
iokit = ctypes.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")
cf.CFStringCreateWithCString.restype = ctypes.c_void_p
cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
iokit.IOPMAssertionCreateWithName.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
cfs = lambda text: cf.CFStringCreateWithCString(None, text.encode(), 0x08000100)
aid = ctypes.c_uint32(0)
rc = iokit.IOPMAssertionCreateWithName(cfs("NoIdleSleepAssertion"), 255, cfs("WebRTC has active PeerConnections"), ctypes.byref(aid))
print("assertion rc=%d id=%d" % (rc, aid.value), flush=True)
time.sleep(float(sys.argv[1]))
' 180 >"${TMPDIR:-/tmp}/webrtc-assertion.log" 2>&1 &
    HOLDER_PID=$!
    if await_pred '.pendingConsentApp != null' 45; then
        pass "consent prompt parked for '$(jstate .pendingConsentApp)'"
    else
        fail "no consent prompt parked ($(cat "${TMPDIR:-/tmp}/webrtc-assertion.log"))"
    fi
    await_state .badge userAction 10 && pass "badge userAction" || fail "badge is not userAction"
    rpc_healthy && pass "the app answers while the prompt is open" || fail "RPC does not answer"
    [ "$(jstate .watchState)" = watching ] && pass "nothing recorded without an answer" || fail "watchState $(jstate .watchState)"
    # By its title: MenuBarView labels the item "Don't Record".
    PICKED="$(gd pick --title "Don't Record" 2>&1)" || echo "  pick: $PICKED; menu: $(gd menu | tr '\n' ';')"
    await_pred '.pendingConsentApp == null' 10 \
        && pass "declined from the menu, prompt cleared" || fail "prompt still parked after the menu answer"
    [ "$(jstate .watchState)" = watching ] && [ -z "$(new_audio)" ] \
        && pass "still watching, nothing recorded" || fail "watchState $(jstate .watchState), audio: $(new_audio)"
    kill "$HOLDER_PID" 2>/dev/null; HOLDER_PID=""
    rpc_json POST /v1/watch '{"action":"stop"}' >/dev/null
fi

summary
