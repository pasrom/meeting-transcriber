#!/bin/bash
# Regression test for the Bluetooth headset lane's shell helpers in
# scripts/lib/bt-headset.sh: the console reply parsing, the gap decision, the
# pairing guards, the app's home and the model check. No board, no Bluetooth: the console script and blueutil are
# stand-ins. The track and transcript readers are tested by
# test_bt_headset_tracks.sh.
#
# What the parsing must get right is the failure the lane met on the real
# serial line: the port replays old output, one line dozens of times, and the
# headset's console script takes the first `cmd: ` line it reads as the answer,
# so a replayed answer to another command must not count as this one's.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/e2e-helpers.sh
source "$ROOT/scripts/lib/e2e-helpers.sh"
# shellcheck source=../lib/bt-headset.sh
source "$ROOT/scripts/lib/bt-headset.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-bt-headset-helpers.XXXXXX")"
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

# --- bt_parse_reply ----------------------------------------------------------

STATUS_LINE='status: bond=yes peer=AA:BB link=up slc=up page=none auth_failures=0 sco=msbc rate=16000 tone=1000 amp=8000 mute=0 gap=0 tx=0 fill=0 nobuf=0 tx_err=0 clip=ab12 clip_frames=6635 play=tone sent=0 underruns=0'

got="$(printf 'cmd: ok play clip\n' | bt_parse_reply "play clip")" && [ "$got" = "cmd: ok play clip" ] \
    && ok parse_plain_answer || bad parse_plain_answer "got '$got'"

got="$(printf 'cmd: ok status\n%s\n' "$STATUS_LINE" | bt_parse_reply status)" \
    && [ "$got" = "cmd: ok status"$'\n'"$STATUS_LINE" ] \
    && ok parse_status_with_its_line || bad parse_status_with_its_line "got '$got'"

# The replay: an old answer repeated forty times, then nothing for this command.
replay="$(for _ in $(seq 1 40); do echo 'cmd: ok status'; done)"
if got="$(bt_parse_reply "gap 3000" <<<"$replay")"; then
    bad replayed_answer_to_another_command_is_no_answer "took '$got'"
else
    ok replayed_answer_to_another_command_is_no_answer
fi

# The same replay ahead of the real answer: the real one counts, once.
got="$(printf '%s\ncmd: ok gap 3000\ncmd: ok gap 3000\n' "$replay" | bt_parse_reply "gap 3000")" \
    && [ "$got" = "cmd: ok gap 3000" ] \
    && ok real_answer_after_a_replay_counts_once || bad real_answer_after_a_replay_counts_once "got '$got'"

# A status answer whose own line arrives repeated, with CR line ends.
got="$(printf 'cmd: ok status\r\n%s\r\n%s\r\n' "$STATUS_LINE" "$STATUS_LINE" | bt_parse_reply status)" \
    && [ "$(tail -1 <<<"$got")" = "$STATUS_LINE" ] && [ "$(wc -l <<<"$got" | tr -d ' ')" = 2 ] \
    && ok repeated_status_line_read_once || bad repeated_status_line_read_once "got '$got'"

# A status answer without its line is not an answer.
if bt_parse_reply status <<<"cmd: ok status" >/dev/null; then
    bad status_without_its_line_is_no_answer "accepted"
else
    ok status_without_its_line_is_no_answer
fi
if bt_parse_reply "tone 9000" <<<"cmd: error -22 tone 9000" >/dev/null; then
    bad error_answer_is_no_answer "accepted"
else
    ok error_answer_is_no_answer
fi
# A prefix of the command is another command.
if bt_parse_reply "gap 3000" <<<"cmd: ok gap 30000" >/dev/null; then
    bad other_argument_is_another_command "accepted"
else
    ok other_argument_is_another_command
fi

# --- bt_status_field -----------------------------------------------------------

[ "$(bt_status_field "$STATUS_LINE" clip)" = ab12 ] && [ "$(bt_status_field "$STATUS_LINE" clip_frames)" = 6635 ] \
    && [ "$(bt_status_field "$STATUS_LINE" sco)" = msbc ] \
    && ok status_field_reads_values || bad status_field_reads_values "clip=$(bt_status_field "$STATUS_LINE" clip)"
if bt_status_field "$STATUS_LINE" a2dp >/dev/null; then
    bad absent_field_is_absent "found a2dp"
else
    ok absent_field_is_absent
fi

# --- bt_cmd against a stand-in console script ------------------------------------

# The stand-in behaves as mic_serial.py of the pinned release does: it sends a
# line up to three times while no answer comes, once with `--once`, and prints
# the first answer it reads. Each send logs the line and takes the next canned
# reply; an empty one is no answer.
mkdir -p "$TMP/rig/scripts"
cat >"$TMP/python" <<'STUB'
#!/bin/bash
# python -I mic_serial.py PORT cmd [--once] LINE
dir="$(dirname "$0")"
tries=3
[ "$5" != --once ] || tries=1
line="${*: -1}"
for _ in $(seq 1 "$tries"); do
    echo "$line" >>"$dir/sent"
    n=$(( $(cat "$dir/count" 2>/dev/null || echo 0) + 1 ))
    echo "$n" >"$dir/count"
    reply="$(cat "$dir/reply.$n" 2>/dev/null || true)"
    if [ -n "$reply" ]; then
        printf '%s\n' "$reply"
        exit 0
    fi
    echo "no answer to '$line'" >&2
done
exit 1
STUB
chmod +x "$TMP/python"
# shellcheck disable=SC2034 # read by bt_cmd in lib/bt-headset.sh
BT_PYTHON="$TMP/python" BT_RIG="$TMP/rig" BT_PORT=/dev/null
replies() { rm -f "$TMP"/reply.* "$TMP/count" "$TMP/sent"; local i=1 r; for r in "$@"; do printf '%s\n' "$r" >"$TMP/reply.$i"; i=$((i + 1)); done; }
sends() { wc -l <"$TMP/sent" | tr -d ' '; }
sent_lines() { tr '\n' '|' <"$TMP/sent"; }

# A replayed answer the script takes for this command's: bt_cmd runs it again.
replies "$replay" "cmd: ok unmute"
if bt_cmd unmute 2>/dev/null && [ "$(sends)" = 2 ] && [ -n "${BT_ANSWERED_AT:-}" ]; then
    ok bt_cmd_resends_after_a_replay
else
    bad bt_cmd_resends_after_a_replay "sent $(sends) times"
fi

replies "cmd: ok status"$'\n'"$STATUS_LINE"
bt_cmd status 2>/dev/null && [ "$BT_STATUS" = "$STATUS_LINE" ] \
    && ok bt_cmd_keeps_the_status_line || bad bt_cmd_keeps_the_status_line "BT_STATUS='${BT_STATUS:-}'"

# No answer at all: three runs of the script, three sends each.
replies
if bt_cmd unmute 2>/dev/null; then
    bad bt_cmd_gives_up_after_its_tries "answered"
else
    [ "$(sends)" = 9 ] && ok bt_cmd_gives_up_after_its_tries || bad bt_cmd_gives_up_after_its_tries "sent $(sends) times"
fi

# What --once is for: without it an unanswered gap goes out nine times.
replies
bt_cmd "gap 3000" 2>/dev/null || true
[ "$(sends)" = 9 ] && ok plain_bt_cmd_would_resend_a_gap || bad plain_bt_cmd_would_resend_a_gap "sent $(sends) times"
replies
bt_cmd --once "gap 3000" 2>/dev/null || true
[ "$(sends)" = 1 ] && ok once_sends_exactly_once || bad once_sends_exactly_once "sent $(sends) times"
# BT_CMD_ONCE=1 makes every command one attempt at both levels, as the exit
# trap needs them, without --once at each call.
replies
BT_CMD_ONCE=1 bt_cmd "play stop" 2>/dev/null || true
[ "$(sends)" = 1 ] && ok once_everywhere_sends_exactly_once || bad once_everywhere_sends_exactly_once "sent $(sends) times"
# bt_restore_console --first-failure-ends: the console commands stop at the
# first one not answered (a board gone is not asked three more times).
replies "cmd: ok play stop" ""
st=0; BT_CMD_ONCE=1 bt_restore_console --first-failure-ends 2>/dev/null || st=$?
[ "$st" = 1 ] && [ "$(sent_lines)" = "play stop|unmute|" ] && ok restore_console_ends_at_the_first_failure \
    || bad restore_console_ends_at_the_first_failure "status $st, sent: $(sent_lines)"
replies "cmd: ok play stop" "" "cmd: ok gap 1" "cmd: ok tone 1000"
st=0; BT_CMD_ONCE=1 bt_restore_console 2>/dev/null || st=$?
[ "$st" = 1 ] && [ "$(sent_lines)" = "play stop|unmute|gap 1|tone 1000|" ] && ok restore_console_goes_on_by_default \
    || bad restore_console_goes_on_by_default "status $st, sent: $(sent_lines)"
# A device uid of the board, in either address form, or none macOS could
# name: not to be put back at exit.
for spec in "08-D1-F9-00-00-01:input|08-d1-f9-00-00-01|0" "08-D1-F9-00-00-01:output|08:D1:F9:00:00:01|0" \
    "?|08-d1-f9-00-00-01|0" "BuiltInSpeakerDevice|08-d1-f9-00-00-01|1" "08-D1-F9-00-00-02:input|08:d1:f9:00:00:01|1"; do
    IFS="|" read -r uid addr want <<<"$spec"
    st=0; bt_uid_not_to_restore "$uid" "$addr" || st=$?
    [ "$st" = "$want" ] && ok "uid_not_to_restore_${uid}_${addr}" || bad "uid_not_to_restore_${uid}_${addr}" "status $st"
done

# --- the gap at a frame: chosen, scheduled, done ----------------------------------------

# The clock the answers are stamped with, scripted: each call takes the next
# time from $TMP/clock.
bt_now() { head -1 "$TMP/clock"; tail -n +2 "$TMP/clock" >"$TMP/clock.next"; mv "$TMP/clock.next" "$TMP/clock"; }
clock() { printf '%s\n' "$@" >"$TMP/clock"; }
status_with() { local l="${STATUS_LINE/play=tone/play=clip}"; l="${l/sent=0/sent=$1}"; echo "${l/gap=0/gap=$2}"; }
# The release word the pinned tag stands for, as the firmware prints it.
REL="${BT_RIG_TAG:-}"; REL="${REL#v}"
# with_gap <status line> <sched_gap>: the line as firmware of the pinned
# release prints it.
with_gap() { echo "$1 sco_seen=1 sco_link=esco/7500/255 voice_fail=none fail_link=none played=0 sched_gap=$2 ver=${REL} fw=${BT_RIG_SHA:0:12}"; }

# The frame: the middle of the longest stretch where a stop can be judged
# (clip_gap.py targets), 15.35 s to 17.64 s: 16.495 s, frame 2199 (16.4925 s).
TARGETS=$'15.35 17.64\n27.40 29.29'
# shellcheck disable=SC2034 # read by the gap functions
GAP_AT_TOLERANCE_S=0.3
[ "$(bt_gap_frame "$TARGETS")" = 2199 ] && ok gap_frame_is_the_middle_of_the_longest_stretch \
    || bad gap_frame_is_the_middle_of_the_longest_stretch "got '$(bt_gap_frame "$TARGETS")'"
st=0; err="$(bt_gap_frame "" 2>&1 >/dev/null)" || st=$?
[ "$st" = 1 ] && [[ "$err" == *"no measurable stretch"*"tolerance 0.3"* ]] && ok gap_frame_without_a_stretch_says_so \
    || bad gap_frame_without_a_stretch_says_so "status $st: $err"

# Scheduled once: the board's answer, or its refusal with the reason.
clock 100.0
replies "cmd: ok gap 3000 at 2199"
bt_gap_schedule 3000 2199 2>/dev/null && [ "$(sent_lines)" = "gap 3000 at 2199|" ] \
    && ok gap_schedule_sends_once || bad gap_schedule_sends_once "sent: $(sent_lines)"
