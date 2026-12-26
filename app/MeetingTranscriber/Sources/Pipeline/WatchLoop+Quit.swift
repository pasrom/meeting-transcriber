// The part of a quit that `WatchLoop` answers for: whether there is work to
// wait for, finishing it, and what a stop that recorded nothing means while
// quitting. Where a stopped recording goes is in `WatchLoop+Enqueue.swift`.
import Audio
import Foundation

package extension WatchLoop {
    /// Whether a quit has to wait for this loop: it is watching (and so may be
    /// recording, or about to), a manual recording is running, or a recording
    /// that stopped is still being mixed and enqueued, also after `stop()`
    /// (and also one of another loop that shares `unfinishedWork`).
    var hasWorkBeforeQuit: Bool {
        activeRecorder != nil || !unfinishedWork.isEmpty
    }

    /// Stop for a quit, returning once whatever was recording has been
    /// enqueued (or written record-only). `stop()` is not enough: it drops a
    /// manual recording unstopped, and the watch task finalizes an auto one
    /// after `stop()` has returned. Every stop does its file work off the main
    /// actor, so the quit's budget (a main-actor timer) can fire while the mix
    /// runs (see `TerminationFlush.recordingBudget` for what it does not
    /// bound). A mix the exit cuts off is re-mixed by the next launch's crash
    /// recovery.
    func finishForQuit() async {
        finishingForQuit = true
        await stopManualRecording()
        stop()
        await unfinishedWork.waitForAll()
    }

    /// During a quit, a recording that ended before it captured anything is
    /// nothing recorded, not a failure to report in the middle of quitting.
    internal func isNothingRecordedAtQuit(_ error: any Error) -> Bool {
        guard finishingForQuit, case .noAudioData? = error as? RecorderError else { return false }
        return true
    }
}
