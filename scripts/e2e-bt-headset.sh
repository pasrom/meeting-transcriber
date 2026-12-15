#!/usr/bin/env bash
# E2E lane with a real Bluetooth headset: an ESP32 running the mt-test-mic
# firmware (https://github.com/pasrom/mt-test-mic), which a Mac sees as the
# hands-free headset "MT Test Mic" (HFP, mSBC at 16 kHz). Every other lane
# records a virtual input; this one records the profile switch, the codec and
# the link drops a Bluetooth microphone brings, which the field reports about
# silent or broken microphone tracks are about.
#
# The headset sends a 1 kHz tone, or a clip stored in its flash, and a serial
# console changes the tone, silences it for a while or resets the board. The
# lane drives the dev app over the debug RPC and the /v1 API, and the headset
# through its own scripts, which it downloads from a pinned mt-test-mic
# release (scripts/lib/bt-headset.sh); the board must run firmware built from
# that release's tag. Each scenario asserts what reached the app's track or
# transcript, not that a command was accepted:
#
#   clip   The headset plays two_speakers_de.wav (stored on it as mSBC) into a
#          microphone-only recording. The transcript must match the app's own
#          transcript of the same fixture file, read through /v1/transcribe,
#          within a word error rate (E2E_BT_MAX_WER). The reference is taken
#          live so the threshold measures what the Bluetooth path loses, not
#          what the engine gets wrong on the fixture anyway.
#   reset  The board is hard-reset in the middle of a recording. The tone must
#          come back in the microphone track within E2E_BT_RESET_MAX_GAP_S and
#          stay to the end, the recording must keep running, and the app's log
#          must not say the microphone gave up. Runs last. On the runner this
#          checks that the app returns to the headset. On a Mac with a
#          built-in microphone the app has been measured staying on that
#          microphone after the reset instead (7 of 7 runs on a MacBook); the
#          runner has only BlackHole, so that case is not covered there.
#   gap    `gap 3000 at <frame>`, sent right after `play clip`: the board
#          itself replaces the clip from that frame on with 3 s of silence and
#          goes on with the same frame. The frame is the middle of the
#          fixture's longest stretch of speech away from its own pauses
#          (clip_gap.py targets). The board must show the gap done at that
#          frame by the clip's end, and the track must be the fixture with
#          3 s of silence inserted at the frame's time, and the speech after
#          it the fixture's own (scripts/lib/clip_gap.py).
#   a2dp   The switch from A2DP playback to the hands-free profile when the
#          recording opens the microphone. Needs an A2DP sink, which no
#          release image has. Without one (no a2dp field in the board's
#          status) it is skipped in a run of all scenarios and named in the
#          last line; asked for with --scenario, it fails.
#
# Where the reset happened is judged inside the track: before it, the lane
# switches the tone to 440 Hz as a marker and measures the time between the
# two commands, because a Bluetooth link opens the track late by an amount
# that varies (scripts/lib/tone_track.py).
#
# The clip scenarios send `play clip` before the recording starts: the board
# holds it until the audio link comes up, so the clip starts with the link.
#
# Settings go in as launch arguments (launch_dev_app), so the host's stored
# preferences are untouched: no watching, the headset pinned as the
# microphone, no diarization and no protocol, and record-only for the track
# scenarios (gap, reset, a2dp), whose WAV is then read from the recordings
# folder.
#
# The app runs in a home of its own: a temporary folder handed to it as
# CFFIXED_USER_HOME, as the --mic-stall and --upgrade lanes of e2e-app.sh do.
# Its data folder (token, queue snapshot, staging), its output folder and so
# every recording and transcript are in there, and the user's are neither read
# nor written. Parakeet's model is linked in from the host's FluidAudio cache
# and must already be there, so nothing is downloaded. Preferences are not
# redirected by the home (cfprefsd ignores it), so every setting the results
# depend on goes in as a launch argument, and a custom Output Folder in them
# is refused before the launch. The lane still
# refuses to start while any other Meeting Transcriber runs, installed or dev,
# on every host: the microphone, the Bluetooth pairing and the RPC port are
# shared. Its trap puts back what it changed: the console back to the plain
# tone, the recording stopped, the dev app quit, the home removed
# (--keep-recordings keeps it and prints where), the board unpaired on both
# sides (`forget` on the board, then the Mac's pairing; see bt_unpair) so no
# other lane picks it up as an audio device, and the default input and output
# put back where pairing may have moved them. --keep-paired skips the
# unpairing for repeated local runs; a board found unpaired is paired by the
# lane and left unpaired.
#
# Requires: the board plugged in and provisioned (the one-time setup is in
# the e2e-architecture skill), blueutil with the Bluetooth grant, a Python
# with pyserial, jq, curl, swiftc. Not over SSH (the microphone would be
# zeroed by TCC attribution, see e2e-channel-fault.sh).
#
# Usage: bash scripts/e2e-bt-headset.sh [--no-build] [--app PATH]
#            [--scenario clip|reset|gap|a2dp|all] [--keep-paired] [--keep-app]
#            [--measure] [--quit-running-app] [--keep-recordings]
#
#   --no-build         use the deployed bundle as it is (CI builds in a step of its own)
#   --app PATH         launch this bundle instead of ~/Applications/MeetingTranscriber-Dev.app
#   --scenario NAME    run one scenario (repeatable); default all
#   --keep-paired      leave the board paired and connected on exit
#   --keep-app         leave the dev app running on exit, and with it its home
#   --measure          print the measured values and do not judge the thresholds
#                      of the clip, gap and reset scenarios (the track length and
#                      the a2dp scenario's tone are still judged)
#   --quit-running-app quit a dev app that runs at the start instead of refusing
#                      (an installed app is never quit: the lane refuses)
#   --keep-recordings  keep the app's home with the recordings and transcripts,
#                      and print where it is
#
# Environment:
#   E2E_BT_PORT         serial port of the board; default: the only /dev/cu.usbserial-*
#   E2E_BT_ADDR         its Bluetooth address (xx-xx-xx-xx-xx-xx); default: looked up by name
#   E2E_BT_NAME         its name on the Mac; default "MT Test Mic"
#   E2E_BT_PYTHON       a Python with pyserial; default python3
#   E2E_BT_CLIP_SHA     the clip the board must hold (status clip=); default below
#   E2E_BT_RIG_DIR      local runs only: an offline copy of the pinned release's
#                       scripts/, used instead of downloading them; a board on any
#                       other build is still refused (ver=, fw=)
#   E2E_BT_ARTIFACT_DIR keep each scenario's evidence there: numbers and redacted
#                       state only, no audio and no transcript (CI uploads it)
#   E2E_BT_MAX_WER, E2E_BT_RESET_MAX_GAP_S, E2E_BT_GAP_TOLERANCE_S,
#   E2E_BT_GAP_AT_TOLERANCE_S, E2E_BT_GAP_MAX_MISMATCH_DB, E2E_BT_GAP_MAX_CHUNK_DB,
#   E2E_BT_GAP_MAX_OFFSET_DB   thresholds, defaults below

