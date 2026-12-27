# shellcheck shell=bash
# Playing into the default microphone of the e2e host. Sourced by e2e-app.sh
# (--mic-only) and e2e-soak.sh; uses the caller's `log` and `fail`.
#
# A lane that wants sound on the microphone track needs one invariant that no
# default configuration guarantees: the default INPUT must be a loopback of
# the default OUTPUT, so that playing a fixture is the same as speaking into
# the microphone. loopback_output_switch points the default output at the
# loopback device for the lane's duration, and loopback_output_preflight
# asserts the first half rather than assuming it.
#
# Why it is needed at all, measured 2026-08-18: with the output on the speakers,
# four mic tracks sampled from earlier runs on this host each read -120 dBFS
# (a sample, not a census), while the analyzer reports -22 dBFS for the shipped
# fixture. With the output routed into the loopback the --mic-only lane records
# -22 dBFS. The app track is unaffected either way because it comes from the
# CATap, which reads process output and touches no device at all.
#
# Restoring the routing matters more than setting it. A machine left on the
# loopback goes silent AND records, on every later dual-source lane, a mic track
# that is a bit-perfect copy of the app track. That is textbook echo bleed: it
# would skew the echo detector on runs that have nothing to do with this lane,
# and no lane asserts against it, so CI would stay green while the meaning of
# every recording quietly changed. Hence:
#
#   - the marker is written BEFORE the switch, so a kill can never strand the
#     machine with no record of where to go back to;
#   - it is deleted only AFTER the restore has been verified by re-reading the
#     device, so a restore that fails keeps its own repair instructions;
#   - it carries the owning PID, so a concurrent run heals a dead run's marker
#     and never steals a live one;
#   - the self-heal runs before every early exit, not just before the lane.
LOOPBACK_DEVICE="BlackHole 2ch"
LOOPBACK_OUTPUT_MARKER="$HOME/Library/Application Support/MeetingTranscriber/.e2e-mic-only-previous-output"

# loopback_output_preflight <who>: what the switch needs, before anything is
# changed. The input is the premise itself: on a host with a real default
# microphone the lane would silence the speakers, record the room, and fail
# much later with a message blaming microphone capture.
loopback_output_preflight() {
    local who="$1" input
    command -v SwitchAudioSource >/dev/null 2>&1 \
        || fail "$who needs SwitchAudioSource to route the default output into the loopback input: brew install switchaudio-osx"
    grep -qxF "$LOOPBACK_DEVICE" <<<"$(SwitchAudioSource -a -t output 2>/dev/null)" \
        || fail "$who needs $LOOPBACK_DEVICE as an output device: brew install blackhole-2ch (then reboot or restart coreaudiod)"
    input="$(SwitchAudioSource -c -t input 2>/dev/null || true)"
    [ "$input" = "$LOOPBACK_DEVICE" ] \
        || fail "$who needs the default INPUT to be $LOOPBACK_DEVICE (the loopback it routes the output into), but it is '$input'. Set it in System Settings > Sound, or unplug the device that took over."
}

# Read the current default output, or empty on failure.
_loopback_current_output() {
    SwitchAudioSource -c -t output 2>/dev/null || true
}

loopback_output_switch() {
    local previous
    previous="$(_loopback_current_output)"
    [ -n "$previous" ] || fail "[loopback] could not read the current default output device"
    # No benign "already on the loopback" path: on this host that is never a
    # resting state, it is the signature of a previous run that failed to
    # restore, and skipping would hide exactly the damage this file guards.
    [ "$previous" != "$LOOPBACK_DEVICE" ] \
        || fail "[loopback] default output is already $LOOPBACK_DEVICE, which means an earlier run never restored it; fix the machine's audio output before re-running"
    mkdir -p "$(dirname "$LOOPBACK_OUTPUT_MARKER")"
    # PID first so a reader can tell a live owner from a dead one; the device
    # name may contain spaces, so it takes the whole rest of the line.
    printf '%s %s' "$$" "$previous" >"$LOOPBACK_OUTPUT_MARKER"
    SwitchAudioSource -t output -s "$LOOPBACK_DEVICE" >/dev/null \
        || fail "[loopback] could not set default output to $LOOPBACK_DEVICE"
    local now
    now="$(_loopback_current_output)"
    [ "$now" = "$LOOPBACK_DEVICE" ] \
        || fail "[loopback] default output is '$now' after switching; expected $LOOPBACK_DEVICE"
    log "[loopback] default output $previous -> $LOOPBACK_DEVICE (restores on exit)"
}

# Restore and only then forget. $1 = "trap" when called from the exit trap,
# where a failure must warn rather than mask the run's real status; any other
# caller gets a hard failure, because a self-heal that cannot repair the machine
# must stop the run rather than hand the next lane a poisoned device.
loopback_output_restore() {
    local mode="${1:-trap}"
    [ -f "$LOOPBACK_OUTPUT_MARKER" ] || return 0
    local raw owner previous now
    raw="$(cat "$LOOPBACK_OUTPUT_MARKER" 2>/dev/null || true)"
    owner="${raw%% *}"
    previous="${raw#* }"
    if [ -z "$raw" ] || [ -z "$previous" ] || [ "$owner" = "$raw" ]; then
        _loopback_report "$mode" "[loopback] output marker is unreadable ('$raw'); set the default output by hand"
        return 0
    fi
    if ! SwitchAudioSource -t output -s "$previous" >/dev/null 2>&1; then
        _loopback_report "$mode" "[loopback] could not restore default output to '$previous' (device gone?); marker kept at $LOOPBACK_OUTPUT_MARKER"
        return 0
    fi
    now="$(_loopback_current_output)"
    if [ "$now" != "$previous" ]; then
        _loopback_report "$mode" "[loopback] default output is '$now' after restoring; expected '$previous'; marker kept"
        return 0
    fi
    # Verified: only now is the marker safe to drop.
    rm -f "$LOOPBACK_OUTPUT_MARKER"
    log "[loopback] default output restored to $previous"
}

_loopback_report() {
    local mode="$1" message="$2"
    if [ "$mode" = "trap" ]; then
        log "WARNING: $message"
    else
        fail "$message"
    fi
}

# Startup self-heal, run by every driver that sources this before it records. Only acts on a marker whose owner is gone: a live owner means another
# run holds the routing, and restoring it under that run would both break it and
# strand the machine once it switches again.
loopback_output_self_heal() {
    [ -f "$LOOPBACK_OUTPUT_MARKER" ] || return 0
    local owner
    owner="$(cut -d' ' -f1 <"$LOOPBACK_OUTPUT_MARKER" 2>/dev/null || true)"
    if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null; then
        fail "[loopback] another run (pid $owner) currently holds the audio routing; wait for it to finish"
    fi
    log "[loopback] leftover output-routing marker from a dead run detected; self-healing"
    loopback_output_restore heal
}