replies "cmd: error -114 gap 3000 at 2199"$'\n'"gap: the clip is past that frame"
st=0; err="$(bt_gap_schedule 3000 2199 2>&1 >/dev/null)" || st=$?
[ "$st" = 1 ] && [[ "$err" == *"-114"*"the clip is past that frame"* ]] && [ "$(sent_lines)" = "gap 3000 at 2199|" ] \
    && ok gap_schedule_refusal_names_its_reason || bad gap_schedule_refusal_names_its_reason "status $st: $err, sent: $(sent_lines)"
# The same with the console's CRLF line ends left on.
replies "cmd: error -114 gap 3000 at 2199"$'\r\n'"gap: the clip is past that frame"$'\r'
st=0; err="$(bt_gap_schedule 3000 2199 2>&1 >/dev/null)" || st=$?
[ "$st" = 1 ] && [[ "$err" == *"-114 the clip is past that frame"* ]] \
    && ok gap_schedule_refusal_with_crlf_names_its_reason || bad gap_schedule_refusal_with_crlf_names_its_reason "status $st: $err"
# Its answer lost: the board's status tells whether it arrived. A second
# arrival would be refused, but is not sent: armed at that frame is enough.
clock 100.0
replies "" "cmd: ok status"$'\n'"$(with_gap "$(status_with 300 0)" armed@2199)"
bt_gap_schedule 3000 2199 2>/dev/null && [ "$(sent_lines)" = "gap 3000 at 2199|status|" ] \
    && ok gap_schedule_lost_answer_but_armed || bad gap_schedule_lost_answer_but_armed "sent: $(sent_lines)"
for state in none armed@2000; do
    clock 100.0
    replies "" "cmd: ok status"$'\n'"$(with_gap "$(status_with 300 0)" "$state")"
    st=0; err="$(bt_gap_schedule 3000 2199 2>&1 >/dev/null)" || st=$?
    [ "$st" = 1 ] && [[ "$err" == *"sched_gap=$state"* ]] && ok "gap_schedule_lost_answer_${state%@*}_fails" \
        || bad "gap_schedule_lost_answer_${state%@*}_fails" "status $st: $err"
done
# A lost answer and a status not tied to its request: an old armed status
# replayed would read as arrived, so it does not count.
clock 100.0
replies "" "cmd: ok status"$'\n'"$(with_gap "$(status_with 300 0)" armed@2199)"$'\n'"'status': the firmware takes no request tag; the answer is not tied to the request"
st=0; err="$(bt_gap_schedule 3000 2199 2>&1 >/dev/null)" || st=$?
[ "$st" = 1 ] && [[ "$err" == *"no status tied to its request"* ]] && ok gap_schedule_lost_answer_untagged_status_fails \
    || bad gap_schedule_lost_answer_untagged_status_fails "status $st: $err"
# After the clip: done at the frame asked for, nothing else.
bt_gap_done_at "$(with_gap "$STATUS_LINE" done@2199)" 2199 && ok gap_done_at_the_frame \
    || bad gap_done_at_the_frame "refused"
for state in done@2198 held@2199 armed@2199 none; do
    if msg="$(bt_gap_done_at "$(with_gap "$STATUS_LINE" "$state")" 2199)"; then
        bad "gap_not_done_${state//@/_}_fails" "accepted"
    else
        [[ "$msg" == *"sched_gap=$state"* ]] && ok "gap_not_done_${state//@/_}_fails" || bad "gap_not_done_${state//@/_}_fails" "$msg"
    fi
done

# --- bt_gap_run: the attempt in a subshell with errexit on ----------------------------

# scripted: the attempt, ending as $TMP/outcome says.
scripted() {
    echo ran >>"$TMP/ran"
    case "$(cat "$TMP/outcome")" in
        pass) bt_gap_passed; return 0 ;;
        fail) return 1 ;;
        exit3) exit 3 ;;
        exit0) exit 0 ;;
        silent) return 0 ;;
        passthenfail) bt_gap_passed; return 1 ;;
        unchecked) false; bt_gap_passed; return 0 ;;
    esac
}
# Only an attempt that says it passed (bt_gap_passed) and then ends with
# status 0 passes. Any other status, a step failing unchecked under errexit,
# or a status 0 without that word (a stray `exit 0`) fails. It runs once.
for spec in pass:pass fail:fail exit3:fail exit0:fail silent:fail passthenfail:fail unchecked:fail; do
    echo "${spec%%:*}" >"$TMP/outcome"; rm -f "$TMP/ran"
    unset BT_GAP_RESULT
    bt_gap_run scripted 2>/dev/null
    [ "${BT_GAP_RESULT:-unset}" = "${spec#*:}" ] && [ "$(wc -l <"$TMP/ran" | tr -d ' ')" = 1 ] \
        && ok "gap_run_${spec%%:*}_gives_${spec#*:}" || bad "gap_run_${spec%%:*}_gives_${spec#*:}" "result ${BT_GAP_RESULT:-unset}"
done
# The caller's errexit is as it was afterwards: on stays on, off stays off.
echo fail >"$TMP/outcome"
bt_gap_run scripted 2>/dev/null
[[ $- == *e* ]] && ok gap_run_keeps_errexit_on || bad gap_run_keeps_errexit_on "errexit off"
set +e
bt_gap_run scripted 2>/dev/null
case $- in *e*) on=true ;; *) on=false ;; esac
set -e
[ "$on" = false ] && ok gap_run_keeps_errexit_off || bad gap_run_keeps_errexit_off "errexit turned on"
# Inside a condition bash ignores errexit in the attempt, even where it sets
# it again, so a step failing unchecked would carry on: bt_gap_run refuses to
# run there at all.
# Called in this shell, so the result read is the one it left, and errexit is
# on again after the refusal.
echo pass >"$TMP/outcome"; rm -f "$TMP/ran"
BT_GAP_RESULT=stale
bt_gap_run scripted 2>"$TMP/run.err" || true
case $- in *e*) on=true ;; *) on=false ;; esac
[ "$BT_GAP_RESULT" = fail ] && [ ! -e "$TMP/ran" ] && grep -q "inside a condition" "$TMP/run.err" \
    && ok gap_run_refuses_a_condition || bad gap_run_refuses_a_condition "result $BT_GAP_RESULT: $(cat "$TMP/run.err")"
[ "$on" = true ] && ok gap_run_refusal_keeps_errexit_on || bad gap_run_refusal_keeps_errexit_on "errexit off"

# --- bt_gap_judge and bt_gap_verdict: the track's judgement and the lane's word ----

# clip_gap.py stubbed: records its arguments and exits with $TMP/cg.rc.
cat >"$TMP/clip_gap_stub.py" <<PY
import sys
open("$TMP/cg.args", "w").write(" ".join(sys.argv[1:]))
try:
    print(open("$TMP/cg.out").read(), end="")
except OSError:
    pass
sys.exit(int(open("$TMP/cg.rc").read()))
PY
# shellcheck disable=SC2034 # read by the gap functions
{
    BT_CLIP_GAP="$TMP/clip_gap_stub.py"
    MIC_TRACK="$TMP/mic.wav" FIXTURE="$TMP/fixture.wav" EVIDENCE="$TMP/evidence" MEASURE=false
    GAP_TOLERANCE_S=0.3 GAP_MAX_MISMATCH_DB=6 GAP_MAX_CHUNK_DB=12 GAP_MAX_OFFSET_DB=3
}
mkdir -p "$EVIDENCE"
cg_rc() { echo "$1" >"$TMP/cg.rc"; rm -f "$TMP/cg.args" "$TMP/cg.out"; }
for rc in 0 1 3; do
    cg_rc "$rc"
    st=0; bt_gap_judge 16.4925 >/dev/null || st=$?
    [ "$st" = "$rc" ] && ok "gap_judge_returns_clip_gap_status_$rc" || bad "gap_judge_returns_clip_gap_status_$rc" "status $st"
done
[ "$(cat "$TMP/cg.args")" = "$TMP/mic.wav $TMP/fixture.wav --expect-gap 3.0 --expect-at 16.4925 --gap-tolerance 0.3 --at-tolerance 0.3 --max-mismatch 6 --max-chunk-mismatch 12 --max-level-offset 3" ] \
    && ok gap_judge_passes_the_position_and_the_limits || bad gap_judge_passes_the_position_and_the_limits "$(cat "$TMP/cg.args")"
[ -f "$EVIDENCE/gap.txt" ] && ok gap_judge_keeps_its_evidence || bad gap_judge_keeps_its_evidence "no gap.txt"
# A measuring run judges nothing but places the stop the same way.
MEASURE=true; cg_rc 0
bt_gap_judge 16.4925 >/dev/null
[[ "$(cat "$TMP/cg.args")" == *"--expect-at 16.4925 --gap-tolerance 1e9 --at-tolerance 1e9 --reach 0.3 "* ]] \
    && ok gap_judge_measuring_keeps_the_reach || bad gap_judge_measuring_keeps_the_reach "$(cat "$TMP/cg.args")"
# shellcheck disable=SC2034 # read by bt_gap_judge
MEASURE=false
# Only a passing attempt is a pass, said exactly; a failure is never one.
st=0; msg="$(bt_gap_verdict pass)" || st=$?
[ "$st" = 0 ] && [ "$msg" = "[gap] PASS" ] && ok gap_verdict_pass || bad gap_verdict_pass "status $st: $msg"
st=0; msg="$(bt_gap_verdict fail)" || st=$?
[ "$st" = 1 ] && [[ "$msg" != *PASS* ]] && ok gap_verdict_fail || bad gap_verdict_fail "status $st: $msg"
for result in "" stale; do
    if bt_gap_verdict "$result" >/dev/null; then bad "gap_verdict_${result:-empty}_is_no_pass" "passed"; else ok "gap_verdict_${result:-empty}_is_no_pass"; fi
done

# The damaged-track label: the whole track low, both halves off the
# fixture, and spread around their own level in both (a track only quieter
# has no spread). Real clip_gap.py output for it is tested in
# test_bt_headset_tracks.sh; these rows pin each condition.
# cg_text <level> <mismatch before> <mismatch after> [spread before] [after]
cg_text() {
    printf 'before the gap: fixture from 0.15s of the track, mismatch %s dB\nafter the gap: fixture from 3.15s of the track, mismatch %s dB\nlevel offset from the fixture over its speech: %s dB\nspread around each half'"'"'s own level: before %s dB, after %s dB\n' \
        "$2" "$3" "$1" "${4:-12.0}" "${5:-10.0}"
}
# shellcheck disable=SC2034 # read by bt_gap_damaged
{
    GAP_DAMAGED_OFFSET_DB=-6 GAP_DAMAGED_SPREAD_DB=8
}
for spec in "-8.3 16.8 7.0 12.0 10.0:0" "-15.2 17.3 13.9 9.0 9.0:0" "-8.0 8.0 8.0 0.0 0.0:1" "-8.0 12.0 12.0 12.0 4.0:1" \
    "-8.0 12.0 12.0 4.0 12.0:1" "-0.5 4.2 3.9 4.0 3.8:1" "-8.2 2.7 13.7 2.5 10.0:1" "-2.0 9.0 9.0 9.0 9.0:1"; do
    read -r offset before after sb sa <<<"${spec%%:*}"
    cg_text "$offset" "$before" "$after" "$sb" "$sa" >"$TMP/damaged.txt"
    st=0; bt_gap_damaged "$TMP/damaged.txt" || st=$?
    [ "$st" = "${spec#*:}" ] && ok "gap_damaged_${offset}_${before}_${after}_${sb}_${sa}_gives_${spec#*:}" \
        || bad "gap_damaged_${offset}_${before}_${after}_${sb}_${sa}_gives_${spec#*:}" "status $st"
