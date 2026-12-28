import CMicInput
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "audio")

/// Per-buffer level + dBFS-energy logging helpers, called on the write
/// queue. Extracted from `AppAudioCapture.swift` to keep the
/// main file under the 600-line lint cap; `levelPublisher`, `debugRMS`,
/// `debugTotalBytes`, and `debugLogging` are therefore `internal` rather
/// than `private` on the parent class.
@available(macOS 14.2, *)
extension AppAudioCapture {
    /// The track's ages as the silent-track consumers read them: the level
    /// publisher's, unless a test substituted its own.
    var liveSignalAges: ChannelSignalAges {
        signalAgesOverride?() ?? currentSignalAges
    }

    /// Publish the most recent per-buffer dBFS reading so UI consumers
    /// (menu bar level indicator) can poll it. Called for every buffer
    /// after `accumulateDebugRMS`.
    ///
    /// Stamped with the time of the call, unlike the noise-floor sensor's
    /// buffers: by the arrival the meter would drop to silence whenever the
    /// writer is half a second behind. Signal that waited in the ring so looks
    /// younger than it is, by the ring's 10 s at most, and a warning about a
    /// silent track comes that much later.
    func publishCurrentLevel() {
        levelPublisher.publish(level: debugRMS.lastLevelDBFS, hasEnergy: debugRMS.lastBufferHadEnergy)
    }

    /// Sums squares of the interleaved Float32 buffer into the shared RMS
    /// reporter and the noise-floor sensor. Called for every buffer; the dBFS log line is gated separately. The sensor is fed here,
    /// not only in debug builds or with verbose logging on: it drives a
    /// user-facing warning.
    func accumulateDebugRMS(data: UnsafeMutableRawPointer, byteCount: Int, arrivedAt ticks: UInt64) {
        let count = byteCount / MemoryLayout<Float>.size
        guard count > 0 else { return }
        let buf = UnsafeBufferPointer(
            start: data.assumingMemoryBound(to: Float.self), count: count,
        )
        var sumSq: Double = 0
        for sample in buf {
            sumSq += Double(sample) * Double(sample)
        }
        debugRMS.add(sumSq: sumSq, samples: count)
        debugTotalBytes += UInt64(byteCount)
        // When it arrived, not now: the sensor judges a window of time, and what
        // waited in the ring behind a slow write is handled all at once.
        let now = clockOverride?() ?? machTicksToSeconds(ticks)
        noiseFloorSensor.withLock { [sumSq] in $0.observe(sumOfSquares: sumSq, samples: count, now: now) }
    }

    /// Drain the 5-s throttle and act on it.
    ///
    /// Several consumers ride the same tick because `tick()` resets the
    /// accumulators, so only one caller can have it: the RMS log line, which is
    /// gated on `debugLogging`, and the silent-track observer and the IO timing,
    /// which are not (issue #672) because a track that went to zeroes or lost
    /// sound has to be triageable without the user having turned verbose logging
    /// on beforehand. The drain itself runs unconditionally so the accumulators
    /// stay bounded.
    ///
    /// `processes` comes from the session whose tap delivered these
    /// buffers, not from a field, so a block that outlives its own attempt
    /// cannot report about a tap it does not belong to. Required rather than
    /// defaulted: an empty list is a real state (a session built by a test seam
    /// has none) and a default would let a new call site reach it by accident.
    ///
    /// The ages are read once per tick and handed to both silent-track
    /// consumers: each read takes the lock the level is published under.
    func maybeReportDebugRMS(processes: [TappedProcess]) {
        guard let report = debugRMS.tick() else { return }
        let ages = liveSignalAges
        observeSilentTrack(ages: ages, processes: processes)
        // A no-op unless the user opted in (issue #672).
        tickSilentTrackWatchdog(ages: ages, processes: processes)
        if let timing = ioTiming.takeReport(verbose: debugLogging) {
            logger.info("App audio IO (5s): \(timing.summary, privacy: .public)")
        }
        guard debugLogging else { return }
        let dBStr = String(format: "%.1f", report.dBFS)
        logger.info(
            "[debug] App audio RMS (5s): \(dBStr, privacy: .public) dBFS, samples=\(report.samples, privacy: .public), totalBytes=\(self.debugTotalBytes, privacy: .public)",
        )
    }

    /// What one buffer says about the IO thread and the ring. When the ring was
    /// full: a warning the first time, and no rate measured from what it holds.
    /// `writeQueue`.
    func noteIOTiming(of slice: MicInputSlice, droppedFrames: UInt64, isFirstOfTap: Bool) {
        ioTiming.noteBuffer(
            stamped: slice.hostTime, arrived: slice.arrivalTime, handled: mach_absolute_time(),
            longestCallback: slice.longestCallback, isFirstOfTap: isFirstOfTap,
        )
        guard droppedFrames > 0 else { return }
        // Everything lost so far lies before now, somewhere among what waits.
        deliveredRateTracker.ignore(through: machTicksToSeconds(mach_absolute_time()))
        if ioTiming.total.droppedSeconds == 0 {
            logger.warning(
                "App audio: the buffer between the tap and the track was full, some audio was dropped",
            )
        }
        ioTiming.noteDropped(seconds: Double(droppedFrames) / Double(max(actualSampleRate, 1)))
    }

    /// The whole recording's IO timing, for the stop: `writeQueue` is drained.
    /// Nothing for a recording whose tap never delivered.
    func logIOTimingSummary() {
        guard appFirstFrameTime != 0 else { return }
        logger.info("App audio IO at stop: \(self.ioTiming.total.summary, privacy: .public)")
    }
}
