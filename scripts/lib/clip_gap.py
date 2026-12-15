#!/usr/bin/env python3
"""Finds a gap made in the middle of a clip in a recorded track, for the
Bluetooth headset e2e lane (scripts/e2e-bt-headset.sh).

The lane's test headset plays a clip (the fixture, bit-exact as mSBC frames)
and, on `gap <ms>`, holds it at its position, sends silence, and goes on where
it stopped. So the track is the fixture, shifted by when the link opened, with
a stretch of silence inserted. This reads both as level envelopes (RMS per
--window seconds, in dBFS, floored at -60) and:

  * takes the longest quiet stretch (below --quiet-dbfs) between the first and
    the last speech of the track as the gap;
  * aligns the track before the gap and the track after it with the fixture,
    each on its own (least mean level difference over the lags that keep the
    segment inside the fixture);
  * reports the gap's length, the fixture time at which the clip stopped (the
    gap's start in the track minus the first alignment), and the shift between
    the two alignments, which is the length of the inserted silence;
  * reports, over the fixture's speech, each half's mismatch (mean absolute
    level difference), the level offset (their signed mean) and each half's
    spread (mean absolute difference around that half's own mean): a track
    only quieter or louder has a mismatch as large as its offset and a spread
    near 0, a garbled one spreads.

A stop is placed only where the fixture speaks around it. Near one of the
fixture's own pauses the track goes quiet where the pause begins, whether the
clip stopped there, inside the pause or right after it, so a stop just after
a pause reads as one at its start, seconds away. So when any quiet window of
the fixture lies within --reach (default: --at-tolerance) plus one window of
--expect-at, the position is reported as unmeasurable, exit 3, and nothing is
judged: the lane's gap scenario fails. Otherwise a stop the track
shows within the tolerance is at most the tolerance plus one window off on the
window grid; the board's 0.01 s rounding and where the link's start falls
within a window add up to about one window more (0.375 s was the worst found
at a 0.3 s tolerance).
Positions are compared in whole milliseconds, so a stop exactly at the
tolerance passes.

Checks: the shift is --expect-gap seconds within --gap-tolerance (a clip that
restarted from its start instead of going on, or that skipped, fails here);
the quiet stretch is at least that long less the tolerance; the clip stopped at
fixture time --expect-at within --at-tolerance; both halves match the fixture
within --max-mismatch dB on average over the windows where the fixture speaks
(the speech after the gap is the fixture's, not anything else) and their
signed mean, the level offset, is
within --max-level-offset dB; the speech ends where the whole clip, shifted by
the gap, ends, within --end-tolerance (a track cut short fails here); and,
window by window (--chunk seconds), the track matches what the board sent, the
fixture with the silence inserted, within --max-chunk-mismatch dB on average
(a stretch silenced or replaced anywhere, a gap that runs on into the speech
after it, fails here even when the averages over a whole half still pass).

clip_gap.py TRACK FIXTURE --expect-gap S --expect-at S [options]
Prints the readings, then one line per violation; exit 0 when there is none,
1 otherwise, 2 for an unreadable file, 3 for an unmeasurable position.

clip_gap.py targets FIXTURE [--at-tolerance S] [--reach S] [--window S]
Prints the ranges of positions that can be judged, "FROM TO" in seconds, one
per line, longest first. Stdlib only.
"""

import argparse
import array
import math
import sys
import wave

FLOOR = -60.0


def envelope(path, window_s):
    with wave.open(path, "rb") as w:
        if w.getsampwidth() != 2:
            raise ValueError("%s: not 16-bit PCM" % path)
        channels, rate = w.getnchannels(), w.getframerate()
        raw = w.readframes(w.getnframes())
    samples = array.array("h")
    samples.frombytes(raw[:len(raw) - len(raw) % 2])
    if sys.byteorder != "little":
        samples.byteswap()
    if channels > 1:
        samples = samples[::channels]
    size = max(1, int(round(window_s * rate)))
    env = []
    for start in range(0, len(samples) - size + 1, size):
        energy = sum(x * x for x in samples[start:start + size])
        rms = math.sqrt(energy / size) / 32768.0
        env.append(max(FLOOR, 20 * math.log10(rms)) if rms > 0 else FLOOR)
    return env


