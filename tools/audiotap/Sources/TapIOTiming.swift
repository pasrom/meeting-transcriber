import Foundation

/// Why sound is missing from the app track, in numbers: how much of it was
/// filled with silence, and which side of the IO callback the time went to.
///
/// When the callbacks of the tap do not end in time, coreaudiod skips cycles
/// and logs an overload "possibly due to client timeout", which names nobody.
/// The two maxima here do: a long callback is our code (or our thread, stopped
/// in the middle of it), a long delay with short callbacks is a thread that got
/// no CPU time or a device that delivered late.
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
        /// The longest time from the start of a callback to its end, but for
        /// the first one of a tap (`noteEnd`).
        var longestCallbackSeconds = 0.0
        /// The longest time from a buffer's stamp to the start of its
        /// callback. The stamp is that of its first frame, so a healthy value
        /// is one buffer and the device's latency, not zero.
        var longestDelaySeconds = 0.0

        mutating func noteGap(seconds: Double) {
            gaps += 1
            filledSeconds += seconds
            longestGapSeconds = max(longestGapSeconds, seconds)
        }

        mutating func noteDelay(_ seconds: Double) {
            longestDelaySeconds = max(longestDelaySeconds, seconds)
        }

        mutating func noteDuration(_ seconds: Double) {
            longestCallbackSeconds = max(longestCallbackSeconds, seconds)
        }

        /// The part of a log line both reports share.
        var summary: String {
            String(
                format: "gaps=%d filled=%.3fs longestGap=%.3fs longestCallback=%.1fms longestDelay=%.1fms",
                gaps, filledSeconds, longestGapSeconds, longestCallbackSeconds * 1000, longestDelaySeconds * 1000,
            )
        }
    }

    private(set) var total = Window()
    private var window = Window()
    private var ungatedReports = 0

    /// Silence was put into the track in place of sound that never came.
    mutating func noteGap(seconds: Double) {
        guard seconds >= Self.shortestGapSeconds else { return }
        window.noteGap(seconds: seconds)
        total.noteGap(seconds: seconds)
    }

    /// A callback began, for a buffer with this stamp; both in mach ticks. To be
    /// called before the buffer is handled: that can take the window's report,
    /// and the delay belongs into the same one as the gap in front of the buffer.
    mutating func noteStart(stamped: UInt64, began: UInt64) {
        // A stamp of 0 is no time: the delay would be how long the Mac has been up.
        let delay = stamped != 0 && began > stamped ? machTicksToSeconds(began - stamped) : 0
        window.noteDelay(delay)
        total.noteDelay(delay)
    }

    /// That callback ended. A tap's first one is not counted: it asks the device
    /// for its rate and logs, which would make every restart look like slow code.
    mutating func noteEnd(began: UInt64, ended: UInt64, isFirstOfTap: Bool) {
        guard !isFirstOfTap else { return }
        let duration = machTicksToSeconds(ended - began)
        window.noteDuration(duration)
        total.noteDuration(duration)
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