done
# Output without the spread line (an older clip_gap.py) is not the pattern.
printf 'before the gap: x, mismatch 16.8 dB\nafter the gap: x, mismatch 9.0 dB\nlevel offset from the fixture over its speech: -8.3 dB\n' >"$TMP/damaged.txt"
if bt_gap_damaged "$TMP/damaged.txt"; then bad gap_damaged_needs_the_spread "classed damaged"; else ok gap_damaged_needs_the_spread; fi
# Both fail closed on their own, not only through pipefail: a missing file,
# or a spread line too short to read, is neither damaged nor readings.
printf 'before the gap: x, mismatch 16.8 dB\nafter the gap: x, mismatch 9.0 dB\nlevel offset from the fixture over its speech: -8.3 dB\nspread 12\n' >"$TMP/short.txt"
set +o pipefail
for f in "$TMP/no-such-file.txt" "$TMP/short.txt"; do
    if bt_gap_damaged "$f" 2>/dev/null; then bad "gap_damaged_fails_closed_${f##*/}" "classed damaged"; else ok "gap_damaged_fails_closed_${f##*/}"; fi
    if bt_gap_readings "$f" 2>/dev/null; then bad "gap_readings_fail_closed_${f##*/}" "readings"; else ok "gap_readings_fail_closed_${f##*/}"; fi
done
set -o pipefail
# The board's counters over the recording: clean, or what was not.
end="$(with_gap "$(status_with 6635 0)" done@2199)"
if msg="$(bt_counters_unclean "$end")"; then bad counters_clean "$msg"; else ok counters_clean; fi
# Each edit changes or removes exactly one field of the end status.
for edit in "tx_err=0/tx_err=2|tx_err" "nobuf=0/nobuf=3|nobuf" "underruns=0/underruns=1|underruns" \
    " tx_err=0/|tx_err missing" " nobuf=0/|nobuf missing" " underruns=0/|underruns missing"; do
    edited="$(sed "s/${edit%|*}/" <<<"$end")"
    name="counters_unclean_${edit#*|}"; name="${name// /_}"
    [ "$(wc -w <<<"$edited")" -ge "$(( $(wc -w <<<"$end") - 1 ))" ] && [ "$edited" != "$end" ] \
        || bad "$name" "the edit did not change one field: '$edited'"
    msg="$(bt_counters_unclean "$edited")" && [[ "$msg" == *"${edit#*|}"* ]] \
        && ok "$name" || bad "$name" "${msg:-clean}"
done

# --- bt_gap_attempt: the recording with the gap, against the lane's steps -----------

# The lane's steps, stubbed: each writes its name. start_clip_recording runs
# its hook right after `play clip`; await_clip_end leaves the board's status
# at the clip's end in BT_STATUS ($TMP/end).
start_clip_recording() {
    echo start >>"$TMP/steps"
    [ -z "${2:-}" ] || { "$2" || return 1; echo hook >>"$TMP/steps"; }
    echo recording >>"$TMP/steps"
    BT_STATUS="$(with_gap "$(status_with 300 0)" armed@2199)"
}
await_clip_end() { echo clip_end >>"$TMP/steps"; BT_STATUS="$(cat "$TMP/end")"; }
record() { echo "record $1" >>"$TMP/steps"; }
await_mic_track() { echo track >>"$TMP/steps"; }
assert_track_length() { echo length >>"$TMP/steps"; }
log() { echo "$*" >>"$TMP/log"; }
steps() { tr '\n' '|' <"$TMP/steps"; }
attempt_setup() { rm -f "$TMP/steps" "$TMP/log"; cg_rc "$1"; with_gap "$(status_with 6635 0 | sed 's/play=clip/play=end/')" "$2" >"$TMP/end"; }
# shellcheck disable=SC2034 # read by bt_gap_attempt
BT_GAP_TARGETS="$TARGETS"
# The gap is scheduled right after `play clip`, the clip's end must show it
# done at that frame, and the track is judged against the frame's time; the
# level, mismatch and spread are logged.
attempt_setup 0 done@2199
cg_text -0.5 4.2 3.9 4.0 3.8 >"$TMP/cg.out"
clock 100.0
replies "cmd: ok gap 3000 at 2199"
bt_gap_run bt_gap_attempt 2>/dev/null
[ "$BT_GAP_RESULT" = pass ] && [ "$(steps)" = "start|hook|recording|clip_end|record stop|track|length|" ] \
    && [[ "$(cat "$TMP/cg.args")" == *"--expect-at 16.4925 "* ]] && [ "$(sent_lines)" = "gap 3000 at 2199|" ] \
    && grep -q 'level -0.5 dB, mismatch 4.2/3.9 dB, spread 4.0/3.8 dB' "$TMP/log" \
    && ok gap_attempt_schedules_at_play_and_judges_the_frame \
    || bad gap_attempt_schedules_at_play_and_judges_the_frame "result $BT_GAP_RESULT, steps: $(steps) sent: $(sent_lines) log: $(tr '\n' '|' <"$TMP/log")"
# attempt_fails <name> <cg status> <words in the log, or - for none> [words not wanted]
attempt_fails() {
    local name="$1" rc="$2" words="$3" unwanted="${4:-}"
    replies "cmd: ok gap 3000 at 2199"
    bt_gap_run bt_gap_attempt 2>/dev/null
    if [ "$BT_GAP_RESULT" = fail ] && { [ "$words" = - ] || grep -qF "$words" "$TMP/log"; } \
        && { [ -z "$unwanted" ] || ! grep -qF "$unwanted" "$TMP/log"; }; then ok "$name"
    else bad "$name" "result $BT_GAP_RESULT, log: $(tr '\n' '|' <"$TMP/log" 2>/dev/null)"; fi
}
# Unmeasurable: a failure, labelled.
attempt_setup 3 done@2199
attempt_fails gap_attempt_unmeasurable_fails 3 "[gap] FAIL (the gap's frame lies near one of the fixture's own pauses"
# Any other status of the judge: a usage error (2) or a crash fails, named.
for rc in 2 139; do
    attempt_setup "$rc" done@2199
    cg_text -0.5 4.2 3.9 4.0 3.8 >"$TMP/cg.out"
    attempt_fails "gap_attempt_judge_status_${rc}_fails" "$rc" "[gap] FAIL (clip_gap.py ended with status $rc"
done
# A judge that says 0 but printed no readings proves nothing: no pass.
attempt_setup 0 done@2199
attempt_fails gap_attempt_judge_without_readings_fails 0 "[gap] FAIL (clip_gap.py passed the track without its readings"
# Readings that are not numbers are none either.
attempt_setup 0 done@2199
cg_text -0.5 4.2 nan 4.0 3.8 >"$TMP/cg.out"
attempt_fails gap_attempt_judge_with_a_reading_missing_fails 0 "[gap] FAIL (clip_gap.py passed the track without its readings"
# Nor is output without the spread line.
attempt_setup 0 done@2199
cg_text -0.5 4.2 3.9 | grep -v '^spread' >"$TMP/cg.out"
attempt_fails gap_attempt_judge_without_the_spread_fails 0 "[gap] FAIL (clip_gap.py passed the track without its readings"
# A failing judgement fails.
attempt_setup 1 done@2199
cg_text -0.5 4.2 9.9 4.0 9.7 >"$TMP/cg.out"
attempt_fails gap_attempt_failing_judgement_fails 1 - "whole track damaged"
# The whole track damaged with the board's counters clean: still a failure,
# never retried into a pass, with the pattern named as unproven, uplink or
# app. An app dropping audio looks the same in these numbers.
attempt_setup 1 done@2199
cg_text -8.3 16.8 7.0 >"$TMP/cg.out"
attempt_fails gap_attempt_damaged_with_clean_counters_fails 1 \
    "[gap] FAIL (whole track damaged, board counters clean; cause unproven, uplink or app): level -8.3 dB, mismatch 16.8/7.0 dB"
# The same failure points at the first thing to check: where the board lies.
attempt_setup 1 done@2199
cg_text -8.3 16.8 7.0 >"$TMP/cg.out"
attempt_fails gap_attempt_damaged_with_clean_counters_hints_at_placement 1 \
    "; check the board's placement against the Mac's Bluetooth antenna first; the HFP summary in the Mac's log (bluetoothd \"summary type HFP\", admin only) shows the link's RSSI"
# With a counter not clean, the label says which.
attempt_setup 1 done@2199
cg_text -8.3 16.8 7.0 >"$TMP/cg.out"
sed 's/nobuf=0/nobuf=4/' "$TMP/end" >"$TMP/end.new" && mv "$TMP/end.new" "$TMP/end"
attempt_fails gap_attempt_damaged_with_unclean_counters_fails 1 "board counters not clean: nobuf=4" "counters clean"
# The placement hint is for clean counters only: an unclean counter names its own lead.
attempt_setup 1 done@2199
cg_text -8.3 16.8 7.0 >"$TMP/cg.out"
sed 's/nobuf=0/nobuf=4/' "$TMP/end" >"$TMP/end.new" && mv "$TMP/end.new" "$TMP/end"
attempt_fails gap_attempt_damaged_with_unclean_counters_gives_no_placement_hint 1 "board counters not clean" "antenna"
# tx_err at the clip's end counts the whole link: any is unclean.
attempt_setup 1 done@2199
cg_text -8.3 16.8 7.0 >"$TMP/cg.out"
sed 's/tx_err=0/tx_err=2/' "$TMP/end" >"$TMP/end.new" && mv "$TMP/end.new" "$TMP/end"
attempt_fails gap_attempt_damaged_tx_err_is_unclean 1 "board counters not clean: tx_err=2" "counters clean"
# A failure only in part of the track is no such pattern.
attempt_setup 1 done@2199
cg_text -8.2 2.7 13.7 >"$TMP/cg.out"
attempt_fails gap_attempt_partial_damage_fails_unlabelled 1 - "whole track damaged"
# Refused: nothing recorded is judged.
attempt_setup 0 none
replies "cmd: error -1 gap 3000 at 2199"$'\n'"gap: no clip is playing"
bt_gap_run bt_gap_attempt 2>/dev/null
[ "$BT_GAP_RESULT" = fail ] && [ "$(steps)" = "start|" ] && [ ! -e "$TMP/cg.args" ] \
    && ok gap_attempt_refused_ends_it || bad gap_attempt_refused_ends_it "result $BT_GAP_RESULT, steps: $(steps)"
# Not done at the frame by the clip's end: not judged.
attempt_setup 0 armed@2199
replies "cmd: ok gap 3000 at 2199"
bt_gap_run bt_gap_attempt 2>/dev/null
[ "$BT_GAP_RESULT" = fail ] && [ "$(steps)" = "start|hook|recording|clip_end|" ] && [ ! -e "$TMP/cg.args" ] \
    && ok gap_attempt_not_done_is_not_judged || bad gap_attempt_not_done_is_not_judged "result $BT_GAP_RESULT, steps: $(steps)"
# An attempt that ends with status 0 before the gap was seen done and the
# track judged has not said it passed: the word comes only after both.
await_clip_end() { echo clip_end >>"$TMP/steps"; exit 0; }
attempt_setup 0 done@2199
cg_text -0.5 4.2 3.9 4.0 3.8 >"$TMP/cg.out"
replies "cmd: ok gap 3000 at 2199"
bt_gap_run bt_gap_attempt 2>/dev/null
[ "$BT_GAP_RESULT" = fail ] && [ ! -e "$TMP/cg.args" ] \
    && ok gap_attempt_ending_before_its_checks_fails || bad gap_attempt_ending_before_its_checks_fails "result $BT_GAP_RESULT, steps: $(steps)"
# A lane step that fails unchecked ends the attempt before anything is judged.
await_clip_end() { echo clip_end >>"$TMP/steps"; return 1; }
attempt_setup 0 done@2199
replies "cmd: ok gap 3000 at 2199"
bt_gap_run bt_gap_attempt 2>/dev/null
[ "$BT_GAP_RESULT" = fail ] && [ "$(steps)" = "start|hook|recording|clip_end|" ] && [ ! -e "$TMP/cg.args" ] \
    && ok gap_attempt_failing_step_ends_it || bad gap_attempt_failing_step_ends_it "result $BT_GAP_RESULT, steps: $(steps)"
unset -f start_clip_recording await_clip_end record await_mic_track assert_track_length log

# --- every status read: logged, and the audio link watched ---------------------------

