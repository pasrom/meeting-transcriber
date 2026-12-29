import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// How long a stop may wait for the writer, over several waits.
///
/// It runs only while one of them does. Core Audio gives the devices back in
/// between, and the time it takes says nothing about the disk: counted in, it
/// would have a healthy one reported as not answering.
final class WriterLimit {
    private var left: TimeInterval

    init(_ seconds: TimeInterval) {
        left = seconds
    }

    /// `wait` gets the time it has to end by.
    func spend(on wait: (DispatchTime) -> Bool) -> Bool {
        let begin = DispatchTime.now()
        defer { left -= Double(DispatchTime.now().uptimeNanoseconds - begin.uptimeNanoseconds) / 1e9 }
        return wait(begin + max(left, 0))
    }
}

/// The end of the capture. It runs on the main thread, and the file it waits
/// for can be on a disk that does not answer.
@available(macOS 14.2, *)
extension AppAudioCapture {
    /// How long the stop waits for the writer, all its waits together, like the
    /// microphone's for its own (`TimelineBridgeGate.stopWait`). Chosen, not
    /// measured. Nothing is lost when it runs out: the writer goes on.
    static let writerStopLimit: TimeInterval = 2

    /// Everything captured is in the file when this returns true. False when the
    /// writer needs longer than `limit`: the rest is then still written,
    /// and this object kept until it is.
    ///
    /// `whenWritten` runs in either case, on the write queue, after the last byte.
    /// Only there may the caller close the file.
    @discardableResult
    func stop(within limit: TimeInterval = writerStopLimit, whenWritten: @escaping @Sendable () -> Void = {}) -> Bool {
        let limit = WriterLimit(limit)
        outputRouteWait?.cancel()
        outputRouteWait = nil
        // Before the summary, so a check still in flight cannot move a counter
        // or write a line after it.
        silentTrackDiagnostics.stopWatchdog()
        // Not in stopCapture, which a restart also calls. See the extension.
        logSilentTrackSummary()
        // Ask first: an attempt may be stuck inside the same coreaudiod, and every
        // HAL call below would block behind it. Safe to skip in that case because
        // an attempt is only ever launched after the coordinator already ran
        // stopCapture(), so no IOProc is live while one is outstanding.
        let decision = restartArbiter.withLock { $0.handle(.stopRequested) }
        switch decision {
        case .teardown:
            stopCapture(within: limit)

        case .sealAndSkipEngine:
            logger.warning("App audio: stopping while a restart attempt is outstanding — leaving its resources alone")
            markStoppedAfterGiveUp()

        default:
            break
        }
        // Behind what the ring still held. Strong: the intake hands that to this
        // object, which it does not hold itself.
        let written = DispatchGroup()
        writeQueue.async(group: written) { [self] in
            logIOTimingSummary()
            trackWriter.finish(outputFileDescriptor)
            whenWritten()
        }
        let inTime = limit.spend { written.wait(timeout: $0) == .success }
        if !inTime {
            // Waits for a buffer that is being handed to the captions.
            stoppedWithoutWriter.withLock { $0 = true }
            logger.warning("App audio: the last write did not finish in time; stopping without it, the rest is written when it returns")
        }
        removeOutputDeviceChangeListener?()
        removeOutputDeviceChangeListener = nil
        callAudio.stop()
        logger.info("Audio capture stopped")
        return inTime
    }

    /// `stop` for a track in `file` at `url`, which it closes. Nil when all of the
    /// track is there.
    ///
    /// Closed by the writer and nowhere else: a descriptor closed under a running
    /// write can be given to another file, which the rest would then go into.
    func stop(closing file: FileHandle?, at url: URL?) -> UnfinishedTrack? {
        let track = url.map(UnfinishedTrack.init(file:))
        let inTime = stop {
            try? file?.close()
            track?.finish()
        }
        return inTime ? nil : track
    }
}
