#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app: the menu bar icon goes on
# animating while the app's menu is open, during a recording, and stands still
# for a static badge.
#
# The icon is judged by screenshots of the status item's own frame
# (gui-drive.swift status-frame), counted by scripts/lib/count_distinct_images.py.
# Whether the menu is on screen is read from the window list
# (gui-drive.swift wait-menu), not from the AX tree, which holds the menu's
# items while it is closed too.
#
# Counter-tests: the closed menu shows first that the captures can see frames
# at all, and the static badge at the end that they do not see movement where
# there is none. A build from before the icon was animated with the menu open
# must fail the "menu open" captures and pass the closed ones.
#
# Smoke check only: opening and closing the menu many times and the "no crash"
# step at the end. The app once crashed with its menu open (issue #451), but
# nobody has reproduced that on demand, so no build is known to fail them, and
# their pass says little about that crash.
#
# Made for a throwaway VM (scripts/vm/run-gui-e2e.sh --lane menu-icon): it
# routes the output into BlackHole, the guest's microphone, plays speech there
# and records it. It leaves its captures in the temporary folder. Full
# screenshots with the menu open go to $EVIDENCE, which the VM runner copies
# out.
#
# Not covered: a real mouse click (the menu is opened with an AX press), the
# highlight of a menu item under the pointer, and the look of the tint.
#
# Usage: bash scripts/e2e-menu-icon-scenario.sh [--bundle-id ID] [--cycles N]
#   --cycles N  how often the menu is opened and closed (default 30)
#
# Exit: 0 all checks passed, 1 a check failed, 2 usage, 3 the host lacks the
# Accessibility grant, 4 nothing failed, but a check could not decide.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID" CYCLES=30
while [ $# -gt 0 ]; do
    case "$1" in
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        --cycles) CYCLES="$2"; shift ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done

# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"
EVIDENCE="${EVIDENCE:-/tmp/mt-e2e-evidence}"
WORK="$(mktemp -d)"
SPEECH="$WORK/speech.wav"
# shellcheck disable=SC2034  # read by start_mic_recording
RECORDINGS="$HOME/Library/Application Support/MeetingTranscriber/recordings"
PLAYER_PID=""
# Set when a check could not decide; the run then does not count as passed.
INCONCLUSIVE=""
# MenuBarIcon.frameCount: an animated badge has this many pictures.
FRAME_COUNT=6
# An animation has to show at least this many of them, so one redraw, or one
# change beside the icon, does not pass for one.
MOVING=3
# The pauses between captures, repeated until there are CAPTURES of them.
# Uneven on purpose: at an even pace a slow capture can land on the same two
# frames again and again (0.4 s a frame, 2.4 s a round). Computed, with a
# capture itself taking up to 1.5 s: at least MOVING pictures from any start.
PAUSES=(0.05 0.25 0.45 0.65) CAPTURES=16
mkdir -p "$EVIDENCE"

# 15 minutes of speech, so the silent-track tint stays off the icon.
python3 -c '
import sys, wave
with wave.open(sys.argv[1], "rb") as r:
    p = r.getparams(); f = r.readframes(p.nframes)