# Each status read is logged as numbers only: the scenario, the host's time
# of the answer, the board's counters and the link they count on (sco_link).
# shellcheck disable=SC2034 # read by bt_status_seen
{
    BT_POLL_LOG="$TMP/polls" BT_POLL_LABEL=gap
}
rm -f "$TMP/polls"; clock 100.5
replies "cmd: ok status"$'\n'"$(with_gap "$(status_with 300 0)" armed@2199)"
bt_cmd status 2>/dev/null
[ "$(cat "$TMP/polls")" = "gap 100.5 tx=0 sent=300 played=0 sco_seen=1 sco_link=esco/7500/255 sched_gap=armed@2199 fail_link=none" ] \
    && ok every_status_read_is_logged || bad every_status_read_is_logged "$(cat "$TMP/polls" 2>/dev/null)"
# A field the board does not print shows as "-".
rm -f "$TMP/polls"; BT_ANSWERED_AT=101.0
bt_status_seen "$STATUS_LINE"
[ "$(cat "$TMP/polls")" = "gap 101.0 tx=0 sent=0 played=- sco_seen=- sco_link=- sched_gap=- fail_link=-" ] \
    && ok status_log_marks_missing_fields || bad status_log_marks_missing_fields "$(cat "$TMP/polls")"
# A recording on a 3.75 ms mSBC link (HFP T1), where tx counts half packets
# (300 clip frames played and sent, 600 halves): the poll names that link,
# and the link raises no problem without a voice_fail.
rm -f "$TMP/polls"; BT_ANSWERED_AT=102.0 BT_STATUS_PROBLEM=""
bt_status_seen "$(with_gap "$(status_with 300 0)" none | sed 's|sco_link=esco/7500/255|sco_link=esco/3750/255|; s/ tx=0 / tx=600 /; s/ played=0 / played=300 /')"
[ "$(cat "$TMP/polls")" = "gap 102.0 tx=600 sent=300 played=300 sco_seen=1 sco_link=esco/3750/255 sched_gap=none fail_link=none" ] \
    && [ -z "$BT_STATUS_PROBLEM" ] \
    && ok status_log_names_a_3_75_ms_link || bad status_log_names_a_3_75_ms_link "$(cat "$TMP/polls") problem=$BT_STATUS_PROBLEM"
unset BT_POLL_LOG

# The watch starts from a status of its own: its link count is the base.
clock 102.0
replies "cmd: ok status"$'\n'"$(with_gap "$STATUS_LINE" none | sed 's/sco_seen=1/sco_seen=4/')"
BT_STATUS_PROBLEM=stale
bt_link_watch_start 2>/dev/null && [ "$BT_SCO_BASE" = 4 ] && [ -z "$BT_STATUS_PROBLEM" ] \
    && ok link_watch_starts_from_its_own_status || bad link_watch_starts_from_its_own_status "base=$BT_SCO_BASE problem=$BT_STATUS_PROBLEM"
# A failure in the watch's own status counts too.
clock 102.0
replies "cmd: ok status"$'\n'"$(with_gap "$STATUS_LINE" none | sed 's|voice_fail=none|voice_fail=voice_init/mtu:-90@1|')"
bt_link_watch_start 2>/dev/null
msg="$(bt_link_problem "$BT_SCO_BASE")" && [[ "$msg" == *"voice_init/mtu:-90@1"* ]] \
    && ok link_watch_own_status_counts || bad link_watch_own_status_counts "${msg:-clean}"
clock 102.0
replies "cmd: ok status"$'\n'"$(with_gap "$STATUS_LINE" none | sed 's/sco_seen=1/sco_seen=4/')"
bt_link_watch_start 2>/dev/null
# One new link during the scenario (the recording's) is clean; voice_fail
# none or never too.
for vf in none never; do
    bt_status_seen "$(with_gap "$STATUS_LINE" none | sed "s/sco_seen=1/sco_seen=5/; s/voice_fail=none/voice_fail=$vf/")"
done
if msg="$(bt_link_problem "$BT_SCO_BASE")"; then bad one_new_link_is_clean "$msg"; else ok one_new_link_is_clean; fi
# A failed audio link at any status read is named, the first one kept.
bt_status_seen "$(with_gap "$STATUS_LINE" none | sed 's|voice_fail=none fail_link=none|voice_fail=voice_init/mtu:-90@5 fail_link=esco/7500/57|')"
bt_status_seen "$(with_gap "$STATUS_LINE" none | sed 's|voice_fail=none|voice_fail=voice_init/connect:-16@6|')"
bt_status_seen "$(with_gap "$STATUS_LINE" none)"
msg="$(bt_link_problem "$BT_SCO_BASE")" && [[ "$msg" == *"voice_fail=voice_init/mtu:-90@5 fail_link=esco/7500/57"* ]] \
    && ok failed_audio_link_is_named || bad failed_audio_link_is_named "$msg"
# Firmware without fail_link: the voice_fail alone, no empty field.
BT_STATUS_PROBLEM=""
bt_status_seen "$STATUS_LINE voice_fail=voice_init/mtu:-90@7"
[ "$BT_STATUS_PROBLEM" = "voice_fail=voice_init/mtu:-90@7" ] \
    && ok failed_audio_link_without_fail_link || bad failed_audio_link_without_fail_link "$BT_STATUS_PROBLEM"
# A second link during the scenario: the clip's count does not restart with
# it, the board's packet count does, and the track lost what fell between.
# shellcheck disable=SC2034 # read by bt_link_problem
BT_SCO_BASE=4 BT_STATUS_PROBLEM="" BT_SCO_SEEN_MAX=4
bt_status_seen "$(with_gap "$STATUS_LINE" none | sed 's/sco_seen=1/sco_seen=6/')"
msg="$(bt_link_problem "$BT_SCO_BASE")" && [[ "$msg" == *"second audio link mid-clip"*"4"*"6"* ]] \
    && ok second_link_mid_clip_is_named || bad second_link_mid_clip_is_named "$msg"
# A base of none (the preflight, before any recording) counts voice_fail only;
# no base at all means no watch was started, which is itself a problem, not a
# reason to skip the check.
BT_STATUS_PROBLEM=""
if msg="$(bt_link_problem none)"; then bad base_none_counts_voice_fail_only "$msg"; else ok base_none_counts_voice_fail_only; fi
msg="$(bt_link_problem "")" && [[ "$msg" == *"no link watch"* ]] \
    && ok missing_base_is_a_problem || bad missing_base_is_a_problem "${msg:-clean}"

# --- the recording steps: start and end of a clip, with the link watch ------------

# The lib's own, as the lanes use them; their lane steps stubbed.
# shellcheck source=../lib/bt-headset.sh
source "$ROOT/scripts/lib/bt-headset.sh"
bt_now() { head -1 "$TMP/clock"; tail -n +2 "$TMP/clock" >"$TMP/clock.next"; mv "$TMP/clock.next" "$TMP/clock"; }
bt_restore_console() { echo restore >>"$TMP/steps"; }
record() { echo "record $1" >>"$TMP/steps"; }
await_link() { echo "link $1" >>"$TMP/steps"; }
assert_app_alive() { :; }
log() { :; }
fail() { echo "FAIL $*" >>"$TMP/steps"; return 1; }
the_hook() { echo hook >>"$TMP/steps"; }
steps() { tr '\n' '|' <"$TMP/steps"; }
# shellcheck disable=SC2034 # read by await_clip_end
CLIP_FRAMES=6635
# start_clip_recording starts the link watch from a status of its own before
# `play clip`, runs the hook right after it, then records.
rm -f "$TMP/steps"; unset BT_SCO_BASE
clock 100.0 100.1 100.2
replies "cmd: ok status"$'\n'"$(with_gap "$STATUS_LINE" none | sed 's/sco_seen=1/sco_seen=4/')" \
    "cmd: ok play clip" "cmd: ok status"$'\n'"$(with_gap "$(status_with 100 0)" armed@2199 | sed 's/sco_seen=1/sco_seen=5/')"
start_clip_recording gap the_hook 2>/dev/null
[ "${BT_SCO_BASE:-unset}" = 4 ] && [ "$(sent_lines)" = "status|play clip|status|" ] \
    && [ "$(steps)" = "restore|hook|record start|link buffers|" ] \
    && ok start_clip_recording_watches_the_link_from_before_play \
    || bad start_clip_recording_watches_the_link_from_before_play "base=${BT_SCO_BASE:-unset} sent: $(sent_lines) steps: $(steps)"
# await_clip_end: the clip's end, and the link watch's verdict on every status
# read since the watch started.
end_line="$(with_gap "$(status_with 6635 0 | sed 's/play=clip/play=end/')" done@2199)"
for spec in "|clean" "sco_seen=1/sco_seen=6|second audio link mid-clip" \
    "voice_fail=none/voice_fail=voice_init\/mtu:-90@5|could not take an audio link"; do
    IFS="|" read -r edit words <<<"$spec"
    rm -f "$TMP/steps"
    # shellcheck disable=SC2034 # read by bt_link_problem
    { BT_SCO_BASE=4 BT_STATUS_PROBLEM="" BT_SCO_SEEN_MAX=4; }
    line="$end_line"; [ -z "$edit" ] || line="$(sed "s/$edit/" <<<"$end_line")"
    [ -n "$edit" ] || line="$(sed 's/sco_seen=1/sco_seen=5/' <<<"$end_line")"
    clock 200.0
    replies "cmd: ok status"$'\n'"$line"
    await_clip_end gap 2>/dev/null || true
    if [ "$words" = clean ]; then
        [ ! -s "$TMP/steps" ] && ok await_clip_end_clean_link || bad await_clip_end_clean_link "$(steps)"
    else
        grep -qF "$words" "$TMP/steps" && ok "await_clip_end_${words// /_}" || bad "await_clip_end_${words// /_}" "$(steps 2>/dev/null)"
    fi
done
# Without a watch started the end does not pass the check silently.
rm -f "$TMP/steps"; unset BT_SCO_BASE; BT_STATUS_PROBLEM=""
clock 200.0
replies "cmd: ok status"$'\n'"$(sed 's/sco_seen=1/sco_seen=5/' <<<"$end_line")"
await_clip_end gap 2>/dev/null || true
grep -qF "no link watch" "$TMP/steps" && ok await_clip_end_without_a_watch_fails || bad await_clip_end_without_a_watch_fails "$(steps 2>/dev/null)"
unset -f bt_restore_console record await_link assert_app_alive log fail the_hook

# --- the board before the run -------------------------------------------------------

# An old firmware, or a voice_fail from before the run (it stays until the
# board restarts), stops the run with what to do.
[ -z "$(bt_preflight_board "$(with_gap "$STATUS_LINE" none)")" ] && ok preflight_board_clean || bad preflight_board_clean "$(bt_preflight_board "$(with_gap "$STATUS_LINE" none)")"
[[ "$(bt_preflight_board "$STATUS_LINE")" == *"reports ver=none fw=none"* ]] \
    && ok preflight_board_old_firmware || bad preflight_board_old_firmware "$(bt_preflight_board "$STATUS_LINE")"
[[ "$(bt_preflight_board "$(with_gap "$STATUS_LINE" none | sed 's/ fw=[^ ]*$/ fw=unknown/')")" == *"fw=unknown"* ]] \
    && ok preflight_board_unknown_firmware || bad preflight_board_unknown_firmware "clean"
msg="$(bt_preflight_board "$(with_gap "$STATUS_LINE" none | sed 's|voice_fail=none fail_link=none|voice_fail=voice_init/mtu:-90@3 fail_link=sco/7500/48|')")" || true
[[ "$msg" == *"voice_fail=voice_init/mtu:-90@3 fail_link=sco/7500/48"*"from before this run"*"mic_serial.py $BT_PORT reset"* ]] && [[ "$msg" != *"<port>"* ]] \
    && ok preflight_board_sticky_voice_fail || bad preflight_board_sticky_voice_fail "$msg"

