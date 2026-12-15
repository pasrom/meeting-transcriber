#!/bin/bash
# Regression test for the Bluetooth headset lane's readers of what the app
# wrote: scripts/lib/tone_track.py (the tone and the reset in a microphone
# track), scripts/lib/clip_gap.py (a gap in the middle of the clip) and
# scripts/lib/transcript_wer.py (the transcript against the reference), on
# synthetic tracks and on tracks built from the fixture. A file of its own so
# that the shell helpers' tests stay apart from these, which start Python for
# every case. Even so it takes several seconds, over the second ci.yml asks of
# a script test, and test_bt_headset_helpers.sh more still.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-bt-headset-tracks.XXXXXX")"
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

# --- tone_track.py ---------------------------------------------------------------------

# track <out> <seconds>:<1000|440|quiet|noise|zero>... at 8 kHz, 16-bit mono.
track() {
    python3 -I - "$@" <<'PY'
import math, random, struct, sys, wave
out, rate, data, t = sys.argv[1], 8000, bytearray(), 0
random.seed(7)
for spec in sys.argv[2:]:
    secs, what = spec.split(":")
    for _ in range(int(float(secs) * rate)):
        if what == "zero": v = 0
        elif what == "quiet": v = random.randint(-3, 3)
        elif what == "noise": v = int(random.gauss(0, 2000))
        else: v = int(8000 * math.sin(2 * math.pi * float(what) * t / rate))
        t += 1
        data += struct.pack("<h", max(-32768, min(32767, v)))
with wave.open(out, "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate); w.writeframes(bytes(data))
PY
}
tone_track() { python3 -I "$ROOT/scripts/lib/tone_track.py" "$@" >"$TMP/tt.out"; }
expect_tt() {
    local name="$1" want="$2" st=0
    shift 2
    tone_track "$@" || st=$?
    if [ "$st" = "$want" ]; then ok "$name"; else bad "$name" "exit $st, expected $want: $(grep -v '^  ' "$TMP/tt.out" | tr '\n' '|')"; fi
}

# The gap scenario: the board holds the clip at its position during a gap and
# goes on after it, so the track is the fixture with silence inserted. Built
# from the fixture itself: the link opening 1.3 s late, 3 s inserted at 16 s,
# inside the fixture's longest stretch of speech (15.0 s to 18.0 s).
FIXTURE="$ROOT/app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav"
# clip_track <out> <mode> [cut]: the clip goes on after the gap (resume),
# starts over (restart), or goes on but with 2 s silenced right after the gap
# (silence_after) or 5 s later (silence_later), 6 dB quieter throughout
# (quieter), or without its last 5 s (short); gain<dB> scales it all by that
# many dB, garble scales each 50 ms by a random gain around -8 dB (seeded).
# [cut] moves the gap from 16 s.
clip_track() {
    python3 -I - "$FIXTURE" "$@" <<'PY'
import array, random, sys, wave
fixture, out, mode = sys.argv[1:4]
with wave.open(fixture) as w:
    rate, data = w.getframerate(), w.readframes(w.getnframes())
zeros = lambda s: b"\0\0" * int(s * rate)
sec = lambda s: int(round(s * rate)) * 2
cut = sec(float(sys.argv[4]) if len(sys.argv) > 4 else 16)
rest = data if mode == "restart" else data[cut:]
if mode == "silence_after":
    rest = zeros(2) + rest[sec(2):]
elif mode == "silence_later":
    rest = rest[:sec(5)] + zeros(2) + rest[sec(7):]
elif mode == "short":
    rest = rest[:len(rest) - sec(5)]
body = zeros(1.3) + data[:cut] + zeros(3) + rest + zeros(1)
if mode == "quieter":
    a = array.array("h"); a.frombytes(body)
    body = array.array("h", (x // 2 for x in a)).tobytes()
elif mode.startswith("gain") or mode == "garble":
    a = array.array("h"); a.frombytes(body)
    random.seed(7)
    blk = int(0.05 * rate)
    gains = [random.gauss(-8, 16) for _ in range(len(a) // blk + 1)]
    # One factor per 50 ms block, not per sample.
    factors = [10 ** ((float(mode[4:]) if mode != "garble" else min(gdb, 6)) / 20) for gdb in gains]
    body = array.array("h", (max(-32768, min(32767, int(round(x * factors[i // blk])))) for i, x in enumerate(a))).tobytes()
with wave.open(out, "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate)
    w.writeframes(body)
PY
}
expect_cg() {
    local name="$1" want="$2" st=0
    shift 2
    python3 -I "$ROOT/scripts/lib/clip_gap.py" "$@" >"$TMP/cg.out" || st=$?
    if [ "$st" = "$want" ]; then ok "$name"; else bad "$name" "exit $st, expected $want: $(tr '\n' '|' <"$TMP/cg.out")"; fi
}
clip_track "$TMP/clipgap.wav" resume
expect_cg clip_gap_where_and_as_long_as_made 0 "$TMP/clipgap.wav" "$FIXTURE" --expect-gap 3 --expect-at 16 --at-tolerance 0.3
expect_cg clip_gap_at_another_place_fails 1 "$TMP/clipgap.wav" "$FIXTURE" --expect-gap 3 --expect-at 17 --at-tolerance 0.3
expect_cg clip_gap_of_another_length_fails 1 "$TMP/clipgap.wav" "$FIXTURE" --expect-gap 2 --expect-at 16 --at-tolerance 0.3
# The stop is judged against the board's position with the tolerance itself:
# stops on window edges, which the track shows exactly; 0.30 s either side of
# 16.00 s pass and 0.35 s fail.
for spec in 16.30:0 16.35:1 15.70:0 15.65:1; do
    clip_track "$TMP/tol.wav" resume "${spec%%:*}"
    expect_cg "clip_gap_held_at_${spec%%:*}_reported_16.00_gives_${spec#*:}" "${spec#*:}" "$TMP/tol.wav" "$FIXTURE" \
        --expect-gap 3 --expect-at 16.00 --at-tolerance 0.3
done
# Within reach of one of the fixture's own pauses a stop cannot be placed: the
# track goes quiet where the pause begins, whether the clip stopped there,
# inside the pause or right after it. Such a position is reported as
# unmeasurable (exit 3), neither passed nor failed: inside the pause from
# 21.05 s to 22.0 s; 0.35 s before the pause from 24.65 s to 26.55 s, where a
# stop at 26.595 s showed at 24.65 s and was accepted 2.245 s off; and at the
# pause's end, where the board's 0.01 s rounding put 21.9975 s at 22.00.
for spec in 21.6:21.6 26.595:24.35 21.9975:22.00; do
    clip_track "$TMP/reach.wav" resume "${spec%%:*}"
    expect_cg "clip_gap_held_at_${spec%%:*}_reported_${spec#*:}_is_unmeasurable" 3 "$TMP/reach.wav" "$FIXTURE" \
        --expect-gap 3 --expect-at "${spec#*:}" --at-tolerance 0.3
done
# The reach is the tolerance plus one window: 16.00 s is judged with 0.3 s,
# but with 1.0 s (a gap whose answer was lost) the pause before 15.0 s is in
# reach.
expect_cg clip_gap_reach_grows_with_the_tolerance 3 "$TMP/clipgap.wav" "$FIXTURE" --expect-gap 3 --expect-at 16 --at-tolerance 1.0
# --reach sets it apart from the tolerance, for the lane's measuring runs.
expect_cg clip_gap_reach_apart_from_the_tolerance 0 "$TMP/clipgap.wav" "$FIXTURE" --expect-gap 3 --expect-at 16 --at-tolerance 1e9 --reach 0.3
# The positions a gap can be judged at, longest stretch first, for the lane.
got="$(python3 -I "$ROOT/scripts/lib/clip_gap.py" targets "$FIXTURE" --at-tolerance 0.3 | head -1)"
[ "$got" = "15.35 17.64" ] && ok clip_gap_targets_longest_first || bad clip_gap_targets_longest_first "got '$got'"

# Over every hold on a 7.5 ms frame of the clip and every stop the track can
# show for it (in the window the stop falls in or the one after, or at the
# start of the pause that window belongs to): no hold within the tolerance
# plus one window of a pause is judged, and no stop is accepted further than
# the tolerance plus one window from its hold.
if python3 -I - "$ROOT/scripts/lib" "$FIXTURE" >"$TMP/sweep.out" <<'PY'
import bisect
import sys
sys.path.insert(0, sys.argv[1])
import clip_gap
fixture = clip_gap.envelope(sys.argv[2], 0.05)
W, TOL, QUIET = 50, 300, -50.0
quiet = [db < QUIET for db in fixture]
def near_pause(h):
    """Any quiet window within reach, worked out apart from clip_gap."""
    lo, hi = h - TOL - W, h + TOL + W
    return any(q and j * W <= hi and (j + 1) * W > lo for j, q in enumerate(quiet))
def shown(s):
    """Where the track can show a stop at s ms."""
    k = s // W
    run = k
    while run > 0 and quiet[run - 1]:
        run -= 1
    return {run * W} if s % W == 0 else {run * W, (k + 1) * W}
holds = [f * 15 // 2 for f in range(len(fixture) * W * 2 // 15)]
verdict = {h: clip_gap.position_verdict(fixture, h, h, TOL, TOL, W, QUIET) for h in holds}
mismatched = [h for h in holds if near_pause(h) != (verdict[h] == "unmeasurable")]
judged = [h for h in holds if verdict[h] != "unmeasurable"]
worst = 0
for s in holds:
    for m in shown(s):
        # Only holds within the tolerance plus a window of m can accept it.
        lo, hi = bisect.bisect_left(judged, m - TOL - W), bisect.bisect_right(judged, m + TOL + W)
        for h in judged[lo:hi]:
            if clip_gap.position_verdict(fixture, m, h, TOL, TOL, W, QUIET) == "ok":
                worst = max(worst, abs(s - h))
print("holds %d, judged %d, reach mismatches %d, worst accepted error %d ms"
      % (len(holds), len(judged), len(mismatched), worst))
sys.exit(0 if not mismatched and judged and worst <= TOL + W else 1)
PY
then ok clip_gap_judges_only_where_measurable; else bad clip_gap_judges_only_where_measurable "$(tail -3 "$TMP/sweep.out" | tr '\n' '|')"; fi

clip_track "$TMP/restart.wav" restart
expect_cg clip_that_starts_over_fails 1 "$TMP/restart.wav" "$FIXTURE" --expect-gap 3 --expect-at 16 --at-tolerance 0.3
# Each of these keeps the gap's length and place and fails on the rest of the
# track, with the lane's thresholds.
# The reason is pinned per track. Not caught, and accepted: silence put into
# one of the fixture's own pauses, which leaves the track nearly as it was
# (1 s of zeros at 3 of 14 positions stays under the per-window limit); the
# speech, which is what the lane is about, is untouched there.
for spec in "silence_after:window at 20." "silence_later:window at 26." "quieter:off the fixture's level" "short:speech ends at"; do
    mode="${spec%%:*}" reason="${spec#*:}"
    clip_track "$TMP/$mode.wav" "$mode"
    expect_cg "clip_${mode}_fails" 1 "$TMP/$mode.wav" "$FIXTURE" --expect-gap 3 --expect-at 16 --at-tolerance 0.3 \
        --max-mismatch 6 --max-chunk-mismatch 12 --max-level-offset 3 --end-tolerance 0.5
    grep '^VIOLATION' "$TMP/cg.out" | grep -qF "$reason" \
        || bad "clip_${mode}_fails" "no violation for '$reason': $(grep '^VIOLATION' "$TMP/cg.out" | tr '\n' '|')"
done

# The reset scenario: the marker ends at the reset, a stretch of fallback
# microphone and bridged zeros, then the 1 kHz tone of a freshly booted board.
track "$TMP/reset.wav" 1:zero 3:1000 4:440 3:noise 5:zero 8:1000
expect_tt recovery_within_the_bound 0 "$TMP/reset.wav" --check recovery --expect-offset 4 --max-gap 10 --min-tail 5
expect_tt recovery_too_slow_fails 1 "$TMP/reset.wav" --check recovery --expect-offset 4 --max-gap 6 --min-tail 5
expect_tt reset_at_another_place_fails 1 "$TMP/reset.wav" --check recovery --expect-offset 6 --max-gap 10 --min-tail 5
track "$TMP/never.wav" 1:zero 3:1000 4:440 10:noise
expect_tt tone_never_back_fails 1 "$TMP/never.wav" --check recovery --expect-offset 4 --max-gap 30
# Back, but lost again: the tail must hold the tone.
track "$TMP/flaky.wav" 1:zero 3:1000 4:440 3:zero 2:1000 6:zero
expect_tt tone_that_does_not_hold_fails 1 "$TMP/flaky.wav" --check recovery --expect-offset 4 --max-gap 10 --min-tail 5
# No 1 kHz before the marker: not the headset's track.
track "$TMP/foreign.wav" 3:noise 4:440 3:zero 8:1000
expect_tt track_without_the_board_tone_fails 1 "$TMP/foreign.wav" --check recovery --expect-offset 4 --max-gap 10
expect_tt unreadable_track_is_2 2 "$TMP/missing.wav" --check recovery
# A tone with a gap is not the clip with a gap: both halves must be the fixture.
track "$TMP/tonegap.wav" 2:1000 3:zero 8:1000
expect_cg a_tone_is_not_the_clip 1 "$TMP/tonegap.wav" "$FIXTURE" --expect-gap 3 --expect-at 16 --at-tolerance 0.3

# --- transcript_wer.py ----------------------------------------------------------------

wer() { python3 -I "$ROOT/scripts/lib/transcript_wer.py" "$@"; }
printf '[00:00] Me: Guten Tag, willkommen zum Projekt-Meeting.\n[00:05] Me: Ich möchte den Status berichten.\n' >"$TMP/ref.txt"
printf '[Recording note]\n[00:01] guten tag willkommen zum projekt meeting\n[1:00:06] SPEAKER_0: ich möchte den status berichten heute\n' >"$TMP/hyp.txt"
got="$(wer "$TMP/ref.txt" "$TMP/hyp.txt" --max-wer 0.2)" \
    && [[ "$got" == "wer=0.091 recall=1.000 ref_words=11 hyp_words=12"* ]] \
    && ok wer_ignores_stamps_labels_and_notes || bad wer_ignores_stamps_labels_and_notes "got '$got'"
st=0; got="$(wer "$TMP/ref.txt" "$TMP/hyp.txt" --max-wer 0.05)" || st=$?
[ "$st" = 1 ] && [[ "$got" == *VIOLATION* ]] && ok wer_above_the_limit_fails || bad wer_above_the_limit_fails "exit $st: $got"
printf '[00:00] Me: Guten Tag.\n' >"$TMP/short.txt"
got="$(wer "$TMP/ref.txt" "$TMP/short.txt")" && [[ "$got" == "wer=0.818 recall=0.182"* ]] \
    && ok missing_words_lower_the_recall || bad missing_words_lower_the_recall "got '$got'"
# A colon inside the spoken text is not a label.
printf '[00:00] Me: Wir sagen: Danke.\n' >"$TMP/colon.txt"
got="$(wer "$TMP/colon.txt" "$TMP/colon.txt")" && [[ "$got" == *"ref_words=3 "* ]] \
    && ok colon_in_text_is_kept || bad colon_in_text_is_kept "got '$got'"
: >"$TMP/empty.txt"
st=0; wer "$TMP/empty.txt" "$TMP/hyp.txt" >/dev/null || st=$?
[ "$st" = 2 ] && ok empty_reference_is_2 || bad empty_reference_is_2 "exit $st"

# --- the damaged-track label on clip_gap.py's own output ---------------------

# shellcheck source=../lib/e2e-helpers.sh
source "$ROOT/scripts/lib/e2e-helpers.sh"
# shellcheck source=../lib/bt-headset.sh
source "$ROOT/scripts/lib/bt-headset.sh"
# shellcheck disable=SC2034 # read by bt_gap_damaged
{
    GAP_DAMAGED_OFFSET_DB=-6 GAP_MAX_MISMATCH_DB=6 GAP_DAMAGED_SPREAD_DB=8
}
# judge_track <track>: clip_gap.py with the lane's limits, its output in
# $TMP/judged.txt and its status in JUDGED.
judge_track() {
    JUDGED=0
    python3 -I "$ROOT/scripts/lib/clip_gap.py" "$1" "$FIXTURE" --expect-gap 3 --expect-at 16 --at-tolerance 0.3 \
        --max-mismatch 6 --max-chunk-mismatch 12 --max-level-offset 3 >"$TMP/judged.txt" || JUDGED=$?
}
# A track that is only quieter fails on its level, as it should, and is not
# labelled a damaged track: its mismatch equals its level offset, its spread
# is near 0.
for gain in -6.5 -8 -12 -20; do
    clip_track "$TMP/gain.wav" "gain$gain"
    judge_track "$TMP/gain.wav"
    if [ "$JUDGED" = 1 ] && ! bt_gap_damaged "$TMP/judged.txt"; then ok "pure_gain_${gain}_db_is_not_damaged"
    else bad "pure_gain_${gain}_db_is_not_damaged" "exit $JUDGED: $(grep -E '^(level|spread|before|after)' "$TMP/judged.txt" | tr '\n' '|')"; fi
done
# A garbled track, every 50 ms at its own gain around -8 dB, spreads in both
# halves and is the damaged pattern.
clip_track "$TMP/garble.wav" garble
judge_track "$TMP/garble.wav"
if [ "$JUDGED" = 1 ] && bt_gap_damaged "$TMP/judged.txt"; then ok garbled_track_is_damaged
else bad garbled_track_is_damaged "exit $JUDGED: $(grep -E '^(level|spread|before|after)' "$TMP/judged.txt" | tr '\n' '|')"; fi
# The clean track: a spread far below the margin in both halves.
judge_track "$TMP/clipgap.wav"
awk '/^spread/ { exit !($(NF - 4) + 0 < 1 && $(NF - 1) + 0 < 1) }' "$TMP/judged.txt" \
    && ok clean_track_spread_is_small || bad clean_track_spread_is_small "$(grep '^spread' "$TMP/judged.txt")"

COMPLETED=1
echo "All $PASSED tests passed."