set -euo pipefail

if [ -n "${SSH_CONNECTION:-}" ]; then
    echo "This lane cannot run over SSH: the microphone would be silently zeroed" >&2
    echo "by TCC attribution. Run it from the GUI session, or in CI." >&2
    exit 2
fi

NO_BUILD=false
KEEP_PAIRED=false
KEEP_APP=false
MEASURE=false
QUIT_RUNNING_APP=false
KEEP_RECORDINGS=false
APP=""
SCENARIOS=""

while [ $# -gt 0 ]; do
    case "$1" in
        --no-build) NO_BUILD=true ;;
        --app)
            shift
            [ -n "${1:-}" ] || { echo "--app needs a path" >&2; exit 2; }
            # Quitting the app and checking it is alive go by the dev bundle's
            # path (MeetingTranscriber-Dev.app/Contents/MacOS/...); a bundle
            # named otherwise would be neither found nor stopped.
            [ "$(basename "${1%/}")" = MeetingTranscriber-Dev.app ] \
                || { echo "--app must name a MeetingTranscriber-Dev.app bundle, not $1" >&2; exit 2; }
            APP="$1"
            ;;
        --scenario)
            shift
            case "${1:-}" in
                clip|reset|gap|a2dp|all) SCENARIOS="$SCENARIOS ${1}" ;;
                *) echo "Unknown scenario: ${1:-}" >&2; exit 2 ;;
            esac
            ;;
        --keep-paired) KEEP_PAIRED=true ;;
        --keep-app) KEEP_APP=true ;;
        --measure) MEASURE=true ;;
        --quit-running-app) QUIT_RUNNING_APP=true ;;
        --keep-recordings) KEEP_RECORDINGS=true ;;
        -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done
