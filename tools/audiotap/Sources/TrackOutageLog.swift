import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "TrackOutage")

/// Why a track could not be written to its file, as far as the user can act on it.
public enum TrackWriteFailure: Sendable {
    /// There is no space left, on the volume or in the user's quota.
    case diskFull
    case other

    init(errorCode: Int32) {
        self = [ENOSPC, EDQUOT].contains(errorCode) ? .diskFull : .other
    }

    /// For a failure whose error does not say why, as `AVAudioFile`'s does
    /// not. A second of a track is at most 64 KB, but a volume counts as full
    /// a little before its last byte is gone.
    init(freeBytes: Int64?) {
        self = freeBytes.map { $0 < 10_000_000 } == true ? .diskFull : .other
    }
}

/// Reports when one track cannot be written to its file.
///
/// An outage is one log line and one event however many buffers it costs. It
/// is over once `settledSeconds` of audio were written without a failure, so a
/// disk that hovers around full does not report itself once per buffer.
///
/// Not synchronized, but for `failure`: called from where the track is
/// written, one writer at a time, and by the stop once that writer is done.
final class TrackOutageLog: @unchecked Sendable {
    /// How much captured audio in a row has to reach the file before an outage
    /// is over. Silence that fills a gap does not count: a long gap is written
    /// in one go and would end an outage that began a moment ago.
    static let settledSeconds: Double = 10

    private struct Outage {
        var lostSeconds: Double = 0
        var writtenSinceFailure: Double = 0
    }

    private let channel: CaptureEventChannel
    private let eventLog: CaptureEventLog
    private var outage: Outage?
    /// Over the whole recording.
    private var lostSeconds: Double = 0

    private let failureLock = OSAllocatedUnfairLock<TrackWriteFailure?>(initialState: nil)
    /// Why writing failed in this recording, nil while it did not. A full
    /// disk replaces another reason and stays: it is what the user can act on.
    /// Kept after writing works again, since what was lost stays lost.
    var failure: TrackWriteFailure? {
        failureLock.withLock { $0 }
    }

    init(channel: CaptureEventChannel, eventLog: CaptureEventLog) {
        self.channel = channel
        self.eventLog = eventLog
    }

    /// Something is missing and writing has not settled since.
    var isOpen: Bool {
        outage != nil
    }

    private var track: String {
        channel == .app ? "App audio" : "Mic"
    }

    /// `seconds` of the track did not reach the file. `cause` goes to the log
    /// in the clear, so it names an error and never its text, which can hold a
    /// path. `failure` is asked for until the disk was found full, for it can
    /// fill up after another error.
    func noteLost(
        seconds: Double, errorCode: Int32, cause: String, atTrackSeconds trackSeconds: Double? = nil,
        failure: () -> TrackWriteFailure,
    ) {
        if outage == nil {
            logger.error(
                "\(self.track, privacy: .public): writing the track failed, \(cause, privacy: .public); every further buffer is tried, what is missing becomes silence",
            )
            eventLog.record(channel, .writeFailed(errorCode: errorCode), trackSeconds: trackSeconds)
        }
        if self.failure != .diskFull {
            let failure = failure()
            failureLock.withLock { if $0 == nil || failure == .diskFull { $0 = failure } }
        }
        lostSeconds += seconds
        outage = Outage(lostSeconds: (outage?.lostSeconds ?? 0) + seconds)
    }

    /// `seconds` of captured audio reached the file.
    func noteWritten(seconds: Double, atTrackSeconds trackSeconds: Double? = nil) {
        guard var current = outage else { return }
        current.writtenSinceFailure += seconds
        guard current.writtenSinceFailure >= Self.settledSeconds else {
            outage = current
            return
        }
        outage = nil
        logger.warning(
            "\(self.track, privacy: .public): the track is being written again, \(Self.text(current.lostSeconds), privacy: .public) s of it are silence instead",
        )
        eventLog.record(channel, .writeResumed(lostSeconds: current.lostSeconds), trackSeconds: trackSeconds)
    }

    /// One line at the stop, only when something is missing. It covers an
    /// outage that was still open, which leaves no `writeResumed`.
    func logSummary() {
        guard lostSeconds > 0 else { return }
        logger.error(
            "\(self.track, privacy: .public) at stop: \(Self.text(self.lostSeconds), privacy: .public) s of the track could not be written, stillFailing=\(self.outage != nil, privacy: .public)",
        )
    }

    private static func text(_ seconds: Double) -> String {
        String(format: "%.1f", seconds)
    }
}
