#!/usr/bin/env python3
"""Reads where a test tone is, and where it is not, in a recorded 16-bit PCM
WAV track, for the Bluetooth headset e2e lane (scripts/e2e-bt-headset.sh).

The lane's test headset sends a sine tone whose frequency, silences and resets
it controls over a serial console. The track the app recorded is cut into
windows (--window seconds) and each window is labelled:

  quiet      peak at most --quiet-peak (a few LSB: the Mac's mSBC decoder
             conceals a lost packet with a few samples of a few LSB, also when
             the headset sends zeros), or an RMS level below --quiet-dbfs;
  tone:F     at least --tone-share of the window's energy at frequency F, one
             of --freqs (Goertzel, so a window of whole periods is exact);
  other      anything else: speech, room noise from a fallback microphone, a
             window that holds the edge of a change.

Consecutive windows of one label form a run; every run is printed. The check
reads the runs anchored on a marker: the lane switches the tone to the marker
frequency, waits a measured time, then resets the headset, so the reset's
place is judged against the marker inside the same track and not against the
track's start, which a Bluetooth link opens late by a varying amount.

  --check recovery  the marker tone ends --expect-offset seconds after it began
                    (the headset was reset), and the --resume tone, which the
                    headset plays after a reset, is back within --max-gap
                    seconds and holds for the rest of the track (at least
                    --min-tail seconds, --tail-share of it as that tone).

It also requires the --resume tone before the marker: without it the track did
not come from the headset at all.

Prints the runs, then one line per violation; exit 0 when there is none, 1
otherwise, 2 for an unreadable file or a usage error. Stdlib only.
"""

import argparse
import array
import math
import sys
import wave


def read_track(path):
    with wave.open(path, "rb") as w:
        if w.getsampwidth() != 2:
            raise ValueError("not 16-bit PCM: %d bytes per sample" % w.getsampwidth())
        channels, rate = w.getnchannels(), w.getframerate()
        raw = w.readframes(w.getnframes())
    samples = array.array("h")
    samples.frombytes(raw[:len(raw) - len(raw) % 2])
    if sys.byteorder != "little":
        samples.byteswap()
    if channels > 1:
        samples = samples[::channels]
    return rate, samples


def goertzel_share(window, rate, freq, energy):
    """Share of the window's energy that sits at freq."""
    n = len(window)
    coeff = 2.0 * math.cos(2.0 * math.pi * freq / rate)
    s1 = s2 = 0.0
    for x in window:
        s0 = x + coeff * s1 - s2
        s2, s1 = s1, s0
    power = s1 * s1 + s2 * s2 - coeff * s1 * s2
    # A full-scale sine of n samples whose period divides the window gives
    # power = (n * amplitude / 2)^2 against an energy of n * amplitude^2 / 2.
    return (2.0 * power / n) / energy if energy > 0 else 0.0


def label_windows(rate, samples, window_s, freqs, quiet_peak, quiet_dbfs, tone_share):
    size = max(1, int(round(window_s * rate)))
    labels = []
    for start in range(0, len(samples) - size + 1, size):
        window = samples[start:start + size]
        peak = max(abs(x) for x in window)
        energy = sum(x * x for x in window)
        rms = math.sqrt(energy / size) / 32768.0
        dbfs = 20 * math.log10(rms) if rms > 0 else -999.0
        if peak <= quiet_peak or dbfs < quiet_dbfs:
            labels.append("quiet")
            continue
        best, best_share = None, 0.0
        for freq in freqs:
            share = goertzel_share(window, rate, freq, energy)
            if share > best_share:
                best, best_share = freq, share
        labels.append("tone:%g" % best if best_share >= tone_share else "other")
    return size / rate, labels


def runs_of(labels, step):
    """[(start_s, end_s, label)] of consecutive equal labels."""
    runs = []
    for i, label in enumerate(labels):
        if runs and runs[-1][2] == label:
            runs[-1][1] = (i + 1) * step
        else:
            runs.append([i * step, (i + 1) * step, label])
    return [tuple(r) for r in runs]


def stretch(runs, index, keep, bridge):
    """End of the stretch that starts at runs[index] and holds runs whose
    label satisfies keep, across interruptions shorter than bridge seconds."""
    end = runs[index][1]
    i = index + 1
    while i < len(runs):
        start, stop, label = runs[i]
        if keep(label):
            end = stop
        elif stop - start >= bridge:
            break
        i += 1
    return end