# The lane calls these, not copies of its own: a lane that drops a call or
# defines the steps again would leave the checks above untested. Each is
# pinned to the whole line, in the function it belongs to, so a call that is
# commented out, or that logs instead of failing, does not match.
LANE="$ROOT/scripts/e2e-bt-headset.sh"
# body <function>: that function of the lane, from its first line to its end.
body() { sed -n "/^$1() {/,/^}/p" "$LANE"; }
has_line() { grep -qxF -- "$2" <<<"$1"; }
grep -qxF 'if board_problem="$(bt_preflight_board "$BT_STATUS")"; then' "$LANE" \
    && grep -qxF '    fail "$board_problem"' "$LANE" \
    && ok lane_checks_the_board_before_the_run || bad lane_checks_the_board_before_the_run "no bt_preflight_board call failing the run"
! grep -qE '^(start_clip_recording|await_clip_end)\(\)' "$LANE" \
    && ok lane_uses_the_lib_recording_steps || bad lane_uses_the_lib_recording_steps "the lane defines its own"
has_line "$(body scenario_a2dp)" '    bt_link_watch_start || fail "[a2dp] the board'"'"'s status was not answered"' \
    && has_line "$(body scenario_a2dp)" '    if link_problem="$(bt_link_problem "$BT_SCO_BASE")"; then fail "[a2dp] $link_problem"; fi' \
    && ok a2dp_watches_its_link || bad a2dp_watches_its_link "scenario_a2dp does not start and fail on its link watch"
has_line "$(body scenario_clip)" '    start_clip_recording clip' && has_line "$(body scenario_clip)" '    await_clip_end clip' \
    && ok clip_ends_through_the_link_check || bad clip_ends_through_the_link_check "scenario_clip does not start and end its clip through the lib"
has_line "$(body scenario_gap)" '    bt_gap_run bt_gap_attempt' \
    && has_line "$(body scenario_gap)" '    if verdict="$(bt_gap_verdict "$BT_GAP_RESULT")"; then log "$verdict"; else fail "$verdict"; fi' \
    && ok gap_verdict_from_the_attempt || bad gap_verdict_from_the_attempt "scenario_gap does not fail on the attempt's result"

unset -f bt_now
# shellcheck source=../lib/bt-headset.sh
source "$ROOT/scripts/lib/bt-headset.sh"

# --- masking for the public CI log -------------------------------------------------

got="$(GITHUB_ACTIONS=true bt_mask <<<"peer=60:3E:5F:00:00:02 addr 08-d1-f9-00-00-01 uid=08-D1-F9-00-00-01:input")"
[ "$got" = "peer=xx-xx-xx-xx-xx-xx addr xx-xx-xx-xx-xx-xx uid=xx-xx-xx-xx-xx-xx:input" ] \
    && ok addresses_masked_in_ci || bad addresses_masked_in_ci "got '$got'"
got="$(GITHUB_ACTIONS="" bt_mask <<<"peer=60:3E:5F:00:00:02")"
[ "$got" = "peer=60:3E:5F:00:00:02" ] && ok addresses_kept_locally || bad addresses_kept_locally "got '$got'"

# --- after a reset: the board back, or not ------------------------------------------

[ "$(bt_reset_failure_kind "$STATUS_LINE")" = board-back ] \
    && [ "$(bt_reset_failure_kind "${STATUS_LINE/slc=up/slc=down}")" = board-gone ] \
    && [ "$(bt_reset_failure_kind "${STATUS_LINE/link=up/link=paging}")" = board-gone ] \
    && [ "$(bt_reset_failure_kind "")" = board-gone ] \
    && ok reset_failure_needs_the_board_back || bad reset_failure_needs_the_board_back "$(bt_reset_failure_kind "$STATUS_LINE")"

# --- pairing: only the rig, by its exact name ------------------------------------------

BT_ADDR=08-d1-f9-00-00-01
PAIRED=yes
PAIRED_NAME="MT Test Mic"
blueutil() {
    echo "$*" >>"$TMP/blueutil"
    case "$1" in
        --unpair) PAIRED=no ;;
        --paired)
            echo "address: 11-22-33-44-55-66, not connected, paired, name: \"MT Test Mic 2\""
            [ "$PAIRED" = no ] || echo "address: 08-d1-f9-00-00-01, connected, paired, name: \"$PAIRED_NAME\"" ;;
    esac
}
rm -f "$TMP/blueutil"
replies "cmd: ok forget"$'\n'"forget: done"
bt_unpair "MT Test Mic" 2>/dev/null && [ "$(head -1 "$TMP/sent")" = forget ] && grep -qx -- "--unpair $BT_ADDR" "$TMP/blueutil" \
    && ok unpair_forgets_on_the_board_first || bad unpair_forgets_on_the_board_first "blueutil: $(tr '\n' ' ' <"$TMP/blueutil")"

PAIRED=yes
rm -f "$TMP/blueutil"
replies "" "" ""
if bt_unpair "MT Test Mic" 2>/dev/null; then
    bad unanswered_forget_keeps_the_mac_pairing "reported success"
elif grep -q -- --unpair "$TMP/blueutil"; then
    bad unanswered_forget_keeps_the_mac_pairing "unpaired the Mac alone"
else
    grep -qx -- "--disconnect $BT_ADDR" "$TMP/blueutil" && ok unanswered_forget_keeps_the_mac_pairing \
        || bad unanswered_forget_keeps_the_mac_pairing "no disconnect: $(tr '\n' ' ' <"$TMP/blueutil")"
fi

# An address that names another device is refused before anything is sent.
PAIRED=yes PAIRED_NAME="Speaker A's headphones"
rm -f "$TMP/blueutil"
replies "cmd: ok forget"$'\n'"forget: done"
st=0; bt_unpair "MT Test Mic" 2>/dev/null || st=$?
[ "$st" = 2 ] && [ ! -e "$TMP/sent" ] && ! grep -q -- '--unpair\|--disconnect' "$TMP/blueutil" \
    && ok unpair_refuses_another_device || bad unpair_refuses_another_device "status $st, sent: $(cat "$TMP/sent" 2>/dev/null)"
err="$(GITHUB_ACTIONS=true bt_unpair "MT Test Mic" 2>&1 >/dev/null || true)"
[[ "$err" == *"xx-xx-xx-xx-xx-xx"* ]] && [[ "$err" != *"08-d1-f9"* ]] \
    && ok unpair_refusal_masks_the_address_in_ci || bad unpair_refusal_masks_the_address_in_ci "$err"
PAIRED_NAME="MT Test Mic"

# Both address forms, any case; a name that only starts like the rig's is not it.
bt_addr_is_rig 08:D1:F9:00:00:01 "MT Test Mic" && bt_addr_is_rig 08-D1-F9-00-00-01 "MT Test Mic" \
    && ! bt_addr_is_rig 11-22-33-44-55-66 "MT Test Mic" && ! bt_addr_is_rig 08-d1-f9-00-00-02 "MT Test Mic" \
    && ok rig_address_forms || bad rig_address_forms "$(bt_paired_name 08:D1:F9:00:00:01 || echo none)"
[ "$(bt_addr_by_name "MT Test Mic")" = 08-d1-f9-00-00-01 ] && [ -z "$(bt_addr_by_name "Other")" ] \
    && ok address_by_name || bad address_by_name "got '$(bt_addr_by_name "MT Test Mic")'"
unset -f blueutil

# --- the app's own home ------------------------------------------------------------

H="$TMP/home/e2e-bt-headset-home.abc123" OUTSIDE="$TMP/home/outside"
mkdir -p "$H/Downloads/MeetingTranscriber/recordings" "$OUTSIDE" "$TMP/home/e2e-bt-headset-home.abc1234"
REC="$H/Downloads/MeetingTranscriber/recordings"
: >"$REC/20261211_144001_meta.json"; : >"$REC/20261211_144001_mic.wav"
ls -1 "$REC" >"$TMP/home/before"
[ -z "$(bt_new_sidecar "$REC" "$TMP/home/before")" ] && ok no_new_sidecar_yet || bad no_new_sidecar_yet "found one"
: >"$REC/20261211_150000_meta.json"; : >"$REC/20261211_150000_mic.wav"
[ "$(bt_new_sidecar "$REC" "$TMP/home/before")" = "$REC/20261211_150000_meta.json" ] \
    && ok the_new_sidecar_is_found || bad the_new_sidecar_is_found "got '$(bt_new_sidecar "$REC" "$TMP/home/before")'"
: >"$REC/20261211_150100_meta.json"
if bt_new_sidecar "$REC" "$TMP/home/before" >/dev/null 2>&1; then
    bad two_new_sidecars_are_not_one_recording "accepted"
else
    ok two_new_sidecars_are_not_one_recording
fi

# bt_path_inside: each check on its own. A plain prefix test passes the `..`
# and the sibling cases, a lexical one the symlink case; each of these fails
# on a version that lacks the check it names.
: >"$OUTSIDE/user.wav"; : >"$TMP/home/e2e-bt-headset-home.abc1234/sibling.wav"
ln -s "$OUTSIDE/user.wav" "$REC/link.wav"
ln -s "$OUTSIDE" "$H/Downloads/linked-dir"
bt_path_inside "$REC/20261211_150000_mic.wav" "$H" && ok a_file_in_the_home_is_inside || bad a_file_in_the_home_is_inside "refused"
for spec in \
    "dotdot_escape:$REC/../../../../outside/user.wav" \
    "symlinked_file_out:$REC/link.wav" \
    "symlinked_folder_out:$H/Downloads/linked-dir/user.wav" \
    "sibling_with_the_same_prefix:$TMP/home/e2e-bt-headset-home.abc1234/sibling.wav" \
    "the_home_itself:$H" \
    "missing_file:$REC/none.wav" \
    "empty_path:"; do
    name="${spec%%:*}" path="${spec#*:}"
    if bt_path_inside "$path" "$H"; then bad "path_inside_refuses_$name" "accepted $path"; else ok "path_inside_refuses_$name"; fi
done
# The controls: the escapes above really reach an existing file, so each
# refusal is the check's and not a missing file's.
[ -e "$REC/../../../../outside/user.wav" ] && [ -e "$REC/link.wav" ] && [ -e "$H/Downloads/linked-dir/user.wav" ] \
    && ok path_escapes_reach_real_files || bad path_escapes_reach_real_files "a fixture path does not exist"

# The home is removed only when it is the lane's own (e2e_is_lane_home).
e2e_is_lane_home "$H" e2e-bt-headset-home "$TMP/home" && ! e2e_is_lane_home "$OUTSIDE" e2e-bt-headset-home "$TMP/home" \
    && ! e2e_is_lane_home "$H/../outside" e2e-bt-headset-home "$TMP/home" \
    && ok only_the_lanes_home_is_its_own || bad only_the_lanes_home_is_its_own "e2e_is_lane_home"

# --- quitting the app -----------------------------------------------------------------

for spec in "0:0" "2:0" "1:1"; do
    QUIT_STATUS="${spec%%:*}"
    quit_running_app() { return "$QUIT_STATUS"; }
    st=0; err="$(bt_quit_app 2>&1)" || st=$?
    if [ "$st" = "${spec#*:}" ] && { [ "$QUIT_STATUS" != 2 ] || [[ "$err" == *"ended by signal"* ]]; }; then
        ok "quit_status_${QUIT_STATUS}_is_${spec#*:}"
    else
        bad "quit_status_${QUIT_STATUS}_is_${spec#*:}" "status $st: $err"
    fi
done
unset -f quit_running_app
# shellcheck source=../lib/e2e-helpers.sh
source "$ROOT/scripts/lib/e2e-helpers.sh"

# --- homes left behind -----------------------------------------------------------