[ -z "$APP" ] || [ "$NO_BUILD" = true ] || { echo "--app needs --no-build: the build deploys to the default path" >&2; exit 2; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/e2e-helpers.sh
source "$ROOT/scripts/lib/e2e-helpers.sh"
# shellcheck source=lib/bt-headset.sh
source "$ROOT/scripts/lib/bt-headset.sh"
e2e_register_driver
# What runs, in which order, and whether it is all of them: a scenario that
# cannot run on the board is skipped in a run of all and fails when asked for
# by name (bt_scenario_plan, bt_plan_problem, bt_skip).
bt_scenario_plan "$SCENARIOS"
BT_SKIPPED=""

# Through bt_mask: on CI the log is public, and status lines carry the Mac's
# Bluetooth address (peer=), the board's, and device uids built on it.
log()  { printf '[e2e-bt-headset] %s\n' "$*" | bt_mask; }
fail() { printf '[e2e-bt-headset] FAIL: %s\n' "$*" | bt_mask >&2; exit 1; }

DEV_BUNDLE_DEPLOY="$HOME/Applications/MeetingTranscriber-Dev.app"
APP="${APP:-$DEV_BUNDLE_DEPLOY}"
FIXTURE="$ROOT/app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav"
# shellcheck disable=SC2034 # read by the RPC helpers in lib/e2e-helpers.sh
RPC_BASE="http://127.0.0.1:9876"
# shellcheck disable=SC2034 # read by the RPC helpers in lib/e2e-helpers.sh
RPC_TOKEN=""

BT_NAME="${E2E_BT_NAME:-MT Test Mic}"
BT_PYTHON="${E2E_BT_PYTHON:-python3}"
# What scripts/clip.sh of the pinned release reports for the fixture above,
# encoded with ffmpeg 9.0.2. Another ffmpeg may encode it differently; the
# board's own `status` then names the sha it holds, and E2E_BT_CLIP_SHA takes it.
# shellcheck disable=SC2034 # read by bt_clip_problem in scripts/lib/bt-headset.sh
BT_CLIP_SHA="${E2E_BT_CLIP_SHA:-c57a9d0b00f79c720626ff20329857af59dce4ba32f91ec445a23d327d8a8153}"

# Thresholds, from runs with --measure on one MacBook (macOS 27.2) with the
# board on af10843 firmware, an earlier mt-test-mic commit that is not an
# ancestor of the pinned one; to be re-confirmed by a board run on the pinned
# commit's firmware. Parakeet engine:
#   clip: WER 0.000 and recall 1.000 in 9 of 9 runs, the same words as the
#     app's transcript of the fixture file, and as of an mSBC encode and decode
#     of it without the radio link (also 0.000). 0.05 lets 4 of the 91 words
#     go before the lane calls it a defect.
#   gap, 7 runs: the silence inserted measured 3.00 s every time and the clip
#     stopped within 0.05 s of where the board's frame count put it
#     (tolerances 0.3 s); over the fixture's speech the halves differed from
#     it by 0.3 to 4.4 dB on average (limit 6), their level by -0.2 to -0.6 dB
#     (limit 3: a track 6 dB quieter fails here); the worst 0.5 s window was
#     4.3 to 8.3 dB from what the board sent (limit 12: 2 s silenced anywhere
#     fails here, at 20 dB and more); the speech ended where the clip ends,
#     to the window (tolerance 0.5 s). On a541171 firmware, an ancestor of
#     the pin, with the gap made
#     by the board at frame 2199 (7 runs): stopped 0.01 to 0.06 s from it,
#     level -0.1 to -0.6 dB, halves 0.2 to 4.8 dB off. The synthetic tracks
#     each limit catches (a gap silenced on, a quieter track, a cut end) are in
#     test_bt_headset_tracks.sh.
#   reset: on the runner the track went 8.65 to 9.40 s without the tone (the
#     5 runs whose track was read), and the app's level showed the tone
#     again 9.59 to 11.64 s after the reset (6 runs). 30 s is the board's own
#     reconnect (about 10 s, its README) with room for the app to reopen the
#     input.
MAX_WER="${E2E_BT_MAX_WER:-0.05}"
RESET_MAX_GAP_S="${E2E_BT_RESET_MAX_GAP_S:-30}"
# shellcheck disable=SC2034 # read by the gap functions of scripts/lib/bt-headset.sh
{
    GAP_TOLERANCE_S="${E2E_BT_GAP_TOLERANCE_S:-0.3}"
    GAP_AT_TOLERANCE_S="${E2E_BT_GAP_AT_TOLERANCE_S:-0.3}"
    GAP_MAX_MISMATCH_DB="${E2E_BT_GAP_MAX_MISMATCH_DB:-6}"
    GAP_MAX_CHUNK_DB="${E2E_BT_GAP_MAX_CHUNK_DB:-12}"
    GAP_MAX_OFFSET_DB="${E2E_BT_GAP_MAX_OFFSET_DB:-3}"
    # A failed gap whose whole track is this far below the fixture, with both
    # halves beyond GAP_MAX_MISMATCH_DB and both spread around their own level
    # by more than GAP_DAMAGED_SPREAD_DB, is labelled whole track damaged
    # (bt_gap_damaged); it fails all the same. Such tracks came back 8 to 15 dB
    # low with the halves 13 to 17 dB off (about 4 of 14 runs on d36ae89);
    # clean ones within about 1 dB of the level and 5 dB of mismatch. The spread margin is not validated on
    # a real damaged track in either direction, as none was kept: clean board
    # tracks spread 0.4 to 4.5 dB (7 kept from af10843 runs) and 0.9 to 3.8 dB
    # (4 runs on a541171, an ancestor of the pin), a track only quieter by 6.5 to 20 dB 0.0 to 0.4 dB,
    # and the synthetic garbled track in test_bt_headset_tracks.sh spreads
    # above it.
    GAP_DAMAGED_OFFSET_DB=-6
    GAP_DAMAGED_SPREAD_DB=8
}

# How long the lane waits for the tone to reach the app again after a reset;
# above the gap it accepts, so a slow return is measured rather than cut off.
RESET_WAIT_S="$(awk -v g="$RESET_MAX_GAP_S" 'BEGIN { printf "%d", g + 30 }')"
# The pipeline and the reference transcription, each.
PIPELINE_TIMEOUT_S=300
# The link opening: from the recording start to the board reporting its
# audio link (sco=msbc) and the app hearing the tone.
LINK_TIMEOUT_S=20
# Level the app reports for the tone (-15 dBFS at the board) versus silence.
TONE_DBFS_MIN=-30

TMP="$(mktemp -d "${TMPDIR:-/tmp}/e2e-bt-headset.XXXXXX")"
# What each scenario leaves to look at: its track, the track reading, the
# transcripts. Kept when E2E_BT_ARTIFACT_DIR names a folder (CI uploads it).
EVIDENCE="${E2E_BT_ARTIFACT_DIR:-$TMP/evidence}"
mkdir -p "$EVIDENCE"
# Every status read, as numbers: the scenario, the host's time, tx, sent,
# played, sco_seen, sched_gap (bt_status_seen).
# shellcheck disable=SC2034 # read by bt_status_seen
{
    BT_POLL_LOG="$EVIDENCE/status-polls.txt" BT_POLL_LABEL=preflight
}
# The app's home, made right before the first launch (make_app_home).
APP_HOME=""
APP_HOME_STEM=e2e-bt-headset-home
APP_HOME_PARENT="$(bt_home_parent)"
AFPLAY_PID=""
BT_ADDR=""
TRACK_LENGTH_ERROR=""
APP_LAUNCHED=false
CONSOLE_REACHABLE=false
DEFAULT_INPUT_UID=""
DEFAULT_OUTPUT_UID=""
AD=""

# --- exit: leave the host as found -------------------------------------------

quit_app() { bt_quit_app 2> >(bt_mask >&2); }

on_exit() {
    local rc=$? unpair_rc
    set +e
    [ -z "$AFPLAY_PID" ] || kill "$AFPLAY_PID" 2>/dev/null
    # Always, while the app the lane launched may run: a scenario run in a
    # subshell (reset) may have started a recording this shell does not know
    # of. A stop with nothing recording is answered 200 and changes nothing.
    if [ "$APP_LAUNCHED" = true ] && [ -n "$RPC_TOKEN" ]; then
        rpc_post /v1/record '{"action":"stop"}' >/dev/null
    fi
    # What needs no board comes first: a board that stopped answering must
    # not use up the reaper's grace before the app is quit and the host's
    # devices are back.
    local stopped=true
    [ "$KEEP_APP" = true ] || [ "$APP_LAUNCHED" = false ] || quit_app || stopped=false
    # The home goes once the app that wrote there is gone; kept, and said
    # where, with --keep-recordings or --keep-app, or when the app is still
    # running. Only the lane's own home is ever removed (bt_is_lane_home).
    if [ -n "$APP_HOME" ] && bt_is_lane_home "$APP_HOME" "$APP_HOME_STEM" "$APP_HOME_PARENT"; then
        local keep=false
        [ "$KEEP_RECORDINGS" = false ] && [ "$KEEP_APP" = false ] || keep=true
        bt_home_release "$APP_HOME" "$keep" "$stopped" | while IFS= read -r line; do log "$line"; done
    fi
    restore_default_devices
    # The board, within the reaper's 90 s grace: the recording's stop takes up
    # to 15 s and the quit up to 52 s, so 23 s are left. Every command goes
    # out once at both levels (BT_CMD_ONCE: one send, a 3 s wait for the
    # answer, about 4 s with the console script's start). The board must
    # answer one of two status reads (at most 8 s when it does not, and then
    # nothing else is sent); the console commands stop at the first one not
    # answered, and the unpair is left out then. With answers taking well
    # under a second, the worst is two lost ones (one status read, then one
    # console command or the forget): 8 s, about 5 s of answered commands and
    # the Mac's unpair, and the second device restore, which needs no board:
    # about 85 s in all.
    if [ "$CONSOLE_REACHABLE" = true ]; then
        # shellcheck disable=SC2034 # read by bt_cmd
        BT_CMD_ONCE=1
        if bt_cmd status >/dev/null 2>&1 || bt_cmd status >/dev/null 2>&1; then
            if ! bt_restore_console --first-failure-ends; then
                log "WARNING: the board's console did not take back its plain tone, so it is left paired. Reset it (the headset's scripts/mic_serial.py $BT_PORT reset), then run its scripts/pair.sh"
            elif [ -n "$BT_ADDR" ] && [ "$KEEP_PAIRED" = false ]; then
                unpair_rc=0
                bt_unpair "$BT_NAME" || unpair_rc=$?
                case "$unpair_rc" in
                    0) log "board unpaired on both sides" ;;
                    2) log "WARNING: the Mac's pairing at $BT_ADDR is not named \"$BT_NAME\", so the lane left it alone" ;;
                    *) log "WARNING: could not unpair the board cleanly; it may connect to this Mac again. Fix: E2E_BT_ADDR=$BT_ADDR and run the headset's scripts/pair.sh, then this lane with its default teardown" ;;
                esac
                # In case the board reconnected and moved them again.
                restore_default_devices
            fi
        else
            log "WARNING: the board did not answer at exit, so its console and pairing are left as they are. Reset it (the headset's scripts/mic_serial.py $BT_PORT reset), then run its scripts/pair.sh"
        fi
    fi
    rm -rf "$TMP"
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# device_uid <audio-device.swift line>: the uid of a `uid=U name=N` line. A
# uid can hold spaces, so it ends at " name=", not at the first space.
device_uid() { sed -n 's/^uid=\(.*\) name=.*$/\1/p' <<<"$1" | head -1; }

