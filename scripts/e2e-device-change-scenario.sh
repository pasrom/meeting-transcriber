#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app: input devices change and go
# away under a microphone recording. Asserts what the code promises for each
# change, the way the capture layer reports it (/state channel health, the
# app's own log through GET /log) and in the finished track. Every
# expectation names its source; none is taken from what a run showed.
#
# Made for a throwaway VM (scripts/vm/run-gui-e2e.sh --lane device-change): it
# creates public aggregate devices over BlackHole 2ch as further inputs
# (scripts/audio-device.swift), switches the system default input, routes the
# output into BlackHole and plays a tone there, so the microphone, which is
# BlackHole's input or an aggregate over it, hears it. All of that is put back
# by the EXIT trap.
#
# Two parts:
#   follow   the microphone setting is the system default: switch the default
#            input to an aggregate, then destroy the aggregate while it is the
#            active input. The capture follows both, restarts, keeps writing,
#            and the track stays as long as the recording, its only holes the
#            restart gaps at the changes.
#   pinned   the counter-test: the microphone is pinned to one aggregate
#            (micDeviceUID, written while the app is quit, then relaunched)
#            and the default input moves to another device: the engine is
#            kept, not restarted.
#
# Usage: bash scripts/e2e-device-change-scenario.sh --app PATH [--bundle-id ID]
#            [--skip-pinned | --pinned-strict]
#   --app            the installed dev app, relaunched for the pinned part
#   --skip-pinned    run the follow part only
#   --pinned-strict  also move the default a second time and check the pinned
#                    track for holes at both changes. Fails on macOS 27.2 in
#                    the VM, which is what it is for: the kept engine's track
#                    still loses about 0.3 s at the first change, and the
#                    second change restarts the engine
#
# Exit: 0 all checks passed, 1 a check failed, 2 usage, 3 the host lacks the
# Accessibility grant.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
APP_PATH="" PINNED=true STRICT=false
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP_PATH="$2"; shift ;;
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        --skip-pinned) PINNED=false ;;
        --pinned-strict) STRICT=true ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done
[ -d "$APP_PATH" ] || { echo "--app PATH (the installed dev app) is required" >&2; exit 2; }

RECORDINGS="$HOME/Library/Application Support/MeetingTranscriber/recordings"
# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"
AD="$(swift_tool "$ROOT/scripts/audio-device.swift")" || { echo "audio-device.swift did not build"; exit 1; }
SWITCH=/opt/homebrew/bin/SwitchAudioSource
BLACKHOLE=BlackHole2ch_UID
INPUT_A=mt-e2e-input-a INPUT_B=mt-e2e-input-b
# Seconds of track between two changes: further apart than twice the window
# track_gaps.py places a gap in, so a hole between them is near neither.
SPACING=8 WINDOW=2
WORK="$(mktemp -d)"
TONE="$WORK/tone.wav"
PLAYER_PID="" OUTPUT0="" INPUT0="" PINNED_SET=false

# A 440 Hz tone, 48 kHz stereo 16-bit, long enough for the whole scenario:
# every exact-zero run in the recorded track is then a capture gap, never a
# pause in what was played (track_gaps.py).
python3 -c '
import math, struct, sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000)
    second = b"".join(struct.pack("<hh", s, s) for s in
                      (int(9000 * math.sin(2 * math.pi * 440 * i / 48000)) for i in range(48000)))
    for _ in range(int(sys.argv[2])):
        w.writeframes(second)
' "$TONE" 600

# add_input UID: an aggregate over BlackHole, held in the background until
# remove_input UID; waits until the HAL lists it.
add_input() {
    "$AD" aggregate --uid "$1" --name "MT E2E $1" --sub "$BLACKHOLE" >"$WORK/$1.log" 2>&1 &
    echo $! >"$WORK/$1.pid"
    poll 10 "input $1 to appear" input_listed "$1"
}
input_listed() { "$AD" list | grep -qF "uid=$1 "; }
remove_input() {
    local pid
    pid="$(cat "$WORK/$1.pid" 2>/dev/null)" || return 1
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    rm -f "$WORK/$1.pid"
    grep -q '^destroyed$' "$WORK/$1.log"
}
default_input_is() { "$AD" default-input | grep -qF "uid=$1 "; }
set_default_input() {
    "$AD" set-default-input --uid "$1" >/dev/null && default_input_is "$1" \
        && pass "default input is $1" || fail "the default input did not change to $1"
}