P="$TMP/homes"
mkdir -p "$P" "$TMP/outside-old"
bt_dev_app_running() { return 1; }
OLDTIME=202601010000
old_home() { local h; h="$(bt_make_home "$P" e2e-bt-headset-home)"; touch -t "$OLDTIME" "$h"; echo "$h"; }
old_dir() { mkdir -p "$P/$1"; : >"$P/$1/.e2e-bt-headset-lane"; touch -t "$OLDTIME" "$P/$1"; }
OLD="$(old_home)" YOUNG="$(bt_make_home "$P" e2e-bt-headset-home)" KEPT="$(old_home)"
: >"$KEPT/.e2e-keep"; touch -t "$OLDTIME" "$KEPT"
# Each of these is old and holds the lane marker, and differs from a lane home
# in one thing only, which is all that keeps it.
old_dir e2e-bt-headset-home.backup            # a suffix of another length
old_dir e2e-bt-headset-home.d
old_dir e2e-bt-headset-home.abc-def-ghij      # the template's length, not its characters
mkdir -p "$P/e2e-bt-headset-home.nomarker1234"; touch -t "$OLDTIME" "$P/e2e-bt-headset-home.nomarker1234"
ln -s "$TMP/outside-old" "$P/e2e-bt-headset-home.linkedhome12"
: >"$TMP/outside-old/.e2e-bt-headset-lane"; touch -t "$OLDTIME" "$TMP/outside-old"
touch -h -t "$OLDTIME" "$P/e2e-bt-headset-home.linkedhome12"
out="$(bt_sweep_old_homes "$P" e2e-bt-headset-home)"
[ ! -e "$OLD" ] && ok old_home_is_removed || bad old_home_is_removed "$out"
[ -d "$YOUNG" ] && ok young_home_is_kept || bad young_home_is_kept "removed"
[ -d "$KEPT" ] && ok marked_home_is_kept || bad marked_home_is_kept "removed"
[ -d "$P/e2e-bt-headset-home.backup" ] && [ -d "$P/e2e-bt-headset-home.d" ] \
    && ok other_suffix_lengths_are_kept || bad other_suffix_lengths_are_kept "$out"
[ -d "$P/e2e-bt-headset-home.abc-def-ghij" ] && ok other_suffix_characters_are_kept || bad other_suffix_characters_are_kept "$out"
[ -d "$P/e2e-bt-headset-home.nomarker1234" ] && ok folder_without_the_lane_marker_is_kept || bad folder_without_the_lane_marker_is_kept "$out"
[ -L "$P/e2e-bt-headset-home.linkedhome12" ] && [ -d "$TMP/outside-old" ] && [ -e "$TMP/outside-old/.e2e-bt-headset-lane" ] \
    && ok a_symlinked_home_is_not_followed || bad a_symlinked_home_is_not_followed "$out"
[ "$(grep -c '^removed' <<<"$out")" = 1 ] && ok sweep_reports_what_it_removed || bad sweep_reports_what_it_removed "$out"

# A time in the future counts as now: kept, and set to now so it ages.
FUTURE="$(bt_make_home "$P" e2e-bt-headset-home)"; touch -t 209901010000 "$FUTURE"
bt_sweep_old_homes "$P" e2e-bt-headset-home >/dev/null
[ -d "$FUTURE" ] && [ "$(stat -f %m "$FUTURE")" -le "$(date +%s)" ] && ok future_time_is_clamped_to_now || bad future_time_is_clamped_to_now "$(stat -f %m "$FUTURE")"

# Asked right before: while a dev app runs, nothing is removed.
OLD2="$(old_home)"
bt_dev_app_running() { return 0; }
bt_sweep_old_homes "$P" e2e-bt-headset-home >/dev/null
bt_dev_app_running() { return 1; }
[ -d "$OLD2" ] && ok sweep_waits_for_a_running_app || bad sweep_waits_for_a_running_app "removed"

# A home that cannot be removed is a warning, and the sweep goes on.
mkdir -p "$OLD2/locked/inner"; : >"$OLD2/locked/inner/file"; chmod 500 "$OLD2/locked"; touch -t "$OLDTIME" "$OLD2"
OLD3="$(old_home)"
st=0; out="$(bt_sweep_old_homes "$P" e2e-bt-headset-home)" || st=$?
chmod 700 "$OLD2/locked"
[ "$st" = 0 ] && [[ "$out" == *WARNING* ]] && [ ! -e "$OLD3" ] && ok undeletable_old_home_only_warns || bad undeletable_old_home_only_warns "status $st: $out"