# The default input and output, put back when pairing moved them. Only to a
# device that still exists, and read back.
restore_default_devices() {
    [ -n "$AD" ] || return 0
    local kind uid now
    for kind in input output; do
        if [ "$kind" = input ]; then uid="$DEFAULT_INPUT_UID"; else uid="$DEFAULT_OUTPUT_UID"; fi
        [ -n "$uid" ] || continue
        now="$(device_uid "$("$AD" "default-$kind" 2>/dev/null)")"
        [ "$now" != "$uid" ] || continue
        if "$AD" "set-default-$kind" --uid "$uid" >/dev/null 2>&1; then
            log "default $kind back to $uid (was $now)"
        else
            log "WARNING: the default $kind is $now and could not be put back to $uid; set it in System Settings > Sound"
        fi
    done
}

# --- preflight -----------------------------------------------------------------

for tool in blueutil jq curl swiftc; do
    command -v "$tool" >/dev/null || fail "missing command: $tool (blueutil and jq: Homebrew; swiftc: Xcode)"
done
"$BT_PYTHON" -I -c 'import serial' 2>/dev/null \
    || fail "$BT_PYTHON has no pyserial, which the headset's console script needs. The scripts run Python isolated (-I), which ignores a pip --user install. Fix: python3 -m venv <dir> && <dir>/bin/pip install pyserial, then E2E_BT_PYTHON=<dir>/bin/python"
[ -f "$FIXTURE" ] || fail "fixture not found: $FIXTURE"
assert_console_user
# Before the board is touched, and on every host: no other Meeting
# Transcriber may run. Its own home keeps the lane's app off the user's files,
# but the microphone, the headset's pairing and the RPC port are shared.
# An installed app is never quit by the lane; a dev app only with
# --quit-running-app (CI passes it: a dev app there is an earlier run's).
other_apps() {
    local pid
    for pid in $(pgrep -x MeetingTranscriber 2>/dev/null || true); do
        printf 'pid %s (%s)\n' "$pid" "$(ps -o command= -p "$pid" 2>/dev/null | cut -c1-200)"
    done
}
others="$(other_apps)"
if [ -n "$others" ]; then
    if [ "$QUIT_RUNNING_APP" = true ] && [ -z "$(non_dev_meetingtranscriber_pids)" ]; then
        log "quitting the dev app that runs: $(tr '\n' ' ' <<<"$others")"
        quit_app || fail "could not quit the running dev app"
    else
        fail "another Meeting Transcriber is running: $(tr '\n' ' ' <<<"$others"). It would share the microphone, the headset and the RPC port with the lane's app. Quit it first; for a dev app, --quit-running-app lets the lane quit it"
    fi
fi

if [ -z "${E2E_BT_PORT:-}" ]; then
    # shellcheck disable=SC2012 # device nodes, plain names
    ports="$(ls /dev/cu.usbserial-* 2>/dev/null || true)"
    [ -n "$ports" ] || fail "no USB serial port (/dev/cu.usbserial-*): plug the board straight into the Mac, no hub, or set E2E_BT_PORT"
    [ "$(wc -l <<<"$ports" | tr -d ' ')" = 1 ] || fail "more than one USB serial port ($(tr '\n' ' ' <<<"$ports")); set E2E_BT_PORT to the board's"
    BT_PORT="$ports"
else
    BT_PORT="$E2E_BT_PORT"
fi
[ -e "$BT_PORT" ] || fail "serial port $BT_PORT does not exist: is the board plugged in?"

power="$(blueutil --power 2>&1)" || fail "blueutil cannot read the Bluetooth state ($power). The process running this lane needs the Bluetooth grant: System Settings > Privacy & Security > Bluetooth"
[ "$power" = 1 ] || fail "Bluetooth is off on this Mac. Turn it on by hand; the lane never switches it"

log "fetching the headset's scripts at mt-test-mic $BT_RIG_TAG (${BT_RIG_SHA:0:12})"
bt_rig_fetch "$TMP" || fail "could not take the headset's scripts from $BT_RIG_URL (see above); without network access set E2E_BT_RIG_DIR to a copy of that release"

AD="$TMP/audio-device"
swiftc -o "$AD" "$ROOT/scripts/audio-device.swift" >/dev/null 2>&1 || fail "scripts/audio-device.swift did not build"
DEFAULT_INPUT_UID="$(device_uid "$("$AD" default-input)")"
DEFAULT_OUTPUT_UID="$(device_uid "$("$AD" default-output)")"

BT_ADDR="${E2E_BT_ADDR:-$(bt_addr_by_name "$BT_NAME")}"
[ -n "$BT_ADDR" ] || fail "the board's Bluetooth address is unknown: it is not paired with this Mac under the name \"$BT_NAME\". Set E2E_BT_ADDR (blueutil writes it as xx-xx-xx-xx-xx-xx; the one-time setup has it)"
# Pairing from scratch unpairs the address first, and the exit unpairs it: a
# pairing there must be the rig's, by its exact name.
# Defaults read while the headset was already connected (a run kept paired,
# or one whose unpair failed) are the headset itself, which the exit unpairs:
# nothing to put back then, nor for a device macOS could not name ("?").
for kind in INPUT OUTPUT; do
    var="DEFAULT_${kind}_UID"
    ! bt_uid_not_to_restore "${!var}" "$BT_ADDR" || printf -v "$var" '%s' ""
done
paired_as="$(bt_paired_name "$BT_ADDR" || true)"
[ -z "$paired_as" ] || [ "$paired_as" = "$BT_NAME" ] \
    || { BT_ADDR=""; fail "E2E_BT_ADDR names a device this Mac has paired under another name than \"$BT_NAME\" (not printed: the log can be public); the lane would unpair it. Check E2E_BT_ADDR and E2E_BT_NAME"; }

log "asking the board for its status on $BT_PORT"
bt_cmd status || fail "the board does not answer on $BT_PORT. Check the cable (straight into the Mac, no hub) and that no other program holds the port; the board's console runs at 115200 baud"
CONSOLE_REACHABLE=true
log "status: $BT_STATUS"
log "firmware: ver=$(bt_status_field "$BT_STATUS" ver || echo none) fw=$(bt_status_field "$BT_STATUS" fw || echo none)"
# The firmware first: a board not on the pinned release is to be flashed, not
# sent to clip.sh; then a voice_fail from before the run, which stays until
# the board restarts.
if board_problem="$(bt_preflight_board "$BT_STATUS")"; then
    fail "$board_problem"
fi
if clip_problem="$(bt_clip_problem "$BT_STATUS")"; then fail "$clip_problem"; fi
# shellcheck disable=SC2034 # read by await_clip_end in scripts/lib/bt-headset.sh
CLIP_FRAMES="$(bt_status_field "$BT_STATUS" clip_frames || echo 0)"
HAS_A2DP=false
bt_status_field "$BT_STATUS" a2dp >/dev/null && HAS_A2DP=true
# A scenario asked for by name that this board cannot run fails here, before
# pairing and the other scenarios.
if plan_problem="$(bt_plan_problem "$BT_STATUS")"; then fail "$plan_problem"; fi