restore() {
    [ -z "$PLAYER_PID" ] || kill "$PLAYER_PID" 2>/dev/null || true
    if [ "$(jstate .isManualRecording 2>/dev/null)" = true ]; then
        rpc_json POST /v1/record '{"action":"stop"}' >/dev/null 2>&1 || true
    fi
    for uid in "$INPUT_A" "$INPUT_B"; do
        remove_input "$uid" >/dev/null 2>&1 || true
        "$AD" destroy --uid "$uid" >/dev/null 2>&1 || true
    done
    [ -z "$INPUT0" ] || "$AD" set-default-input --uid "$INPUT0" >/dev/null 2>&1 || true
    [ -z "$OUTPUT0" ] || "$SWITCH" -t output -s "$OUTPUT0" >/dev/null 2>&1 || true
    # Takes effect at the next launch; the scenario relaunches before it ends.
    if $PINNED_SET; then defaults delete "$BUNDLE_ID" micDeviceUID >/dev/null 2>&1 || true; fi
    rm -rf "$WORK"
}
trap restore EXIT
# From here a failed call is a failed check, not the end of the run.
set +e

preflight
INPUT0="$("$AD" default-input | sed -n 's/^uid=\([^ ]*\) .*/\1/p')"
OUTPUT0="$("$SWITCH" -t output -c)"
step "preconditions"
[ "$INPUT0" = "$BLACKHOLE" ] && pass "default input is BlackHole 2ch" || fail "default input is '$INPUT0', not BlackHole 2ch"
# Listed once and checked for content: a failed listing is no absence.
devs="$("$AD" list)" && grep -qF "uid=$BLACKHOLE " <<<"$devs" && ! grep -qE "uid=($INPUT_A|$INPUT_B) " <<<"$devs" \
    && pass "no test input yet" || fail "a test input is already there, or the devices did not list"
await_state .settings.recording.micDeviceUID "" 5 && pass "the microphone follows the system default (micDeviceUID empty)" \
    || fail "micDeviceUID is set; the follow part needs it empty"
"$SWITCH" -t output -s "BlackHole 2ch" >/dev/null
afplay "$TONE" &
PLAYER_PID=$!

# Starts a microphone recording and waits until its track carries the tone.
# Sets STEM (the recording's file stem), MIC (its track) and T_START.
start_recording() {
    local mark="$WORK/mark.$1"
    touch "$mark"
    T_START="$(now)"
    rpc_json POST /v1/record '{"action":"start"}' >/dev/null
    await_state .isManualRecording true 15 || { fail "no recording started"; return 1; }
    await_pred '.channelHealth.micSecondsSinceLastEnergy != null and .channelHealth.micSecondsSinceLastEnergy < 1' 15 \
        && pass "recording, and the microphone hears the tone" || fail "the microphone does not hear the tone"
    MIC="$(find "$RECORDINGS" -maxdepth 1 -name '*_mic.wav' -newer "$mark" | head -1)"
    STEM="$(basename "${MIC%_mic.wav}")"
    [ -n "$STEM" ] && pass "recording stem $STEM" || fail "no _mic.wav appeared in staging"
}

# Waits until the live track holds SECS seconds: 16 kHz mono 16-bit after the
# 4 KB header AVAudioFile writes (MicCaptureHandler converts to 16 kHz mono;
# DualSourceRecorder.emptyTrackBytes). Spaces the changes by audio written,
# not by a sleep.
await_track() {
    poll $(($1 + 30)) "${1}s of audio in the track" track_holds "$1" || fail "the track did not reach ${1}s"
}
track_holds() { [ "$(stat -f %z "$MIC")" -ge $((4096 + 32000 * $1)) ]; }