# The parent: TMPDIR without trailing slashes, however many.
[ "$(TMPDIR="$TMP/x//" bt_home_parent)" = "$TMP/x" ] && [ "$(TMPDIR=/ bt_home_parent)" = / ] \
    && ok home_parent_drops_trailing_slashes || bad home_parent_drops_trailing_slashes "$(TMPDIR="$TMP/x//" bt_home_parent)"

# A dangling `.e2e-keep` symlink still says keep.
DANGLE="$(old_home)"; ln -s "$TMP/nowhere" "$DANGLE/.e2e-keep"; touch -h -t "$OLDTIME" "$DANGLE"
bt_sweep_old_homes "$P" e2e-bt-headset-home >/dev/null
[ -d "$DANGLE" ] && ok dangling_keep_symlink_keeps || bad dangling_keep_symlink_keeps "removed"

# A home whose lane marker cannot be written is not left behind empty.
before="$(ls "$P" | wc -l)"
st=0; BT_HOME_LANE_MARKER=no-such-dir/marker bt_make_home "$P" e2e-bt-headset-home >/dev/null 2>&1 || st=$?
[ "$st" != 0 ] && [ "$(ls "$P" | wc -l)" = "$before" ] && ok failed_marker_leaves_no_home || bad failed_marker_leaves_no_home "status $st, $(ls "$P" | wc -l) entries, were $before"

# TMPDIR=/: the parent is `/`, and a home in it joins with one slash and is
# recognised as a lane home.
[ "$(bt_join / e2e-bt-headset-home.abcdefghijkl)" = /e2e-bt-headset-home.abcdefghijkl ] \
    && [ "$(bt_join "$P" x)" = "$P/x" ] \
    && bt_is_lane_home /e2e-bt-headset-home.abcdefghijkl e2e-bt-headset-home / \
    && ok root_tmpdir_home_is_recognised || bad root_tmpdir_home_is_recognised "$(bt_join / x 2>&1)"

# ... and both places that build a path from the parent use that join: with
# TMPDIR=/ bt_make_home asks mktemp for one slash, and the sweep looks at
# names with one slash. Seen through stubs that record what they were given;
# nothing is made in /.
mktemp() { echo "$2" >"$TMP/mktemp.arg"; return 1; }
bt_make_home / e2e-bt-headset-home >/dev/null 2>&1 || true
unset -f mktemp
[ "$(cat "$TMP/mktemp.arg")" = /e2e-bt-headset-home.XXXXXXXXXXXX ] \
    && ok make_home_in_root_joins_with_one_slash || bad make_home_in_root_joins_with_one_slash "$(cat "$TMP/mktemp.arg")"
bt_is_lane_home() { echo "$1" >>"$TMP/sweep.args"; return 1; }
rm -f "$TMP/sweep.args"
bt_sweep_old_homes / e2e-bt-headset-home >/dev/null
unset -f bt_is_lane_home
# shellcheck source=../lib/bt-headset.sh
source "$ROOT/scripts/lib/bt-headset.sh"
# The source brought back the real probe too: stub it again, or the tests
# below would depend on whether a dev app runs on this host.
bt_dev_app_running() { return 1; }
[ -s "$TMP/sweep.args" ] && ! grep -q '^//' "$TMP/sweep.args" && grep -q '^/e2e-bt-headset-home\.' "$TMP/sweep.args" \
    && ok sweep_in_root_joins_with_one_slash || bad sweep_in_root_joins_with_one_slash "$(cat "$TMP/sweep.args" 2>/dev/null)"

# The lane's own home at exit.
release_home() { bt_make_home "$P" e2e-bt-headset-home; }
H="$(release_home)"; out="$(bt_home_release "$H" false true)"
[ ! -e "$H" ] && [ -z "$out" ] && ok release_removes_a_stopped_apps_home || bad release_removes_a_stopped_apps_home "$out"
H="$(release_home)"; out="$(bt_home_release "$H" true true)"
[ -e "$H/.e2e-keep" ] && [[ "$out" == *"kept at"* ]] && ok release_keeps_and_marks || bad release_keeps_and_marks "$out"
H="$(release_home)"; out="$(bt_home_release "$H" false false)"
[ -d "$H" ] && [ ! -e "$H/.e2e-keep" ] && [[ "$out" == *"still running"* ]] && ok release_leaves_a_home_whose_app_did_not_stop || bad release_leaves_a_home_whose_app_did_not_stop "$out"
H="$(release_home)"
bt_dev_app_running() { return 0; }
out="$(bt_home_release "$H" false true)"
bt_dev_app_running() { return 1; }
[ -d "$H" ] && [[ "$out" == *"still running"* ]] && ok release_leaves_a_home_while_a_dev_app_runs || bad release_leaves_a_home_while_a_dev_app_runs "$out"
H="$(release_home)"; mkdir -p "$H/locked/inner"; : >"$H/locked/inner/file"; chmod 500 "$H/locked"
out="$(bt_home_release "$H" false true)"; chmod 700 "$H/locked"
[[ "$out" == WARNING*"6 hours old" ]] && ok release_of_an_undeletable_home_warns || bad release_of_an_undeletable_home_warns "$out"
# A keep marker that cannot be written: not reported as kept.
H="$(release_home)"; chmod 500 "$H"
out="$(bt_home_release "$H" true true 2>&1)"; chmod 700 "$H"
[[ "$out" == WARNING*"could not keep"* ]] && [[ "$out" != *"kept at"* ]] && [ "$(grep -c . <<<"$out")" = 1 ] \
    && ok release_unkeepable_home_says_so || bad release_unkeepable_home_says_so "$out"
unset -f bt_dev_app_running
# shellcheck source=../lib/bt-headset.sh
source "$ROOT/scripts/lib/bt-headset.sh"

# --- Parakeet's model, complete or not -------------------------------------------------

M="$TMP/model"
make_model() {
    rm -rf "$M"; local m
    for m in Preprocessor Encoder Decoder JointDecisionv3; do
        mkdir -p "$M/$m.mlmodelc/weights" "$M/$m.mlmodelc/analytics"
        : >"$M/$m.mlmodelc/coremldata.bin"
        printf 'program(1.0)\n{ x = const(path = string("@model_path/weights/weight.bin")); }\n' >"$M/$m.mlmodelc/model.mil"
        printf 'w' >"$M/$m.mlmodelc/weights/weight.bin"
    done
    : >"$M/parakeet_vocab.json"
}
missing() { bt_parakeet_cache_missing "$M"; }
make_model
[ -z "$(missing)" ] && ok complete_model_passes || bad complete_model_passes "$(missing)"
for m in Preprocessor Encoder Decoder JointDecisionv3; do
    make_model; rm "$M/$m.mlmodelc/coremldata.bin"
    [ "$(missing)" = "$m.mlmodelc" ] && ok "model_${m}_required" || bad "model_${m}_required" "$(missing)"
done
make_model; printf 'program(1.0)\n{ x = const(path = string("@model_path/weights/weight.bin"))' >"$M/Decoder.mlmodelc/model.mil"
[ "$(missing)" = Decoder.mlmodelc/model.mil ] && ok cut_short_model_mil_fails || bad cut_short_model_mil_fails "$(missing)"
make_model; : >"$M/Encoder.mlmodelc/weights/weight.bin"
[ "$(missing)" = Encoder.mlmodelc/weights/weight.bin ] && ok empty_weights_fail || bad empty_weights_fail "$(missing)"
make_model; rm "$M/Preprocessor.mlmodelc/model.mil"
[ "$(missing)" = Preprocessor.mlmodelc/model.mil ] && ok bundle_without_a_program_fails || bad bundle_without_a_program_fails "$(missing)"
make_model; rm "$M/parakeet_vocab.json"
[ "$(missing)" = parakeet_vocab.json ] && ok model_without_vocabulary_fails || bad model_without_vocabulary_fails "$(missing)"
make_model; : >"$M/Decoder.mlmodelc/weights/weight.bin.partial"
[ "$(missing)" = "partial download: Decoder.mlmodelc/weights/weight.bin.partial" ] \
    && ok model_with_a_partial_download_fails || bad model_with_a_partial_download_fails "$(missing)"
# A *.partial outside the four bundles is not theirs, as in FluidAudio.
make_model; : >"$M/other.partial"
[ -z "$(missing)" ] && ok partial_outside_the_bundles_is_ignored || bad partial_outside_the_bundles_is_ignored "$(missing)"
[ -n "$(bt_parakeet_cache_missing "$TMP/no-model")" ] && ok no_model_folder_fails || bad no_model_folder_fails "passed"
# The alternatives to a model.mil, as in FluidAudio: a non-empty
# model.espresso.net, or sub-bundles (with coremldata.bin, analytics aside)
# that each pass.
make_model; rm "$M/Decoder.mlmodelc/model.mil"; printf 'net' >"$M/Decoder.mlmodelc/model.espresso.net"
[ -z "$(missing)" ] && ok espresso_program_passes || bad espresso_program_passes "$(missing)"
make_model; rm "$M/Decoder.mlmodelc/model.mil"
mkdir -p "$M/Decoder.mlmodelc/sub/weights"; : >"$M/Decoder.mlmodelc/sub/coremldata.bin"
printf '{ x = string("@model_path/weights/weight.bin"); }\n' >"$M/Decoder.mlmodelc/sub/model.mil"; printf 'w' >"$M/Decoder.mlmodelc/sub/weights/weight.bin"
[ -z "$(missing)" ] && ok sub_bundle_program_passes || bad sub_bundle_program_passes "$(missing)"
: >"$M/Decoder.mlmodelc/sub/weights/weight.bin"
[ "$(missing)" = Decoder.mlmodelc/sub/weights/weight.bin ] && ok broken_sub_bundle_fails || bad broken_sub_bundle_fails "$(missing)"
# analytics holds a coremldata.bin but is no program: not taken for one.
make_model; rm "$M/JointDecisionv3.mlmodelc/model.mil"; : >"$M/JointDecisionv3.mlmodelc/analytics/coremldata.bin"
[ "$(missing)" = JointDecisionv3.mlmodelc/model.mil ] && ok analytics_is_not_a_sub_bundle || bad analytics_is_not_a_sub_bundle "$(missing)"

# --- the board's firmware -------------------------------------------------------------

# The lane runs only on the pinned release: its status ends in
# ver=<the release> fw=<the first 12 hex of its commit>, as the board shows it.
RELEASE_LINE="$(with_gap "$STATUS_LINE" none)"
[[ "$RELEASE_LINE" == *" ver=0.2.0 fw=e66ae47c4e45" ]] && [ -z "$(bt_preflight_board "$RELEASE_LINE")" ] \
    && ok release_v0_2_0_passes || bad release_v0_2_0_passes "$RELEASE_LINE: $(bt_preflight_board "$RELEASE_LINE")"
# id_fails <name> <ver or "" for none> <fw or "" for none> <words...>: the
# preflight refuses the board in one message that names what it reports, what
# is pinned, each of the words, and how to flash the release.
id_fails() {
    local name="$1" ver="$2" fw="$3" line msg w; shift 3
    line="${RELEASE_LINE% ver=*}"
    [ -z "$ver" ] || line="$line ver=$ver"
    [ -z "$fw" ] || line="$line fw=$fw"
    if ! msg="$(bt_preflight_board "$line")"; then bad "$name" "passed: $line"; return; fi
    for w in "$@" "reports ver=${ver:-none} fw=${fw:-none}" "not the pinned ver=0.2.0 fw=e66ae47c4e45" \
        "flash-release.sh v0.2.0" "mt-test-mic-v0.2.0.bin"; do
        [[ "$msg" == *"$w"* ]] || { bad "$name" "no '$w' in: $msg"; return; }
    done
    ok "$name"
}
PIN12=e66ae47c4e45
id_fails release_without_ver_is_refused "" "$PIN12" "no ver="
id_fails development_build_is_refused dev "$PIN12" "a development build"
id_fails another_release_is_refused 0.1.0 "$PIN12" "another release"
id_fails release_word_with_a_suffix_is_refused 0.2.0-rc1 "$PIN12" "another release"
id_fails firmware_without_fw_is_refused 0.2.0 "" "no fw="
id_fails firmware_unknown_is_refused 0.2.0 unknown "without its git HEAD"
id_fails firmware_dirty_is_refused 0.2.0 "$PIN12-dirty" "uncommitted changes"
id_fails firmware_of_another_commit_is_refused 0.2.0 3f3e8b45f219 "another commit"
id_fails firmware_longer_than_the_pin_is_refused 0.2.0 e66ae47c4e45e "another commit"
id_fails firmware_without_either_field_is_refused "" "" "no ver=" "no fw="
# Abridged from the status of a freshly flashed, unpaired board on v0.2.0
# with the fixture's clip (the board also prints auth_failures, rate, amp,
# mute, gap, tx, fill, nobuf, tx_err, sent, underruns, played and
# sched_gap). v0.2.0 added sco_link (the last audio link: type, interval in
# us, SCO MTU) between sco_seen and voice_fail. With it the board passes the
# preflight and the lane's clip check (against the sha the lane pins by
# default), its status raises no link problem, and each key reads its own
# field.
V020_LINE='status: bond=no peer=- link=down slc=down page=none sco=down tone=1000 sco_seen=0 sco_link=none voice_fail=never fail_link=none clip=c57a9d0b00f79c720626ff20329857af59dce4ba32f91ec445a23d327d8a8153 clip_frames=6635 play=tone ver=0.2.0 fw=e66ae47c4e45'
if msg="$(bt_preflight_board "$V020_LINE")"; then bad board_on_v0_2_0_passes_the_preflight "$msg"; else ok board_on_v0_2_0_passes_the_preflight; fi
LANE_CLIP_SHA="$(sed -n 's/^BT_CLIP_SHA="${E2E_BT_CLIP_SHA:-\([0-9a-f]*\)}"$/\1/p' "$ROOT/scripts/e2e-bt-headset.sh")"
rc=0; [ -n "$LANE_CLIP_SHA" ] && { BT_CLIP_SHA="$LANE_CLIP_SHA" bt_clip_problem "$V020_LINE" >/dev/null 2>&1 || rc=$?; }
[ -n "$LANE_CLIP_SHA" ] && [ "$rc" = 1 ] && ok board_on_v0_2_0_holds_the_lane_clip \
    || bad board_on_v0_2_0_holds_the_lane_clip "lane sha '${LANE_CLIP_SHA}', status $rc"
got=""
for k in link sco sco_seen sco_link voice_fail fail_link clip_frames play ver fw; do
    got="$got $k=$(bt_status_field "$V020_LINE" "$k" || echo '?')"
done
[ "$got" = " link=down sco=down sco_seen=0 sco_link=none voice_fail=never fail_link=none clip_frames=6635 play=tone ver=0.2.0 fw=e66ae47c4e45" ] \
    && ok v0_2_0_status_fields_read_by_key || bad v0_2_0_status_fields_read_by_key "$got"
# A key is matched at the start of a field only: sco_link= ends in link=,
# and sco_seen= and sco_link= start with sco, so with sco_link= placed first
# a reader that matched anywhere in a field would read the wrong value.
got=""
for k in link sco sco_link; do
    got="$got $k=$(bt_status_field 'status: sco_link=esco/3750/255 sco_seen=1 link=up sco=msbc' "$k" || echo '?')"
done
[ "$got" = " link=up sco=msbc sco_link=esco/3750/255" ] \
    && ok status_field_matches_whole_keys || bad status_field_matches_whole_keys "$got"
BT_STATUS_PROBLEM="" BT_SCO_SEEN_MAX=""
bt_status_seen "$V020_LINE"
[ -z "$BT_STATUS_PROBLEM" ] && [ "$BT_SCO_SEEN_MAX" = 0 ] \
    && ok v0_2_0_status_raises_no_link_problem || bad v0_2_0_status_raises_no_link_problem "problem=$BT_STATUS_PROBLEM seen=$BT_SCO_SEEN_MAX"
# The lane logs the board's firmware identity.
grep -qxF 'log "firmware: ver=$(bt_status_field "$BT_STATUS" ver || echo none) fw=$(bt_status_field "$BT_STATUS" fw || echo none)"' "$ROOT/scripts/e2e-bt-headset.sh" \
    && ok lane_logs_the_firmware || bad lane_logs_the_firmware "no ver= fw= log line in the lane"

# --- the board's clip ------------------------------------------------------------

# bt_clip_problem: a board without clip support runs the CVSD-only image,
# which carries the same ver= and fw= as the mSBC one; the message names the
# image to flash. The other cases keep their own advice. The fixture's sha and
# the address are set for these calls only.
clip_problem() { BT_CLIP_SHA=c57a9d0b BT_ADDR=08-d1-f9-00-00-01 bt_clip_problem "$@"; }
msg="$(clip_problem "${RELEASE_LINE/ clip=ab12/}")" || true
[[ "$msg" == *"no clip support"*"mt-test-mic-v0.2.0-cvsd.bin"*"mt-test-mic-v0.2.0.bin"*"flash-release.sh v0.2.0"* ]] \
    && ok clip_support_missing_names_the_msbc_image || bad clip_support_missing_names_the_msbc_image "$msg"
msg="$(clip_problem "${RELEASE_LINE/clip=ab12/clip=none}")" || true
[[ "$msg" == *"holds no clip"*"MIC_ADDR=08-d1-f9-00-00-01"*"scripts/clip.sh"* ]] && ok clip_missing_says_how_to_store_it || bad clip_missing_says_how_to_store_it "$msg"
msg="$(clip_problem "$RELEASE_LINE")" || true
[[ "$msg" == *"holds clip ab12, not the fixture's c57a9d0b"*"E2E_BT_CLIP_SHA=ab12"* ]] \
    && ok other_clip_is_named || bad other_clip_is_named "$msg"
rc=0; clip_problem "${RELEASE_LINE/clip=ab12/clip=c57a9d0b}" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && ok fixture_clip_passes || bad fixture_clip_passes "status $rc"
LANE_TEXT="$(cat "$ROOT/scripts/e2e-bt-headset.sh")"
has_line "$LANE_TEXT" 'if clip_problem="$(bt_clip_problem "$BT_STATUS")"; then fail "$clip_problem"; fi' \
    && ok lane_checks_the_clip || bad lane_checks_the_clip "no bt_clip_problem call failing the run"

# --- the scenario plan ------------------------------------------------------------

# bt_scenario_plan: what runs, in which order, and whether it is all of them.
# Nothing named, or a list holding `all`, runs all; reset always runs last.
plan() { ( bt_scenario_plan "$1"; echo "$SCENARIOS|$BT_ALL_SCENARIOS" ); }
for spec in "|clip gap a2dp reset|true|plan_nothing_named_runs_all" \
    " all|clip gap a2dp reset|true|plan_all_runs_all" \
    " clip all|clip gap a2dp reset|true|plan_list_with_all_counts_as_all" \
    " a2dp|a2dp|false|plan_named_scenario_runs_alone" \
    " reset clip|clip reset|false|plan_reset_runs_last"; do
    IFS="|" read -r requested want_s want_all name <<<"$spec"
    got="$(plan "$requested" 2>/dev/null)" || true
    [ "$got" = "$want_s|$want_all" ] && ok "$name" || bad "$name" "got '$got' for '$requested'"
done
# The lane takes its plan from there, and sets neither on its own.
has_line "$LANE_TEXT" 'bt_scenario_plan "$SCENARIOS"' && ! grep -qE '^[^#]*BT_ALL_SCENARIOS=' <<<"$LANE_TEXT" \
    && ok lane_plans_through_the_lib || bad lane_plans_through_the_lib "the lane sets the plan itself"

# --- scenarios that cannot run on this board ------------------------------------------

# bt_skip: a scenario that cannot run here is skipped and named in the final
# line when the lane runs them all, and fails when it was asked for by name.
# A skip returns 2, so a caller that does not return on it stops the lane
# under errexit rather than running the scenario on.
skip_run() {
    (
        log() { echo "LOG $*"; }
        fail() { echo "FAIL $*"; exit 1; }
        BT_SKIPPED="" rc=0
        BT_ALL_SCENARIOS="$1" bt_skip a2dp "no A2DP sink" || rc=$?
        echo "SKIPPED=$BT_SKIPPED status=$rc"
    ) || true
}
out="$(skip_run true)"
[[ "$out" == "LOG [a2dp] SKIP: no A2DP sink"*"SKIPPED= a2dp status="* ]] && ok skip_in_a_full_run_is_logged_and_kept || bad skip_in_a_full_run_is_logged_and_kept "$out"
[[ "$out" == *"status=2" ]] && ok skip_returns_a_distinct_status || bad skip_returns_a_distinct_status "$out"
out="$(skip_run false)"
[[ "$out" == "FAIL [a2dp] asked for with --scenario, but cannot run on this board: no A2DP sink" ]] \
    && ok skip_of_a_named_scenario_fails || bad skip_of_a_named_scenario_fails "$out"
# The lane's own scenario_a2dp, run with the steps after the skip stubbed:
# skipped, it runs none of them, and the lane goes on.
a2dp_run() {
    (
        log() { echo "LOG $*"; }
        fail() { echo "FAIL $*"; exit 1; }
        ensure_app() { echo RAN; }
        bt_restore_console() { echo RAN; }
        bt_link_watch_start() { echo RAN; }
        # shellcheck disable=SC2034 # read by scenario_a2dp and bt_skip
        HAS_A2DP=false BT_ALL_SCENARIOS=true BT_SKIPPED=""
        eval "$(body scenario_a2dp)"
        scenario_a2dp
        echo "WENT ON skipped=$BT_SKIPPED"
    ) 2>&1 || true
}
out="$(a2dp_run)"
[[ "$out" == "LOG [a2dp] SKIP: "*"WENT ON skipped= a2dp" ]] && [[ "$out" != *RAN* ]] \
    && ok skipped_a2dp_does_not_run || bad skipped_a2dp_does_not_run "$out"
# The final line names what was skipped, and a run in which nothing ran fails.
[ "$(bt_final_line "clip gap a2dp reset" " a2dp")" = "PASS (clip gap reset; skipped: a2dp)" ] \
    && ok final_line_names_the_skipped || bad final_line_names_the_skipped "$(bt_final_line "clip gap a2dp reset" " a2dp")"
[ "$(bt_final_line " clip gap reset" "")" = "PASS (clip gap reset)" ] \
    && ok final_line_without_skips || bad final_line_without_skips "$(bt_final_line " clip gap reset" "")"
rc=0; out="$(bt_final_line " a2dp" " a2dp")" || rc=$?
[ "$rc" = 1 ] && [[ "$out" == "nothing ran (skipped: a2dp)" ]] \
    && ok final_line_fails_when_nothing_ran || bad final_line_fails_when_nothing_ran "status $rc: $out"
has_line "$LANE_TEXT" 'if final="$(bt_final_line "$SCENARIOS" "$BT_SKIPPED")"; then log "$final"; else fail "$final"; fi' \
    && ok lane_fails_when_nothing_ran || bad lane_fails_when_nothing_ran "the final line's status is not checked"
# The hint says what can carry an A2DP sink: a local build, accepted only as the release.
hint="$(bt_a2dp_missing 2>/dev/null)" || true
[[ "$hint" == *"no A2DP sink"*"no release image has one"*"clean checkout of tag v0.2.0 with its tags fetched"*"ver=dev"* ]] \
    && [ "$(grep -o "A2DP sink" <<<"$hint" | wc -l | tr -d ' ')" = 1 ] \
    && ok a2dp_hint_names_the_local_build || bad a2dp_hint_names_the_local_build "$hint"

# --- a named scenario the board cannot run, before pairing ------------------------------

# bt_plan_problem: asked for by name, a2dp on a board without an A2DP sink
# fails in the preflight with the message the skip would give, not after
# pairing and the other scenarios.
plan_problem() { ( bt_scenario_plan "$1"; bt_plan_problem "$2" ); }
A2DP_LINE="$RELEASE_LINE a2dp=idle"
msg="$(plan_problem " a2dp" "$RELEASE_LINE")" || true
[ "$msg" = "[a2dp] asked for with --scenario, but cannot run on this board: $(bt_a2dp_missing)" ] \
    && ok named_a2dp_without_a_sink_fails_early || bad named_a2dp_without_a_sink_fails_early "$msg"
for spec in "|$RELEASE_LINE|all_without_a_sink_goes_on" " a2dp|$A2DP_LINE|named_a2dp_with_a_sink_goes_on" \
    " clip reset|$RELEASE_LINE|other_named_scenarios_go_on"; do
    IFS="|" read -r requested line name <<<"$spec"
    rc=0; plan_problem "$requested" "$line" >/dev/null || rc=$?
    [ "$rc" = 1 ] && ok "$name" || bad "$name" "status $rc"
done
# The lane checks it before pairing.
plan_at="$(grep -nxF 'if plan_problem="$(bt_plan_problem "$BT_STATUS")"; then fail "$plan_problem"; fi' <<<"$LANE_TEXT" | cut -d: -f1)" || true
# The first line of code that pairs or reads the pairing, not a comment.
pair_at="$(grep -nE '^[^#]*(bt_pair|bt_mac_paired)([^_[:alnum:]]|$)' <<<"$LANE_TEXT" | head -1 | cut -d: -f1)" || true
[ -n "$plan_at" ] && [ -n "$pair_at" ] && [ "$plan_at" -lt "$pair_at" ] \
    && ok lane_checks_the_plan_before_pairing || bad lane_checks_the_plan_before_pairing "plan check at '${plan_at}', pairing at '${pair_at}'"

# --- the board's scripts ------------------------------------------------------------------

# bt_rig_fetch: the archive of the pinned commit, served by a stand-in for
# curl only at that commit's URL; anything else is a failed download.
mkdir -p "$TMP/rigsrc/mt-test-mic-$BT_RIG_SHA/scripts" "$TMP/fetched" "$TMP/fetched2"
: >"$TMP/rigsrc/mt-test-mic-$BT_RIG_SHA/scripts/mic_serial.py"
: >"$TMP/rigsrc/mt-test-mic-$BT_RIG_SHA/scripts/pair.sh"
: >"$TMP/rigsrc/mt-test-mic-$BT_RIG_SHA/scripts/common.sh"
tar -czf "$TMP/rig.tar.gz" -C "$TMP/rigsrc" "mt-test-mic-$BT_RIG_SHA"
fetch() {
    (
        curl() { [[ "${*: -1}" == */archive/$BT_RIG_SHA.tar.gz ]] && [ "${CURL_FAILS:-}" != 1 ] && cat "$TMP/rig.tar.gz"; }
        unset E2E_BT_RIG_DIR
        bt_rig_fetch "$1" || exit $?
        echo "$BT_RIG"
    )
}
rc=0; got="$(fetch "$TMP/fetched" 2>/dev/null)" || rc=$?
[ "$rc" = 0 ] && [ "$got" = "$TMP/fetched/mt-test-mic-$BT_RIG_SHA" ] \
    && [ -f "$got/scripts/mic_serial.py" ] && [ -f "$got/scripts/pair.sh" ] && [ -f "$got/scripts/common.sh" ] \
    && ok rig_fetch_takes_the_commits_archive || bad rig_fetch_takes_the_commits_archive "status $rc, BT_RIG=$got"
rc=0; CURL_FAILS=1 fetch "$TMP/fetched2" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && ok rig_fetch_fails_with_the_download || bad rig_fetch_fails_with_the_download "status $rc"

# --- the lane's launch settings ----------------------------------------------------------

settings="$(bt_lane_settings true 08-D1-F9-00-00-01:input)"
for want in recordOnly=true micDeviceUID=08-D1-F9-00-00-01:input transcriptionEngine=parakeet parakeetLanguage=de \
    terminologyRulesText= terminologyRulesFilePath= terminologyRulesFileBookmark= startRecordingsMicMuted=false; do
    grep -qx -- "$want" <<<"$settings" && ok "settings_pin_${want%%=*}" || bad "settings_pin_${want%%=*}" "$settings"
done
# Every key is one launch_dev_app knows how to pass.
unknown="$(while IFS= read -r kv; do _e2e_launch_setting "${kv%%=*}" >/dev/null || echo "${kv%%=*}"; done <<<"$settings")"
[ -z "$unknown" ] && ok settings_all_passable || bad settings_all_passable "$unknown"

# --- the app's count of microphone give-ups, read from /state --------------------

# The verdict itself (mic_give_up_verdict) is tested by test_mic_give_up.sh.
health() { jq -cn --argjson h "$1" '{watchState: "idle", channelHealth: $h}'; }

# bt_mic_give_up_check: what the lane does with each verdict. <went on> is
# whether the lane carried on after it.
check_give_up() {
    local name="$1" want="$2" went_on="$3" out went=no
    out="$(
        log() { echo "LOG $*"; }
        fail() { echo "FAIL $*"; exit 1; }
        bt_mic_give_up_check reset "$4"
        echo "WENT ON"
    )" || true
    [[ "$out" != *"WENT ON" ]] || went=yes
    if [[ "$out" == "$want"* ]] && [ "$went" = "$went_on" ]; then
        ok "$name"
    else
        bad "$name" "$out"
    fi
}
check_give_up give_up_check_clean_goes_on_silently "WENT ON" yes "$(health '{"micGiveUpCount": 0}')"
check_give_up give_up_check_gave_up_fails "FAIL [reset] the app says the microphone gave up 1 time(s)" no \
    "$(health '{"micGiveUpCount": 1}')"