# Paired on both sides with the hands-free connection up, or paired anew.
if bt_mac_paired && [ "$(bt_status_field "$BT_STATUS" bond || true)" = yes ] \
    && [ "$(bt_status_field "$BT_STATUS" slc || true)" = up ]; then
    log "board paired and connected ($BT_ADDR)"
else
    log "pairing the board from scratch ($BT_ADDR)"
    pair_out="" pair_rc=0
    pair_out="$(bt_pair 2>&1)" || pair_rc=$?
    bt_mask <<<"$pair_out"
    [ "$pair_rc" -eq 0 ] || fail "pairing failed (the headset's pair.sh: 2 the board did not forget its bond, 3 the Mac could not pair, 4 no hands-free connection). Reset the board (unplug and plug it in) and run the lane again"
fi

_bt_input_uid() {
    BT_UID="$("$AD" list | awk -v name="name=$BT_NAME" 'index($0, name) && substr($0, index($0, name)) == name { sub(/.* uid=/, ""); sub(/ name=.*/, ""); print; exit }')"
    [ -n "$BT_UID" ]
}
poll_until 30 1 _bt_input_uid \
    || fail "\"$BT_NAME\" is paired but no input device of that name appeared within 30s. Connect it (blueutil --connect $BT_ADDR) or re-pair, and check System Settings > Bluetooth"
log "the headset's input: $BT_UID"

# --- the app ---------------------------------------------------------------------

if [ "$NO_BUILD" = false ]; then
    log "building and deploying the dev bundle"
    "$ROOT/scripts/e2e-app.sh" --redeploy-only || fail "build/deploy failed"
fi
[ -d "$APP" ] || fail "no app bundle at $APP; run without --no-build first, or build one with scripts/run_app.sh --build-only and pass --app"


# Before any launch. The home does not redirect preferences, so a custom
# Output Folder in the dev app's domain would take the recordings out of it:
# refuse. Read with read_dev_default_effective, which knows where the dev
# app's preferences really are (the container redirect in bundle-ids.sh).
OUTPUT_FOLDER_HINT="Clear the custom Output Folder in the dev app's Settings, then run the lane again"
[ -z "$(read_dev_default_effective "$DEV_BUNDLE_ID" "$(dev_container_plist)" customOutputDirBookmark)" ] \
    || fail "the dev app's preferences carry a custom Output Folder, which the lane's app would write its recordings into instead of its own home. $OUTPUT_FOLDER_HINT"
# A terminology rules file selected in the dev app's preferences is pinned
# away (bt_lane_settings), but a stale bookmark to one is re-selected at
# launch, and the app then writes the file's path back into those
# preferences, which are the host's. Refuse rather than rely on the pin alone.
[ -z "$(read_dev_default_effective "$DEV_BUNDLE_ID" "$(dev_container_plist)" terminologyRulesFileBookmark)" ] \
    || fail "the dev app's preferences carry a terminology rules file, which the lane's app could select again and write back into them. Clear the terminology rules file in the dev app's Settings, then run the lane again"
# Nothing is downloaded: Parakeet's model must already be in the host's cache,
# which the home links in. A missing one would be fetched into the host's
# real cache through that link.
HOST_MODELS="$HOME/Library/Application Support/FluidAudio"
PARAKEET_MODEL="$HOST_MODELS/Models/parakeet-tdt-0.6b-v3"
missing="$(bt_parakeet_cache_missing "$PARAKEET_MODEL")"
[ -z "$missing" ] \
    || fail "Parakeet's model in this host's cache ($PARAKEET_MODEL) is not complete ($(tr '\n' ' ' <<<"$missing")), and the lane downloads nothing. Run the dev app once with Parakeet selected so it fetches the model, then run the lane again"
# Homes earlier runs left behind, hours old (bt_sweep_old_homes). It asks
# again whether a dev app runs right before it removes anything: one started
# since the check at the top could write into a home.
bt_sweep_old_homes "$APP_HOME_PARENT" "$APP_HOME_STEM" | while IFS= read -r line; do log "$line"; done

# make_app_home: the app's own home (see the header). Empty but for the folders
# Foundation resolves into it and a link to the host's FluidAudio model cache
# (Parakeet), a download of gigabytes, not user data; removing the home
# removes the link, never what it points at.
make_app_home() {
    APP_HOME="$(bt_make_home "$APP_HOME_PARENT" "$APP_HOME_STEM")" || fail "could not make the app's home"
    local data="$APP_HOME/Library/Application Support"
    mkdir -p "$data/MeetingTranscriber" "$APP_HOME/Downloads"
    ln -s "$HOST_MODELS" "$data/FluidAudio"
    # shellcheck disable=SC2034 # read by the RPC helpers in lib/e2e-helpers.sh
    RPC_TOKEN_FILE="$data/MeetingTranscriber/.rpc-token"
    log "app home $APP_HOME"
}

# launch_app <recordOnly>: (re)start the app with the lane's settings.
launch_app() {
    quit_app || fail "could not quit the running dev app"
    APP_LAUNCHED=true
    RPC_TOKEN=""
    [ -n "$APP_HOME" ] || make_app_home
    # The settings the results depend on (bt_lane_settings has why each).
    local settings=()
    while IFS= read -r line; do settings+=("$line"); done < <(bt_lane_settings "$1" "$BT_UID")
    local env=(--env MEETINGTRANSCRIBER_DEBUG_RPC=1 --env CFFIXED_USER_HOME="$APP_HOME")
    if ! launch_dev_app "$APP" "${env[@]}" -- "${settings[@]}"; then
        # `open` right after the quit has once answered -600 (no such
        # process) on a relaunch, in about a dozen launches; one more after a
        # pause. Any other launch failure is final.
        case "$E2E_LAUNCH_ERR" in *"could not launch"*) ;; *) fail "launching $APP: $E2E_LAUNCH_ERR" ;; esac
        log "WARNING: \`open\` failed right after the quit; launching once more in 5s"
        sleep 5
        launch_dev_app "$APP" "${env[@]}" -- "${settings[@]}" \
            || fail "launching $APP: $E2E_LAUNCH_ERR"
    fi
    LAUNCH_RECORD_ONLY="$1"
    OUTPUT_DIR="$(state_query '.settings.output.directory // ""')" || fail "$(state_why $? "the app's output folder")"
    [ -n "$OUTPUT_DIR" ] || fail "the app reports no output folder: the dev app's preferences carry a custom Output Folder that does not resolve. $OUTPUT_FOLDER_HINT"
    # The home decides the output folder, unless the host's preferences, which
    # the home does not redirect, carry a custom Output Folder.
    [ "${OUTPUT_DIR%/}" = "$APP_HOME/Downloads/MeetingTranscriber" ] \
        || fail "the app writes to '$OUTPUT_DIR', not into its own home: the dev app's preferences carry a custom Output Folder. $OUTPUT_FOLDER_HINT"
    RECORDINGS_DIR="$OUTPUT_DIR/recordings"
    log "app up (recordOnly=$1), output in $OUTPUT_DIR"
}
LAUNCH_RECORD_ONLY=""
ensure_app() { [ "$LAUNCH_RECORD_ONLY" = "$1" ] || launch_app "$1"; }