# Seconds since T_START, for the change times track_gaps.py places gaps at.
since_start() { python3 -c 'import sys; print("%.2f" % (float(sys.argv[1]) - float(sys.argv[2])))' "$(now)" "$T_START"; }

# After a change: the capture is back on a device and delivering, nothing
# gave up. ChannelSignalAges report seconds since the last buffer and the
# last non-zero one (RPCStateSnapshot.swift, ChannelHealth); micFault stays
# null unless buffers stop or a stall releases the microphone
# (ChannelFaultMonitor; micStallCount, issues #724 and #706).
expect_capture_continues() {
    # jq orders null below every number: without the != null guards an age
    # that is not reported would read as fresh.
    await_pred '.channelHealth.micSecondsSinceLastBuffer != null and .channelHealth.micSecondsSinceLastBuffer < 1 and .channelHealth.micSecondsSinceLastEnergy != null and .channelHealth.micSecondsSinceLastEnergy < 1' 15 \
        && pass "buffers with signal arrive" \
        || fail "the microphone did not come back: $(jstate '.channelHealth | {micSecondsSinceLastBuffer, micSecondsSinceLastEnergy}' | tr -d '\n ')"
    state_matches '.isManualRecording == true and .channelHealth.micFault == null and (.channelHealth.micStallCount // 0) == 0' \
        && pass "still recording, micFault null, micStallCount 0" \
        || fail "recording/fault: $(jstate '{isManualRecording, micFault: .channelHealth.micFault, micStallCount: .channelHealth.micStallCount}' | tr -d '\n ')"
    log_lacks "giving up" "$1" && pass "no restart gave up" \
        || fail "the log reports a give-up, or did not answer: $(log_lines "$1" | grep -F 'giving up')"
}

# What the capture logged since MARK, for the evidence.
show_capture_log() { log_lines "$1" | grep -E '^MicCapture|^MicEngineSession|^MicCaptureTimeline' | sed 's/^/    /'; }

# Stops the recording and copies its finished microphone track out of
# staging before the pipeline moves it: the stop builds the mix from the
# finalized track (DualSourceRecorder+BuildRecording.swift), so the mix
# appearing means the track is complete. Sets WALL, the seconds from the start
# request to the stop request.
stop_and_take_track() {
    T_STOP="$(now)"
    rpc_json POST /v1/record '{"action":"stop"}' >/dev/null
    await_state .isManualRecording false 30 || fail "the recording did not stop"
    poll 30 "${STEM}_mix.wav in staging" test -f "$RECORDINGS/${STEM}_mix.wav" \
        && cp "$MIC" "$WORK/$1.wav" \
        && pass "took the finished track ${STEM}_mic.wav" || fail "no finished track to check"
    WALL="$(python3 -c 'import sys; print("%.2f" % (float(sys.argv[1]) - float(sys.argv[2])))' "$T_STOP" "$T_START")"
}

# check_track NAME EVENTS: the track lasts WALL within 1 s, the latency of the
# start and stop requests, and every hole lies within WINDOW of the start
# (the engine's first buffers) or of one of EVENTS, each shorter than the
# deadline a restart attempt gets (RestartArbiter.attemptTimeout, 5 s).
check_track() {
    python3 "$ROOT/scripts/lib/track_gaps.py" "$WORK/$1.wav" --expect-duration "$WALL" --tolerance 1 \
        --events "0,$2" --event-window "$WINDOW" --max-gap 5
}

# ---- follow 1: the default input changes to another device -------------------
#
# MicCaptureHandler.swift (418) listens for kAudioHardwarePropertyDefaultInputDevice
# (DefaultInputListenerRegistrar). handleDefaultInputDeviceChanged
# (MicCaptureHandler+Restart.swift 251-259) logs "Mic: default input device
# changed" and restarts unless the engine is pinned: MicConfigurationChangePolicy
# restarts on a nil reading, which an unpinned engine gives. The restart
# (decideRestart, MicRestartPolicy.swift 20-34: no selected device, so the
# default) runs as one arbiter-bounded attempt and logs "Mic: engine restarted
# on ... device" when adopted (+Restart.swift 181-183). The track is bridged
# with silence across the gap, "Mic: inserted N silent frames"
# (MicCaptureHandler+Timeline.swift 7-27, 174).