with wave.open(sys.argv[2], "wb") as w:
    w.setparams(p)
    for _ in range(900 * p.framerate // p.nframes + 1):
        w.writeframes(f)
' "$ROOT/app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav" "$SPEECH"

close_menu() { gd cancel-menu >/dev/null; gd wait-menu --gone --timeout 5 >/dev/null; }
restore() {
    close_menu >/dev/null 2>&1 || true
    [ -z "$PLAYER_PID" ] || kill "$PLAYER_PID" 2>/dev/null || true
    if [ "$(jstate .isManualRecording 2>/dev/null)" = true ]; then
        rpc_json POST /v1/record '{"action":"stop"}' >/dev/null 2>&1 || true
    fi
    restore_output
}
trap restore EXIT
# From here a failed call is a failed check, not the end of the run.
set +e

# The press may get no answer before the menu closes again, so it runs in the
# background and the window list says what happened.
open_menu() {
    gd menubar >/dev/null 2>&1 &
    gd wait-menu --timeout 10 >/dev/null
}
menu_is_open() { gd wait-menu --timeout 0 >/dev/null; }

app_pid() { gd windows | sed -n 's/^pid=//p'; }

# shots NAME: CAPTURES screenshots of the status item; prints their pace.
shots() {
    local rect i from
    rect="$(gd status-frame | sed -n 's/^frame=//p')"
    [ -n "$rect" ] || { echo "  no frame for the status item"; return 1; }
    mkdir -p "$WORK/$1"
    from="$(now)"
    for ((i = 0; i < CAPTURES; i++)); do
        screencapture -x -R "$rect" "$WORK/$1/$((100 + i)).png" || return 1
        sleep "${PAUSES[i % ${#PAUSES[@]}]}"
    done
    awk -v s="$(elapsed "$from")" -v n="$CAPTURES" 'BEGIN { printf "  %d captures, one every %.2f s\n", n, s / n }'
}
# distinct NAME...: how many pictures the shots of those names show, or
# nothing when they cannot be read.
distinct() {
    local name files=()
    for name in "$@"; do files+=("$WORK/$name"/*.png); done
    python3 "$ROOT/scripts/lib/count_distinct_images.py" "${files[@]}" | sed -n 's/^distinct=\([0-9]*\) .*/\1/p'
}
# expect_moving NAME WHAT
expect_moving() {
    local n=""
    shots "$1" && n="$(distinct "$1")"
    [ "${n:-0}" -ge "$MOVING" ] && pass "$2: $n pictures in $CAPTURES captures" \
        || fail "$2: ${n:-no} pictures in $CAPTURES captures, expected at least $MOVING"
}

preflight
PID0="$(app_pid)"
touch "$WORK/start"
gd wait-menu --gone --timeout 0 >/dev/null && pass "the menu is closed" || fail "a menu is open already"

step "record from the microphone"
route_output_to_blackhole
afplay "$SPEECH" &
PLAYER_PID=$!
start_mic_recording "$WORK/mark" && pass "recording stem $STEM"
await_state .badge recording 20 && pass "badge recording" || fail "no recording badge"

step "menu closed: the captures see the animation"
expect_moving closed "closed"

step "menu open: the icon goes on"
open_menu && pass "the menu is on screen" || fail "the menu did not open"
# Lets the item's highlight fade in, which is not movement of the icon.
# Nothing reports its end.
sleep 1
screencapture -x "$EVIDENCE/menu-open.png"
expect_moving open "open"
menu_is_open && pass "the menu stayed open meanwhile" || fail "the menu closed during the captures"

step "menu open: mute the microphone"
rpc_json POST /v1/mic-mute '{"muted":true}' >/dev/null
[ "$(rpc GET /v1/mic-mute | jq -r .muted)" = true ] && pass "muted" || fail "the microphone is not muted"
# For the redraw that adds the strike, so no capture still shows the icon
# without it.
sleep 1
screencapture -x "$EVIDENCE/menu-open-muted.png"
expect_moving muted "open and muted"
# Counted together, a muted picture that looks like an unmuted one is missing
# from the sum. A full sum proves the strike only when the unmuted round saw
# every frame: without a strike, two rounds that caught different frames add up
# as well.
plain="$(distinct open)" muted="$(distinct muted)" both="$(distinct open muted)"
if [ -z "$plain" ] || [ -z "$muted" ] || [ "$both" != $((plain + muted)) ]; then
    fail "unmuted ${plain:-?} and muted ${muted:-?} pictures make ${both:-?} together, expected their sum"
elif [ "$plain" -eq "$FRAME_COUNT" ]; then
    pass "the strike shows: none of $muted muted pictures looks like one of the $plain unmuted"
else
    INCONCLUSIVE="the strike: the unmuted round shows $plain pictures, not the $FRAME_COUNT of the animation"
    echo "INCONCLUSIVE $INCONCLUSIVE"
fi
menu_is_open && pass "the menu stayed open meanwhile" || fail "the menu closed during the captures"
rpc_json POST /v1/mic-mute '{"muted":false}' >/dev/null
close_menu && pass "the menu closed" || fail "the menu did not close"

step "smoke check: open and close the menu $CYCLES times"
opened=0 closed=0
for ((i = 0; i < CYCLES; i++)); do
    open_menu && opened=$((opened + 1))
    # 0.3 to 0.7 s, so the frames meet the open menu at different moments.
    sleep "0.$((3 + i % 5))"
    close_menu && closed=$((closed + 1))
done
[ "$opened" -eq "$CYCLES" ] && [ "$closed" -eq "$CYCLES" ] && pass "opened and closed $opened times" \
    || fail "opened $opened and closed $closed of $CYCLES times"
await_state .badge recording 5 && pass "still recording" || fail "no longer recording"

step "menu open: stop the recording"
open_menu && pass "the menu is on screen" || fail "the menu did not open"
rpc_json POST /v1/record '{"action":"stop"}' >/dev/null
await_state .isManualRecording false 30 && pass "stopped with the menu open" || fail "did not stop"
kill "$PLAYER_PID" 2>/dev/null
PLAYER_PID=""
# The recording is processed now, under further animated badges; a naming
# question would hold it, so it is skipped.
badge_is_static() {
    skip_pending_naming
    state_matches '.badge != null and (.badge | IN("recording", "transcribing", "diarizing", "processing") | not)'
}
POLL_INTERVAL=1 poll 600 "a static badge" badge_is_static && pass "static badge $(jstate .badge)" \
    || fail "the badge stays $(jstate .badge)"

step "menu open: a static badge stands still"
# The badge may still change (a finished job makes way), so a round counts
# only when it was the same before and after.
still=""
for round in 1 2 3; do
    before="$(jstate .badge)"
    shots "static$round" || break
    if [ -n "$before" ] && [ "$(jstate .badge)" = "$before" ]; then
        still="$(distinct "static$round")"
        break
    fi
done
[ "$still" = 1 ] && pass "one picture in $CAPTURES captures ($before)" \
    || fail "${still:-no} pictures in $CAPTURES captures, expected 1"
menu_is_open && pass "the menu stayed open meanwhile" || fail "the menu closed during the captures"
close_menu && pass "the menu closed" || fail "the menu did not close"

step "smoke check: no crash"
[ -n "$PID0" ] && [ "$(app_pid)" = "$PID0" ] && pass "the same process ($PID0)" \
    || fail "the app is process '$(app_pid)', was '$PID0'"
reports="$(find "$HOME/Library/Logs/DiagnosticReports" -name 'MeetingTranscriber*.ips' -newer "$WORK/start" 2>/dev/null)"
if [ -z "$reports" ]; then
    pass "no crash report"
else
    fail "crash reports: $reports"
    while IFS= read -r report; do cp "$report" "$EVIDENCE/"; done <<<"$reports"
fi

if [ "$FAILS" -eq 0 ] && [ -n "$INCONCLUSIVE" ]; then
    step "summary"
    echo "INCONCLUSIVE, not a pass: $INCONCLUSIVE; run it again"
    exit 4
fi
summary
