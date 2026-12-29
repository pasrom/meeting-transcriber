@preconcurrency import AVFoundation
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// The end of the microphone track. It runs on the main thread, and the file it
/// waits for can be on a disk that does not answer.
extension MicCaptureHandler {
    /// Close the file for `stop()`, once the block or bridge chunk being
    /// written, if any, is in it, and return nil: the recorder reads the track as
    /// soon as the stop returns.
    ///
    /// Always on a queue of its own, because letting go of the file is a write too:
    /// it brings the header up to date. And always behind the write lock, also when
    /// the microphone was given up long ago, since the last write may have
    /// outlived it. Whether anything is outstanding is not asked, only waited for.
    ///
    /// Until `deadline`, and not at all with `late`, when the session
    /// already took too long to hand on what it had. Then the track is returned
    /// as unfinished, like the app's: what was captured is still written when the
    /// disk answers, and the file is closed behind the last of it. This object is
    /// kept until then.
    ///
    /// Two things are not waited for. A chunk of a stall's silence that has not
    /// reached its write is left out, and the live captions get nothing more,
    /// since they can belong to the next recording by then.
    ///
    /// Without `writesLate`, from `deinit` and for a track no recording has,
    /// the file gets nothing more, and nobody is told to wait for it.
    ///
    /// A second stop gets what the first one returned, as long as that is not
    /// written: another close would not know of the blocks that still wait.
    func closeFile(by deadline: DispatchTime, after late: DispatchGroup?, writesLate: Bool) -> UnfinishedTrack? {
        if let unfinishedTrack, !unfinishedTrack.isFinished { return unfinishedTrack }
        let (gate, events) = (bridgeGate, events)
        let track = writesLate ? outputURL.map(UnfinishedTrack.init(file:)) : nil
        let queue = DispatchQueue(label: "com.meetingtranscriber.audiotap.mic-close", qos: .userInitiated)
        let closed = DispatchGroup()
        closed.enter()
        if writesLate {
            (late ?? DispatchGroup()).notify(queue: queue) { [self] in
                gate.lock.withLock {
                    noteWrittenTrackLength()
                    events.outages.logSummary()
                    autoreleasepool { outputFile = nil }
                }
                track?.finish()
                closed.leave()
            }
        } else {
            // Without this object, which may be in its `deinit`.
            let file = LastReference(outputFile)
            outputFile = nil
            queue.async {
                gate.lock.withLock {
                    events.outages.logSummary()
                    file.letGo()
                }
                closed.leave()
            }
        }
        let inTime = late == nil && closed.wait(timeout: deadline) == .success
        if !inTime {
            logger.error("Mic: the file was not finished in time; stopping without it, the rest is written when the writer gets to it")
        }
        // Here and not by the bridge, whose own record comes after its next chunk,
        // which may be after the session sealed the log. Closed before the
        // abandonment: a chunk not yet at its write then sees the abandonment and
        // writes nothing, and one already writing adds to a closed count, so it is
        // recorded neither here nor later.
        recordBridgedPadding(closing: true)
        gate.abandon()
        unfinishedTrack = inTime ? nil : track
        return unfinishedTrack
    }
}

/// Hands a file to the queue that closes it, by letting go of it there.
private final class LastReference: @unchecked Sendable {
    private var file: AVAudioFile?

    init(_ file: AVAudioFile?) {
        self.file = file
    }

    func letGo() {
        autoreleasepool { file = nil }
    }
}