step "follow: switch the default input to an aggregate"
FOLLOW_MARK="$(log_mark)"
start_recording follow
add_input "$INPUT_A" && pass "input $INPUT_A added" || fail "input $INPUT_A did not appear"
await_track "$SPACING"
mark="$(log_mark)"
SWITCHED_AT="$(since_start)"
set_default_input "$INPUT_A"
await_log "Mic: default input device changed" "$mark" \
    && pass "logged: Mic: default input device changed" || fail "no default-input change logged"
await_log "Mic: engine restarted on" "$mark" \
    && pass "logged: Mic: engine restarted" || fail "no restart logged"
await_log "Mic: inserted" "$mark" 5 \
    && pass "logged: the gap was bridged with silence" || fail "no bridging logged"
log_lacks "the pinned engine is not on it" "$mark" \
    && pass "not treated as pinned" || fail "an unpinned engine was kept as pinned, or the log did not answer"
expect_capture_continues "$mark"

# ---- follow 2: the active input goes away --------------------------------------
#
# Destroying the aggregate while it is the default makes the HAL pick another
# default input, BlackHole 2ch, the only one left: the same listener and the
# same restart as above, onto the new default.

step "follow: remove the active input"
await_track $((SPACING * 2))
mark="$(log_mark)"
REMOVED_AT="$(since_start)"
remove_input "$INPUT_A" && pass "input $INPUT_A destroyed" || fail "input $INPUT_A was not destroyed: $(cat "$WORK/$INPUT_A.log")"
poll 10 "the default input to fall back to BlackHole" default_input_is "$BLACKHOLE" \
    && pass "default input fell back to BlackHole 2ch" || fail "default input: $("$AD" default-input)"
await_log "Mic: default input device changed" "$mark" \
    && pass "logged: Mic: default input device changed" || fail "no default-input change logged"
await_log "Mic: engine restarted on" "$mark" \
    && pass "logged: Mic: engine restarted" || fail "no restart logged"
await_log "Mic: inserted" "$mark" 5 \
    && pass "logged: the gap was bridged with silence" || fail "no bridging logged"
expect_capture_continues "$mark"

# ---- follow 3: the finished track ------------------------------------------------
#
# The bridging keeps the track aligned to wall-clock (TimelineAnchor,
# MicCaptureHandler+Timeline.swift), so check_track holds. The checker is then
# run on a copy with two seconds of zeros spliced in halfway between the
# changes, which it has to reject for the hole and for the length.

step "follow: the finished track"
await_track $((SPACING * 3))
stop_and_take_track follow
show_capture_log "$FOLLOW_MARK"
echo "  restarts adopted: $(log_count "Mic: engine restarted on" "$FOLLOW_MARK") for 2 changes"
if [ -f "$WORK/follow.wav" ]; then
    check_track follow "$SWITCHED_AT,$REMOVED_AT" | sed 's/^/  /'
    [ "${PIPESTATUS[0]}" = 0 ] && pass "track as long as the recording, holes only at the changes" \
        || fail "the track has an unexplained hole or the wrong length"
    python3 -c '
import sys, wave
with wave.open(sys.argv[1], "rb") as r:
    p = r.getparams(); f = r.readframes(r.getnframes())
at = int(p.framerate * float(sys.argv[3])) * 2
with wave.open(sys.argv[2], "wb") as w:
    w.setparams(p); w.writeframes(f[:at] + b"\0" * (p.framerate * 2 * 2) + f[at:])
' "$WORK/follow.wav" "$WORK/holed.wav" "$(python3 -c 'import sys; print((float(sys.argv[1]) + float(sys.argv[2])) / 2)' "$SWITCHED_AT" "$REMOVED_AT")"
    check_track holed "$SWITCHED_AT,$REMOVED_AT" >"$WORK/holed.txt"
    [ $? = 1 ] && grep -q 'is not within' "$WORK/holed.txt" && grep -q 'differs from' "$WORK/holed.txt" \
        && pass "counter-test: a spliced-in hole and the longer track are rejected" \
        || { sed 's/^/  /' "$WORK/holed.txt"; fail "the checker accepted a track with a hole"; }