check_give_up give_up_check_missing_count_fails "FAIL [reset] /state carries no count of microphone give-ups" no \
    "$(health '{}')"

# --- bt_redact_app_state -------------------------------------------------------

# The evidence copy of /state keeps the capture event log, which is where a
# silent device switch shows (issue #1107), typed and with tokens only.
cat >"$TMP/bt-state.json" <<'JSON'
{"watchState": "recording", "settings": {"recording": {"micDeviceUID": "AC-3E-B1-55-0F-2A:input"}},
 "channelHealth": {"micGiveUpCount": 0, "micFault": null, "eventsDropped": 2,
   "events": [{"channel": "mic", "kind": "restart", "wallSeconds": 12.5, "trackSeconds": 12, "reason": "deliveryRateChange"},
              {"channel": "mic", "kind": "defaultInputChange", "wallSeconds": 3,
               "deviceBefore": "dev-1f0c9a2e", "deviceAfter": "AC-3E-B1-55-0F-2A:input"}]},
 "notifications": [{"title": "Capture Channel Lost", "body": "AC-3E-B1-55-0F-2A", "postedAt": "t", "posted": true}]}
JSON
bt_redact_app_state <"$TMP/bt-state.json" >"$TMP/bt-state.out"
if ! grep -q "3E-B1" "$TMP/bt-state.out" \
    && jq -e '.channelHealth.micGiveUpCount == 0 and .channelHealth.eventsDropped == 2
        and .channelHealth.events[0].reason == "deliveryRateChange" and .channelHealth.events[0].trackSeconds == 12
        and .channelHealth.events[1].deviceBefore == "dev-1f0c9a2e" and .channelHealth.events[1].deviceAfter == null
        and .notifications == [{title: "Capture Channel Lost", postedAt: "t", posted: true}]' "$TMP/bt-state.out" >/dev/null; then
    ok evidence_state_keeps_the_capture_event_log
else
    bad evidence_state_keeps_the_capture_event_log "$(cat "$TMP/bt-state.out")"
fi
# The lane's evidence goes through that redaction.
grep -qF 'bt_redact_app_state <<<"$STATE_BODY"' "$ROOT/scripts/e2e-bt-headset.sh" \
    && ok lane_evidence_uses_the_redaction || bad lane_evidence_uses_the_redaction "save_app_evidence does not call bt_redact_app_state"

COMPLETED=1
echo "All $PASSED tests passed."
