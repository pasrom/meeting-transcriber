import Foundation

/// Why sound is missing from the app track, in numbers: how much of it was
/// filled with silence, and where the time went.
///
/// When the callbacks of the tap do not end in time, coreaudiod skips cycles
/// and logs an overload "possibly due to client timeout", which names nobody.
/// The maxima here do. The callback only copies into the ring of
/// `AppTapIntake`, so a long one is a thread that was stopped in the middle of
/// it, and a long delay is a thread that got no CPU time or a device that
/// delivered late. A long wait in the ring is our own side, and costs sound only
/// once the ring is full.
///
/// Plain values without a lock or an allocation, touched only on the capture's
/// write queue and by the stop once that queue has been drained.
struct TapIOTiming {
    /// Shorter fills are rounding: the resampler holds back its first few
    /// frames after it is built (up to 0.7 ms measured), and the anchor makes
    /// up for them. A skipped cycle is a whole buffer, 10.7 ms at 512 frames.
    static let shortestGapSeconds = 0.001

    /// Windows that lost sound are logged without the verbose setting, but not
    /// for a whole meeting: a tap whose app pauses its output may stop and
    /// start again and again. The totals at the stop go on counting.
    static let maxUngatedReports = 20

    struct Window: Equatable {
        var gaps = 0
        var filledSeconds = 0.0
        var longestGapSeconds = 0.0
        /// The longest time from the start of a callback to its end.
        var longestCallbackSeconds = 0.0
        /// The longest time from a buffer's stamp to the start of its
        /// callback. The stamp is that of its first frame, so a healthy value
        /// is one buffer and the device's latency, not zero.
        var longestDelaySeconds = 0.0
        /// The longest time from the start of a buffer's callback until the
        /// write queue took it out of the ring, but for what came before the
        /// queue was ready for the tap (`noteTapReady`).
        var longestWaitSeconds = 0.0
        /// Audio that did not fit into the ring. Part of `filledSeconds`, too.
        var droppedSeconds = 0.0

        mutating func noteGap(seconds: Double) {
            gaps += 1
            filledSeconds += seconds
            longestGapSeconds = max(longestGapSeconds, seconds)
        }

        mutating func noteBuffer(delay: Double, wait: Double, callback: Double) {
            longestDelaySeconds = max(longestDelaySeconds, delay)
            longestWaitSeconds = max(longestWaitSeconds, wait)
            longestCallbackSeconds = max(longestCallbackSeconds, callback)
        }

        /// The part of a log line both reports share.
        var summary: String {
            String(
                format: "gaps=%d filled=%.3fs longestGap=%.3fs longestCallback=%.1fms longestDelay=%.1fms longestWait=%.1fms dropped=%.3fs",
                gaps, filledSeconds, longestGapSeconds, longestCallbackSeconds * 1000, longestDelaySeconds * 1000,
                longestWaitSeconds * 1000, droppedSeconds,
            )
        }
    }

    private(set) var total = Window()
    private var window = Window()
    private var ungatedReports = 0
    /// Mach ticks. The wait of a buffer that arrived earlier is not counted.
    private var waitsCountFrom = UInt64.max

    /// Silence was put into the track in place of sound that never came.
    mutating func noteGap(seconds: Double) {
        guard seconds >= Self.shortestGapSeconds else { return }
        window.noteGap(seconds: seconds)
        total.noteGap(seconds: seconds)
    }

    /// One buffer, in mach ticks: its stamp, the start of its callback, when the
    /// write queue took it, and the longest callback since the buffer before.
    /// To be called before the buffer is handled: that can take the window's
    /// report, and this belongs into the same one as the gap in front of the buffer.
    mutating func noteBuffer(
        stamped: UInt64, arrived: UInt64, handled: UInt64, longestCallback: UInt64, isFirstOfTap: Bool,
    ) {
        if isFirstOfTap { waitsCountFrom = .max }
        // A stamp of 0 is no time: the delay would be how long the Mac has been up.
        let delay = stamped != 0 && arrived > stamped ? machTicksToSeconds(arrived - stamped) : 0
        let wait = arrived >= waitsCountFrom && handled > arrived ? machTicksToSeconds(handled - arrived) : 0
        let callback = machTicksToSeconds(longestCallback)
        window.noteBuffer(delay: delay, wait: wait, callback: callback)
        total.noteBuffer(delay: delay, wait: wait, callback: callback)
    }

    /// The write queue is done with what a tap's first buffer needs once: the
    /// question for the device's rate, and two log lines. What arrived until now
    /// waited for that and for the adoption of the tap, which would make every
    /// restart look like a slow write.
    mutating func noteTapReady(at ticks: UInt64) {
        waitsCountFrom = ticks
    }

    /// The ring was full.
    mutating func noteDropped(seconds: Double) {
        window.droppedSeconds += seconds
        total.droppedSeconds += seconds
    }

    /// The window since the last call if it is to be logged, and a new one.
    mutating func takeReport(verbose: Bool) -> Window? {
        defer { window = Window() }
        if verbose { return window }
        guard window.gaps > 0, ungatedReports < Self.maxUngatedReports else { return nil }
        ungatedReports += 1
        return window
    }
}