# --- recording steps ---------------------------------------------------------------

record() {
    local action="$1" body code
    body="$TMP/record.json"
    if [ "$action" = start ]; then
        # The sidecars there are before this recording, for await_mic_track.
        ls -1 "$RECORDINGS_DIR" 2>/dev/null >"$TMP/sidecars-before" || : >"$TMP/sidecars-before"
    fi
    code="$(curl --silent --max-time 40 -o "$body" -w '%{http_code}' -X POST \
        --header "Authorization: Bearer $RPC_TOKEN" --header "Content-Type: application/json" \
        --data "{\"action\":\"$action\"}" "$RPC_BASE/v1/record" 2>/dev/null)" || true
    [ "$code" = 200 ] || fail "POST /v1/record $action answered ${code:-nothing}: $(head -c 300 "$body" 2>/dev/null)"
    if [ "$action" = start ]; then
        jq -e '.recording == true' "$body" >/dev/null || fail "POST /v1/record start answered 200 without a recording: $(cat "$body")"
    fi
}

# Whether the last /state read has the microphone at the tone's level.
# shellcheck disable=SC2016 # $min is jq's
mic_hears_tone() { state_is '(.channelHealth.micLevelDBFS // -999) > $min' --argjson min "$TONE_DBFS_MIN"; }

# The board reports its audio link and the app hears it: the lane's proof that
# the recording is on the headset and not on another microphone. While the
# board plays the clip (clip and gap scenarios), only the board's half and
# buffers arriving.
_link_open() {
    bt_cmd status >/dev/null 2>&1 || return 1
    [ "$(bt_status_field "$BT_STATUS" sco || true)" = msbc ] || return 1
    state_read 2>/dev/null || return 1
    if [ "$1" = tone ]; then
        mic_hears_tone
    else
        state_is '(.channelHealth.micSecondsSinceLastBuffer // 99) < 2'
    fi
}
await_link() {
    poll_until "$LINK_TIMEOUT_S" 1 _link_open "$1" \
        || fail "within ${LINK_TIMEOUT_S}s of the recording start the headset's audio link did not open, or the app did not hear it (board: sco=$(bt_status_field "${BT_STATUS:-}" sco || echo '?'); app: $(jq -c '.channelHealth | {micLevelDBFS, micSecondsSinceLastBuffer, micFault}' <<<"${STATE_BODY:-null}" 2>/dev/null)). Check that the app took the headset as its microphone (settings.recording.micDeviceUID) and has the Microphone grant"
}

# await_mic_track <scenario>: the sidecar of the record-only recording started
# last, the one new since its start (record), and its microphone track into
# MIC_TRACK, which must be in the app's own home. The track stays there and
# never goes into the evidence: no audio is uploaded.
await_mic_track() {
    local sidecar="" deadline=$(( $(date +%s) + 30 ))
    TRACK_LENGTH_ERROR=""
    while [ -z "$sidecar" ]; do
        sidecar="$(bt_new_sidecar "$RECORDINGS_DIR" "$TMP/sidecars-before")" \
            || fail "more than one new recording sidecar in $RECORDINGS_DIR since the recording started; in the lane's own home that cannot be one recording"
        [ -n "$sidecar" ] && break
        [ "$(date +%s)" -lt "$deadline" ] || fail "no sidecar of the lane's recording appeared in $RECORDINGS_DIR within 30s of the stop"
        sleep 1
    done
    MIC_TRACK="$RECORDINGS_DIR/$(jq -r '.files.mic // empty' "$sidecar")"
    [ -f "$MIC_TRACK" ] || fail "the sidecar $sidecar names no microphone track that exists"
    log "microphone track: $MIC_TRACK"
    bt_path_inside "$MIC_TRACK" "$APP_HOME" \
        || fail "the microphone track $MIC_TRACK is not inside the app's own home $APP_HOME"
    # The track must last as long as the recording did: the capture keeps it
    # aligned to wall-clock time. Samples of another rate written as the
    # track's own would stretch it, which is what to look for when not.
    local track_s wall_s
    track_s="$(python3 -I -c 'import sys, wave; w = wave.open(sys.argv[1]); print("%.1f" % (w.getnframes() / w.getframerate()))' "$MIC_TRACK")"
    wall_s="$(jq -r '(.stoppedAt | fromdateiso8601) - (.startedAt | fromdateiso8601)' "$sidecar")"
    log "[$1] microphone track ${track_s}s for a recording of ${wall_s}s"
    awk -v t="$track_s" -v w="$wall_s" 'BEGIN { exit !(t - w <= 3 && w - t <= 3) }' \
        || TRACK_LENGTH_ERROR="the microphone track lasts ${track_s}s, but the recording ran ${wall_s}s (start and stop in whole seconds)"
}

seconds_between() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.2f", b - a }'; }