def first_run(runs, label, min_len, after=0.0):
    for i, (start, stop, lab) in enumerate(runs):
        if lab == label and start >= after - 1e-9 and stop - start >= min_len:
            return i
    return None


def check(args, runs, duration):
    marker, resume = "tone:%g" % args.marker, "tone:%g" % args.resume
    violations = []
    mi = first_run(runs, marker, args.min_run)
    if mi is None:
        return ["no stretch of the %g Hz marker tone of at least %.2fs" % (args.marker, args.min_run)]
    t_marker = runs[mi][0]
    print("marker %g Hz from %.2fs" % (args.marker, t_marker))
    if first_run(runs[:mi], resume, args.min_run) is None:
        violations.append("no %g Hz tone of at least %.2fs before the marker: the track does not carry the headset"
                          % (args.resume, args.min_run))
    # The marker tone, across glitches shorter than the bridge.
    t_marker_end = stretch(runs, mi, lambda lab: lab == marker, args.bridge)
    print("marker ends at %.2fs (%.2fs after it began)" % (t_marker_end, t_marker_end - t_marker))
    if abs((t_marker_end - t_marker) - args.expect_offset) > args.offset_tolerance:
        violations.append("the marker tone ends %.2fs after it began, expected the reset at %.2fs +- %.2fs"
                          % (t_marker_end - t_marker, args.expect_offset, args.offset_tolerance))
    ri = first_run(runs, resume, args.min_run, after=t_marker_end)
    if ri is None:
        return violations + ["the %g Hz tone never comes back after the reset at %.2fs" % (args.resume, t_marker_end)]
    t_back = runs[ri][0]
    gap = t_back - t_marker_end
    tail = duration - t_back
    toned = sum(stop - start for start, stop, lab in runs if lab == resume and start >= t_back - 1e-9)
    print("tone back at %.2fs: %.2fs without it; %.2fs to the end, %.0f%% of it the tone"
          % (t_back, gap, tail, 100.0 * toned / tail if tail > 0 else 0.0))
    if gap > args.max_gap:
        violations.append("the tone was gone for %.2fs, more than %.2fs" % (gap, args.max_gap))
    if tail < args.min_tail:
        violations.append("only %.2fs of track after the tone came back, need %.2fs" % (tail, args.min_tail))
    elif toned < args.tail_share * tail:
        violations.append("after it came back the tone covers %.0f%% of the track, need %.0f%%"
                          % (100.0 * toned / tail, 100.0 * args.tail_share))
    return violations


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("wav")
    ap.add_argument("--freqs", default="1000,440", help="comma-separated tone frequencies in Hz")
    ap.add_argument("--window", type=float, default=0.05)
    ap.add_argument("--quiet-peak", type=int, default=32)
    ap.add_argument("--quiet-dbfs", type=float, default=-60.0)
    ap.add_argument("--tone-share", type=float, default=0.5)
    ap.add_argument("--check", choices=["recovery"])
    ap.add_argument("--marker", type=float, default=440.0)
    ap.add_argument("--resume", type=float, default=1000.0)
    ap.add_argument("--min-run", type=float, default=0.5)
    ap.add_argument("--bridge", type=float, default=0.2)
    ap.add_argument("--expect-offset", type=float, default=0.0)
    ap.add_argument("--offset-tolerance", type=float, default=0.5)
    ap.add_argument("--max-gap", type=float, default=30.0)
    ap.add_argument("--min-tail", type=float, default=3.0)
    ap.add_argument("--tail-share", type=float, default=0.9)
    args = ap.parse_args(argv)
    try:
        freqs = [float(f) for f in args.freqs.split(",") if f]
        rate, samples = read_track(args.wav)
    except (OSError, EOFError, ValueError, wave.Error) as error:
        print("unreadable: %s" % error)
        return 2
    if args.check and (args.marker not in freqs or args.resume not in freqs):
        print("--marker and --resume must be among --freqs")
        return 2
    step, labels = label_windows(rate, samples, args.window, freqs,
                                 args.quiet_peak, args.quiet_dbfs, args.tone_share)
    duration = len(labels) * step
    runs = runs_of(labels, step)
    print("rate %d Hz, %.2fs, %d runs" % (rate, len(samples) / rate, len(runs)))
    for start, stop, label in runs:
        print("  %7.2f %7.2f %s" % (start, stop, label))
    if not args.check:
        return 0
    violations = check(args, runs, duration)
    for v in violations:
        print("VIOLATION " + v)
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main())