fi

# ---- pinned: the counter-test --------------------------------------------------
#
# With micDeviceUID set, MicEngineSession pins the engine's input unit to that
# device ("Mic device set: the configured microphone"). A change of the system
# default input then keeps a running pinned engine whose reading is unchanged,
# logged as "Mic: default input device changed; the pinned engine is not on
# it, keeping it" (+Restart.swift 240-256, MicConfigurationChangePolicy.decide):
# no restart, so no gap ("restarting it anyway cut a gap into the track for
# nothing"). The default moves from BlackHole to a second aggregate, never
# onto or off the pinned one. AppSettings reads micDeviceUID at launch
# (AppSettings.swift 299-302), hence the relaunch.

if $PINNED; then
    step "pinned: relaunch with the microphone pinned to $INPUT_A"
    add_input "$INPUT_A" && add_input "$INPUT_B" && pass "inputs $INPUT_A and $INPUT_B added" \
        || fail "the test inputs did not appear"
    quit_app_from_menu && pass "quit from the menu" || fail "the app did not quit"
    defaults write "$BUNDLE_ID" micDeviceUID "$INPUT_A" && PINNED_SET=true
    PINNED_MARK="$(log_mark)"
    launch_app && pass "relaunched" || fail "the relaunched app does not answer"
    await_state .settings.recording.micDeviceUID "$INPUT_A" 10 && pass "micDeviceUID = $INPUT_A" \
        || fail "micDeviceUID did not take"
    start_recording pinned
    log_has "Mic device set: the configured microphone" "$PINNED_MARK" \
        && pass "logged: the engine is pinned to the configured microphone" || fail "the engine was not pinned"

    step "pinned: the default input changes"
    await_track "$SPACING"
    mark="$(log_mark)"
    P_SWITCH1="$(since_start)"
    set_default_input "$INPUT_B"
    await_log "the pinned engine is not on it, keeping it" "$mark" \
        && pass "logged: kept the pinned engine" || fail "no keep logged for the pinned engine"
    # A restart is adopted within the attempt's deadline (5 s); the track
    # growing by SPACING seconds after the change covers it.
    await_track $((SPACING * 2))
    [ "$(log_count "Mic: engine restarted on" "$mark")" = 0 ] \
        && pass "no restart for the change" || fail "a pinned engine was restarted by a default-input change"
    expect_capture_continues "$mark"

    if $STRICT; then
        step "pinned (strict): a second change, and the track"
        mark2="$(log_mark)"
        P_SWITCH2="$(since_start)"
        set_default_input "$BLACKHOLE"
        await_log "the pinned engine is not on it, keeping it" "$mark2" \
            && pass "the second change was kept as well" || fail "the second change was not kept"
        await_track $((SPACING * 3))
        [ "$(log_count "Mic: engine restarted on" "$mark")" = 0 ] \
            && pass "no restart for either change" || fail "a pinned engine was restarted by a default-input change"
        expect_capture_continues "$mark2"
        stop_and_take_track pinned
        # Holes only at the start: both changes kept the engine, so their
        # times are not offered as events.
        if [ -f "$WORK/pinned.wav" ]; then
            check_track pinned "" | sed 's/^/  /'
            [ "${PIPESTATUS[0]}" = 0 ] \
                && pass "no hole at the default changes ($P_SWITCH1 s, $P_SWITCH2 s), the track as long as the recording" \
                || fail "the pinned track has a hole or the wrong length"
        fi
    else
        rpc_json POST /v1/record '{"action":"stop"}' >/dev/null
        await_state .isManualRecording false 30 || fail "the recording did not stop"
    fi
    show_capture_log "$PINNED_MARK"

    step "restore: relaunch following the system default"
    quit_app_from_menu || fail "the app did not quit"
    defaults delete "$BUNDLE_ID" micDeviceUID >/dev/null 2>&1 && PINNED_SET=false
    launch_app && await_state .settings.recording.micDeviceUID "" 10 \
        && pass "relaunched with micDeviceUID empty" || fail "the restore relaunch failed"
fi

summary