# save_app_evidence <scenario> <since>: into the evidence, built from an
# allowlist as e2e_redact_state does (the evidence is uploaded from CI):
# the app's channel health, the titles and times of its notices, and the
# number of its microphone log lines before and after <since> (epoch) with
# the number that say it gave up. No log text, no device names or ids.
save_app_evidence() {
    local since_s=$(( $(date +%s) - LANE_STARTED + 30 ))
    if state_read 2>/dev/null; then
        jq '{watchState, channelHealth: (.channelHealth // {} | with_entries(select(.key | test("^(mic|app|recording)")))),
             notifications: [(.notifications // [])[] | {title, postedAt, posted}]}' \
            <<<"$STATE_BODY" >"$EVIDENCE/$1-state.json" || true
    fi
    local answered=false
    if rpc_read "/log?since=$since_s&limit=5000" 2>/dev/null; then answered=true; fi
    if [ "$answered" = true ] && [ "$RPC_STATUS" = 200 ]; then
        jq --argjson after "$2" '[.entries[] | select(.message | test("^Mic"))
            | {after: ((.date | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) >= $after),
               gaveUp: (.message | test("giving up|gave up|give up"; "i"))}]
            | {micLines: length, micLinesAfter: (map(select(.after)) | length), giveUpLines: (map(select(.gaveUp)) | length)}' \
            <<<"$RPC_BODY" >"$EVIDENCE/$1-log.json" || true
    else
        # Why there are no counts, without the body: the status says enough.
        local why="no answer"
        [ "$answered" = false ] || why="$RPC_STATUS"
        jq -n --arg why "$why" '{logUnread: $why}' >"$EVIDENCE/$1-log.json" || true
    fi
    log "[$1] redacted app state and microphone log counts kept as $1-state.json and $1-log.json"
}

# assert_track_length <scenario>: fail on what await_mic_track found about the
# track's length. Separate, so a scenario reads its track first.
assert_track_length() {
    [ -z "$TRACK_LENGTH_ERROR" ] || fail "[$1] $TRACK_LENGTH_ERROR"
}

# assert_mic_never_gave_up <scenario>: the app's own log since the lane
# started, for a microphone that gave up (bt_log_give_up_check). Call it
# after the check for a "Capture Channel Lost" notice: where the app cannot
# read its own log, that notice is the one witness left, and this only says so.
assert_mic_never_gave_up() {
    local since=$(( $(date +%s) - LANE_STARTED + 30 ))
    rpc_read "/log?since=$since&limit=5000" || fail "$(rpc_why $? "/log" "reading the app's log")"
    # The lines themselves only off CI: the job log is public there.
    if [ "$RPC_STATUS" = 200 ] && [ "${GITHUB_ACTIONS:-}" != "true" ]; then
        jq -r '.entries[] | select(.message | test("^Mic")) | "    \(.date) \(.message)"' <<<"$RPC_BODY" 2>/dev/null | tail -40 || true
    fi
    bt_log_give_up_check "$1" "$RPC_STATUS" "$RPC_BODY"
}

# start_clip_recording and await_clip_end: scripts/lib/bt-headset.sh.

# --- scenarios -----------------------------------------------------------------

LANE_STARTED="$(date +%s)"

scenario_clip() {
    log "[clip] reference: the app's transcript of the fixture file"
    ensure_app false
    # The transcripts stay in the temporary folder: the evidence is uploaded,
    # and a transcript is spoken text. Only the verdict line goes there.
    local ref="$TMP/clip-reference.txt" hyp="$TMP/clip-headset.txt" body="$TMP/transcribe.json" code
    code="$(curl --silent --max-time $(( PIPELINE_TIMEOUT_S + 30 )) -o "$body" -w '%{http_code}' -X POST \
        --header "Authorization: Bearer $RPC_TOKEN" --header "Content-Type: application/json" \
        --data "$(jq -cn --arg p "$FIXTURE" --argjson w "$PIPELINE_TIMEOUT_S" '{path: $p, maxWaitSeconds: $w}')" \
        "$RPC_BASE/v1/transcribe?include=transcript" 2>/dev/null)" || true
    if [ "$code" != 200 ] || ! jq -e '.state == "done"' "$body" >/dev/null; then
        fail "[clip] transcribing the fixture file answered ${code:-nothing}: $(head -c 300 "$body")"
    fi
    jq -r '.transcript // ""' "$body" >"$ref"
    bt_path_inside "$(jq -r '.transcriptPath // ""' "$body")" "$APP_HOME" \
        || fail "[clip] the reference transcript $(jq -r '.transcriptPath // ""' "$body") is not inside the app's own home $APP_HOME"
    [ "$(wc -w <"$ref")" -ge 50 ] || fail "[clip] the reference transcript of the 49.8 s fixture holds $(wc -w <"$ref" | tr -d ' ') words, not a transcript of it"

    local pre_job
    pre_job="$(state_query '.lastJob.jobID // ""')" || fail "$(state_why $? "the last job before the recording")"
    start_clip_recording clip
    await_clip_end clip
    record stop

    local job="" state=""
    # The home is fresh, so its queue holds the reference job and this one.
    # shellcheck disable=SC2329 # called by poll_state
    _clip_job_terminal() {
        job="$(jq -r '.lastJob.jobID // ""' <<<"$STATE_BODY")"
        state="$(jq -r '.lastJob.state // ""' <<<"$STATE_BODY")"
        [ -n "$job" ] && [ "$job" != "$pre_job" ] && { [ "$state" = "done" ] || [ "$state" = error ]; }
    }
    poll_state --each assert_app_alive --judge-deadline-read "$PIPELINE_TIMEOUT_S" 3 _clip_job_terminal \
        || fail "$(state_why $? "[clip] the recording's job reaching done within ${PIPELINE_TIMEOUT_S}s")"
    bt_path_inside "$(jq -r '.lastJob.transcriptPath // ""' <<<"$STATE_BODY")" "$APP_HOME" \
        || fail "[clip] the recording's transcript $(jq -r '.lastJob.transcriptPath // ""' <<<"$STATE_BODY") is not inside the app's own home $APP_HOME"
    [ "$state" = "done" ] || fail "[clip] the recording's job ended $state: $(jq -r '.lastJob.error // ""' <<<"$STATE_BODY")"
    rpc_read "/v1/jobs/$job?include=transcript" || fail "$(rpc_why $? "/v1/jobs/$job" "reading the recording's transcript")"
    jq -r '.transcript // ""' <<<"$RPC_BODY" >"$hyp"
    [ "$(wc -w <"$hyp")" -ge 20 ] || fail "[clip] the recording's job is done, but its transcript holds $(wc -w <"$hyp" | tr -d ' ') words"

    local verdict rc=0
    if [ "$MEASURE" = true ]; then
        verdict="$(python3 -I "$ROOT/scripts/lib/transcript_wer.py" "$ref" "$hyp")" || rc=$?
    else
        verdict="$(python3 -I "$ROOT/scripts/lib/transcript_wer.py" "$ref" "$hyp" --max-wer "$MAX_WER")" || rc=$?
    fi
    log "[clip] $verdict (limit wer $MAX_WER)"
    echo "$verdict" >"$EVIDENCE/clip.txt"
    [ "$rc" -eq 0 ] || fail "[clip] the transcript of the headset recording is too far from the fixture's: $verdict"
    echo "MEASURED clip $verdict"
    log "[clip] PASS"
}

scenario_reset() {
    ensure_app true
    bt_restore_console || fail "[reset] the board's console did not answer"
    local t_marker t_reset t_back offset waited
    record start
    await_link tone
    sleep 3
    bt_cmd "tone 440" >/dev/null || fail "[reset] tone 440 was not answered"
    t_marker="$BT_ANSWERED_AT"
    sleep 4
    bt_reset || fail "[reset] the reset over the serial port failed"
    # The console script pulls the reset line and exits right after.
    t_reset="$(bt_now)"
    offset="$(seconds_between "$t_marker" "$t_reset")"
    log "[reset] board reset ${offset}s after the marker; waiting up to ${RESET_WAIT_S}s for the tone in the app"
    # The board's own console says 1000 Hz again from its boot; whether the
    # app hears it is the question, read from /state and then from the track.
    sleep 2
    # shellcheck disable=SC2329 # called by poll_until
    _tone_back() {
        state_read 2>/dev/null || return 1
        state_is '.watchState == "recording"' || fail "[reset] the recording stopped after the reset (watchState=$(jq -r '.watchState' <<<"$STATE_BODY"))"
        # The level alone is no proof: a fallback microphone in a room has
        # reached it (seen once). The board's audio link open again is the
        # half only the headset can give.
        mic_hears_tone || return 1
        bt_cmd status >/dev/null 2>&1 && [ "$(bt_status_field "$BT_STATUS" sco || true)" = msbc ]
    }
    # Not back in time: the recording is still stopped and its track read, so
    # the evidence shows what the app recorded instead of the headset.
    local back=false board=""
    if poll_until "$RESET_WAIT_S" 1 _tone_back; then
        back=true
        t_back="$(bt_now)"
        waited="$(seconds_between "$t_reset" "$t_back")"
        log "[reset] the app hears the tone again ${waited}s after the reset"
        # A tail long enough to show the tone holds.
        sleep 8
    else
        if bt_cmd status >/dev/null 2>&1; then
            board="$BT_STATUS"
        else
            # No answer: whether the board is back cannot be told. Stop the
            # recording, keep the evidence, and fail.
            save_app_evidence reset "${t_reset%.*}"
            record stop
            fail "[reset] the tone did not come back to the app within ${RESET_WAIT_S}s of the reset, and the board does not answer on its console, so whether it is back cannot be told"
        fi
        log "[reset] the tone is not back in the app ${RESET_WAIT_S}s after the reset (app: $(jq -c '.channelHealth | {micLevelDBFS, micSecondsSinceLastBuffer, micFault}' <<<"${STATE_BODY:-null}" 2>/dev/null); board: $board)"
    fi
    save_app_evidence reset "${t_reset%.*}"
    rpc_read /v1/record || fail "$(rpc_why $? /v1/record "whether the recording still runs")"
    rpc_is '.recording == true' || fail "[reset] the microphone recording is no longer running: $RPC_BODY"
    record stop
    await_mic_track reset
    if [ "$back" = false ]; then
        python3 -I "$ROOT/scripts/lib/tone_track.py" "$MIC_TRACK" | tee "$EVIDENCE/reset.txt" || true
        # Which side did not come back: the board, or the app with the board
        # back on its link and the hands-free connection up.
        if [ "$(bt_reset_failure_kind "$board")" != board-back ]; then
            fail "[reset] the board did not come back after the reset (link and hands-free connection not both up): $board"
        fi
        fail "[reset] the app did not return to the headset: the tone did not come back to the app within ${RESET_WAIT_S}s of the reset, while the board reports: $board. ${TRACK_LENGTH_ERROR:+Also: $TRACK_LENGTH_ERROR. }(Track runs above, app state and log counts in the evidence.)"
    fi

    local args=(--check recovery --expect-offset "$offset" --offset-tolerance 1.0 --min-tail 5)
    if [ "$MEASURE" = true ]; then args+=(--max-gap 1e9); else args+=(--max-gap "$RESET_MAX_GAP_S"); fi
    python3 -I "$ROOT/scripts/lib/tone_track.py" "$MIC_TRACK" "${args[@]}" | tee "$EVIDENCE/reset.txt" | grep -v '^  ' \
        || fail "[reset] the microphone track does not show the reset and the recovery as expected (runs above)"
    echo "MEASURED reset $(grep '^tone back' "$EVIDENCE/reset.txt")"
    assert_track_length reset
    state_query . >/dev/null || fail "$(state_why $? "[reset] the channel health after the recording")"
    # The notice is the witness of a give-up that needs no log store. It
    # misses one in the last ~100 ms before `record stop`: the health poll
    # runs every 100 ms and skips once the recorder is gone. It also covers
    # the first start timing out, whose log line the give-up lines below
    # never match.
    [ "$(jq '[.notifications[]? | select(.title == "Capture Channel Lost")] | length' <<<"$STATE_BODY")" = 0 ] \
        || fail "[reset] the app told the user the microphone was lost: $(jq -c '[.notifications[]? | select(.title == "Capture Channel Lost")]' <<<"$STATE_BODY")"
    assert_mic_never_gave_up reset
    log "[reset] PASS"
}

scenario_gap() {
    ensure_app true
    # Where a stop can be judged, and the one recording with its gap:
    # scripts/lib/bt-headset.sh, from bt_gap_targets on. bt_gap_run must stay
    # a plain statement here and up the call chain (it refuses to run inside
    # a condition, where errexit would not hold in the attempt).
    bt_gap_targets || fail "[gap] could not read where the fixture can be judged"
    bt_gap_run bt_gap_attempt
    local verdict
    if verdict="$(bt_gap_verdict "$BT_GAP_RESULT")"; then log "$verdict"; else fail "$verdict"; fi
}

scenario_a2dp() {
    if [ "$HAS_A2DP" = false ]; then
        bt_skip a2dp "$(bt_a2dp_missing)" || return 0
    fi
    ensure_app true
    bt_restore_console || fail "[a2dp] the board's console did not answer"
    # The board keeps voice_fail until it restarts: one from this scenario
    # would otherwise surface in the next as its own.
    bt_link_watch_start || fail "[a2dp] the board's status was not answered"
    local out_uid="${BT_UID%:input}:output" player link_problem
    "$AD" set-default-output --uid "$out_uid" >/dev/null 2> >(bt_mask >&2) \
        || fail "[a2dp] could not make the headset ($out_uid) the default output"
    afplay "$FIXTURE" &
    player=$!
    AFPLAY_PID="$player"
    # shellcheck disable=SC2329 # called by poll_until
    _a2dp_streaming() { bt_cmd status >/dev/null 2>&1 && [ "$(bt_status_field "$BT_STATUS" a2dp || true)" = streaming ]; }
    poll_until 15 1 _a2dp_streaming || { kill "$player" 2>/dev/null; fail "[a2dp] the board does not report A2DP streaming while the Mac plays to it: $BT_STATUS"; }
    log "[a2dp] the Mac plays to the board over A2DP; starting the recording"
    record start
    await_link tone
    sleep 5
    record stop
    kill "$player" 2>/dev/null || true
    AFPLAY_PID=""
    restore_default_devices
    bt_cmd status >/dev/null || fail "[a2dp] the board's status was not answered"
    # Not run on hardware yet: the board's firmware has no A2DP sink, so this
    # scenario skips. One new link is allowed, as for the clip scenarios.
    if link_problem="$(bt_link_problem "$BT_SCO_BASE")"; then fail "[a2dp] $link_problem"; fi
    await_mic_track a2dp
    python3 -I "$ROOT/scripts/lib/tone_track.py" "$MIC_TRACK" | tee "$EVIDENCE/a2dp.txt" | grep -v '^  ' || true
    awk '$3 == "tone:1000" { s += $2 - $1 } END { exit !(s >= 3) }' "$EVIDENCE/a2dp.txt" \
        || fail "[a2dp] after the switch from A2DP the microphone track carries less than 3 s of the tone"
    assert_track_length a2dp
    log "[a2dp] PASS"
}

for scenario in $SCENARIOS; do
    # shellcheck disable=SC2034 # read by bt_status_seen
    BT_POLL_LABEL="$scenario"
    "scenario_$scenario"
    bt_restore_console || fail "the board's console did not answer after the $scenario scenario"
done
if final="$(bt_final_line "$SCENARIOS" "$BT_SKIPPED")"; then log "$final"; else fail "$final"; fi