def align(track, fixture, lo, hi, min_overlap):
    """(lag, mismatch): the lag L in windows that best matches track[lo:hi]
    with fixture[lo - L:hi - L], and the mean level difference there."""
    best = (None, float("inf"))
    for lag in range(lo - len(fixture) + 1, hi):
        total = count = 0
        for i in range(lo, hi):
            j = i - lag
            if 0 <= j < len(fixture):
                total += abs(track[i] - fixture[j])
                count += 1
        if count >= min_overlap * (hi - lo) and count:
            mismatch = total / count
            if mismatch < best[1]:
                best = (lag, mismatch)
    return best


def ms(seconds):
    return int(round(seconds * 1000))


def pause_in_reach(fixture, held_ms, reach_ms, w_ms, quiet_dbfs):
    """The start in ms of the first quiet fixture window that lies within
    reach_ms plus one window of held_ms, or None."""
    lo, hi = held_ms - reach_ms - w_ms, held_ms + reach_ms + w_ms
    for j in range(max(0, lo // w_ms), min(len(fixture), hi // w_ms + 1)):
        if fixture[j] < quiet_dbfs and j * w_ms <= hi and (j + 1) * w_ms > lo:
            return j * w_ms
    return None


def position_verdict(fixture, stopped_ms, held_ms, tol_ms, reach_ms, w_ms, quiet_dbfs):
    """"unmeasurable" near a pause of the fixture, else "ok" for a stop within
    the tolerance of the held position, "off" for one further away."""
    if pause_in_reach(fixture, held_ms, reach_ms, w_ms, quiet_dbfs) is not None:
        return "unmeasurable"
    return "ok" if abs(stopped_ms - held_ms) <= tol_ms else "off"


def targets(fixture, reach_ms, w_ms, quiet_dbfs):
    """(from_ms, to_ms) ranges of held positions that can be judged, on a
    1 ms grid, longest first."""
    ranges, start = [], None
    end = len(fixture) * w_ms
    for h in range(0, end + 1):
        ok = h < end and pause_in_reach(fixture, h, reach_ms, w_ms, quiet_dbfs) is None
        if ok and start is None:
            start = h
        elif not ok and start is not None:
            ranges.append((start, h - 1))
            start = None
    return sorted(ranges, key=lambda r: r[0] - r[1])


def main_targets(argv):
    ap = argparse.ArgumentParser(description="positions a gap can be judged at")
    ap.add_argument("fixture")
    ap.add_argument("--window", type=float, default=0.05)
    ap.add_argument("--quiet-dbfs", type=float, default=-50.0)
    ap.add_argument("--at-tolerance", type=float, default=0.5)
    ap.add_argument("--reach", type=float)
    args = ap.parse_args(argv)
    try:
        fixture = envelope(args.fixture, args.window)
    except (OSError, EOFError, ValueError, wave.Error) as error:
        print("unreadable: %s" % error)
        return 2
    reach = args.at_tolerance if args.reach is None else args.reach
    for lo, hi in targets(fixture, ms(reach), ms(args.window), args.quiet_dbfs):
        # To the 0.01 s the board's position is printed in, inward.
        lo, hi = -(-lo // 10), hi // 10
        if lo <= hi:
            print("%d.%02d %d.%02d" % (lo // 100, lo % 100, hi // 100, hi % 100))
    return 0


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["targets"]:
        return main_targets(argv[1:])
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("track")
    ap.add_argument("fixture")
    ap.add_argument("--window", type=float, default=0.05)
    ap.add_argument("--quiet-dbfs", type=float, default=-50.0)
    ap.add_argument("--expect-gap", type=float, required=True)
    ap.add_argument("--gap-tolerance", type=float, default=0.3)
    ap.add_argument("--expect-at", type=float, required=True)
    ap.add_argument("--at-tolerance", type=float, default=0.5)
    ap.add_argument("--max-mismatch", type=float, default=6.0)
    ap.add_argument("--max-level-offset", type=float, default=3.0)
    ap.add_argument("--chunk", type=float, default=0.5)
    ap.add_argument("--max-chunk-mismatch", type=float, default=12.0)
    ap.add_argument("--end-tolerance", type=float, default=0.5)
    ap.add_argument("--reach", type=float)
    args = ap.parse_args(argv)
    try:
        track = envelope(args.track, args.window)
        fixture = envelope(args.fixture, args.window)
    except (OSError, EOFError, ValueError, wave.Error) as error:
        print("unreadable: %s" % error)
        return 2
    w = args.window
    w_ms, held_ms, tol_ms = ms(w), ms(args.expect_at), ms(args.at_tolerance)
    reach_ms = tol_ms if args.reach is None else ms(args.reach)
    pause = pause_in_reach(fixture, held_ms, reach_ms, w_ms, args.quiet_dbfs)
    if pause is not None:
        print("UNMEASURABLE the fixture pauses at %.2fs, within %.2fs of the position %.2fs: a stop there"
              " cannot be told from one at the pause's start" % (pause / 1000, (reach_ms + w_ms) / 1000, held_ms / 1000))
        return 3
    loud = [i for i, db in enumerate(track) if db >= args.quiet_dbfs]
    if not loud:
        print("VIOLATION the track holds no speech")
        return 1
    first, last = loud[0], loud[-1]
    gap_start = gap_len = run_start = 0
    for i in range(first, last + 1):
        if track[i] < args.quiet_dbfs:
            if i == 0 or track[i - 1] >= args.quiet_dbfs:
                run_start = i
            if i - run_start + 1 > gap_len:
                gap_start, gap_len = run_start, i - run_start + 1
    print("track %.2fs, speech %.2fs to %.2fs; longest quiet stretch inside it at %.2fs, %.2fs long"
          % (len(track) * w, first * w, (last + 1) * w, gap_start * w, gap_len * w))
    violations = []
    if gap_len == 0:
        print("VIOLATION no quiet stretch between the first and the last speech")
        return 1
    gap_end = gap_start + gap_len
    pre_lag, _ = align(track, fixture, first, gap_start, 0.9)
    post_lag, _ = align(track, fixture, gap_end, last + 1, 0.9)
    if pre_lag is None or post_lag is None:
        print("VIOLATION the speech before or after the gap does not fit inside the fixture")
        return 1

    # The mismatch of a half counts only the windows where the fixture speaks:
    # its pauses read as the floor on both sides and would water a uniform
    # level error down.
    # Also their signed mean, the level offset: the codec's own error goes
    # both ways and averages out, a track that is quieter or louder does not.
    def speech_diffs(lo, hi, lag):
        return [track[i] - fixture[i - lag] for i in range(lo, hi)
                if 0 <= i - lag < len(fixture) and fixture[i - lag] >= args.quiet_dbfs]

    # The spread of a half: how far its windows differ from the fixture around
    # that half's own mean difference. A track that is only quieter or louder
    # throughout has a mismatch as large as its level offset but a spread
    # near 0; a garbled one has both.
    def spread(diffs):
        if not diffs:
            return float("inf")
        mean = sum(diffs) / len(diffs)
        return sum(abs(d - mean) for d in diffs) / len(diffs)

    diffs_pre = speech_diffs(first, gap_start, pre_lag)
    diffs_post = speech_diffs(gap_end, last + 1, post_lag)
    pre_mis = sum(abs(d) for d in diffs_pre) / len(diffs_pre) if diffs_pre else float("inf")
    post_mis = sum(abs(d) for d in diffs_post) / len(diffs_post) if diffs_post else float("inf")
    both = diffs_pre + diffs_post
    offset = sum(both) / len(both) if both else 0.0
    shift = (post_lag - pre_lag) * w
    stopped_at = (gap_start - pre_lag) * w
    print("before the gap: fixture from %.2fs of the track, mismatch %.1f dB" % (pre_lag * w, pre_mis))
    print("after the gap: fixture from %.2fs of the track, mismatch %.1f dB" % (post_lag * w, post_mis))
    print("clip stopped at fixture time %.2fs; silence inserted %.2fs" % (stopped_at, shift))
    print("level offset from the fixture over its speech: %+.1f dB" % offset)
    print("spread around each half's own level: before %.1f dB, after %.1f dB"
          % (spread(diffs_pre), spread(diffs_post)))
    if abs(offset) > args.max_level_offset:
        violations.append("the track is %+.1f dB off the fixture's level, more than %.1f" % (offset, args.max_level_offset))
    if abs(shift - args.expect_gap) > args.gap_tolerance:
        violations.append("the clip went on %.2fs late after the gap, expected %.2fs +- %.2fs"
                          % (shift, args.expect_gap, args.gap_tolerance))
    if gap_len * w < args.expect_gap - args.gap_tolerance:
        violations.append("the quiet stretch lasts %.2fs, less than %.2fs" % (gap_len * w, args.expect_gap))
    stopped_ms = (gap_start - pre_lag) * w_ms
    if position_verdict(fixture, stopped_ms, held_ms, tol_ms, reach_ms, w_ms, args.quiet_dbfs) == "off":
        violations.append("the clip stopped at fixture time %.2fs, expected %.2fs +- %.2fs"
                          % (stopped_ms / 1000, held_ms / 1000, args.at_tolerance))
    # What the board sent, on the track's time line: the fixture from pre_lag,
    # held at the gap for the measured shift, then the rest of it.
    stop_i = gap_start - pre_lag
    shift_w = post_lag - pre_lag

    def expected(i):
        j = i - pre_lag
        if j < 0:
            return FLOOR
        if j >= stop_i:
            if j < stop_i + shift_w:
                return FLOOR
            j -= shift_w
        return fixture[j] if j < len(fixture) else FLOOR

    fixture_loud = [j for j, db in enumerate(fixture) if db >= args.quiet_dbfs]
    expected_end = (pre_lag + shift_w + fixture_loud[-1] + 1) * w if fixture_loud else 0.0
    print("speech ends at %.2fs, the clip's end falls at %.2fs" % ((last + 1) * w, expected_end))
    if abs((last + 1) * w - expected_end) > args.end_tolerance:
        violations.append("the speech ends at %.2fs, not where the clip ends (%.2fs +- %.2fs)"
                          % ((last + 1) * w, expected_end, args.end_tolerance))
    size = max(1, int(round(args.chunk / w)))
    worst, worst_at = 0.0, 0
    end_i = max(last + 1, int(round(expected_end / w)))
    for start in range(first, end_i, size):
        idx = range(start, min(start + size, end_i))
        chunk = sum(abs((track[i] if i < len(track) else FLOOR) - expected(i)) for i in idx) / len(idx)
        if chunk > worst:
            worst, worst_at = chunk, start
    print("worst %.2fs window at %.2fs: %.1f dB from what the board sent" % (size * w, worst_at * w, worst))
    if worst > args.max_chunk_mismatch:
        violations.append("the %.2fs window at %.2fs differs from what the board sent by %.1f dB, more than %.1f"
                          % (size * w, worst_at * w, worst, args.max_chunk_mismatch))
    for name, mismatch in (("before", pre_mis), ("after", post_mis)):
        if mismatch > args.max_mismatch:
            violations.append("the speech %s the gap differs from the fixture by %.1f dB on average, more than %.1f"
                              % (name, mismatch, args.max_mismatch))
    for v in violations:
        print("VIOLATION " + v)
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main())
