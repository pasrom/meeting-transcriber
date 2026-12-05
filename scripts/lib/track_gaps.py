#!/usr/bin/env python3
"""Checks a recorded 16-bit PCM WAV track for holes, for the device-change e2e
scenario (scripts/e2e-device-change-scenario.sh).

The scenario records a continuous tone, so every run of exact-zero samples
longer than --min-gap is a stretch the capture did not deliver: a restart gap
the microphone bridged with silence to keep the track aligned to wall-clock
(MicCaptureHandler+Timeline.swift), or a hole nothing explains. Checks:

  * the track lasts --expect-duration seconds, within --tolerance (the
    bridging keeps it as long as the wall-clock recording);
  * every gap starts within --event-window seconds of one of the --events
    (seconds since the track started, the moments the input device changed);
  * no gap is longer than --max-gap seconds.

Prints the duration and each gap, then one line per violation; exit 0 when
there is none, 1 otherwise, 2 for an unreadable file.
"""

import argparse
import sys
import wave


def zero_runs(frames, min_len):
    """(start, length) in samples of each run of zero samples >= min_len."""
    runs, start = [], None
    for i in range(0, len(frames), 2):
        if frames[i] == 0 and frames[i + 1] == 0:
            if start is None:
                start = i // 2
        elif start is not None:
            if i // 2 - start >= min_len:
                runs.append((start, i // 2 - start))
            start = None
    if start is not None and len(frames) // 2 - start >= min_len:
        runs.append((start, len(frames) // 2 - start))
    return runs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("wav")
    ap.add_argument("--expect-duration", type=float, required=True)
    ap.add_argument("--tolerance", type=float, default=1.0)
    ap.add_argument("--events", default="")
    ap.add_argument("--event-window", type=float, default=3.0)
    ap.add_argument("--max-gap", type=float, default=5.0)
    ap.add_argument("--min-gap", type=float, default=0.01)
    args = ap.parse_args()
    try:
        with wave.open(args.wav, "rb") as w:
            if w.getsampwidth() != 2 or w.getnchannels() != 1:
                print("not a mono 16-bit track: %d ch, %d bytes" % (w.getnchannels(), w.getsampwidth()))
                return 2
            rate = w.getframerate()
            frames = w.readframes(w.getnframes())
    except (OSError, wave.Error) as error:
        print("unreadable: %s" % error)
        return 2
    events = [float(e) for e in args.events.split(",") if e]
    duration = len(frames) / 2 / rate
    print("duration %.2fs (expected %.2fs +- %.2fs), events %s"
          % (duration, args.expect_duration, args.tolerance, ",".join("%.1f" % e for e in events) or "none"))
    violations = []
    if abs(duration - args.expect_duration) > args.tolerance:
        violations.append("duration %.2fs differs from %.2fs by more than %.2fs"
                          % (duration, args.expect_duration, args.tolerance))
    for start, length in zero_runs(frames, int(args.min_gap * rate)):
        at, secs = start / rate, length / rate
        near = [e for e in events if abs(at - e) <= args.event_window]
        print("gap at %.2fs, %.3fs%s" % (at, secs, " (device change at %.1fs)" % near[0] if near else ""))
        if not near:
            violations.append("gap at %.2fs (%.3fs) is not within %.1fs of a device change"
                              % (at, secs, args.event_window))
        if secs > args.max_gap:
            violations.append("gap at %.2fs lasts %.3fs, more than %.1fs" % (at, secs, args.max_gap))
    for v in violations:
        print("VIOLATION " + v)
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main())
