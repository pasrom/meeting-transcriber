@preconcurrency import AVFoundation
import Foundation

/// The recording's file at the edges of an attempt, on the restart queue.
extension MicCaptureHandler {
    /// Create the track's WAV, owner-only (0600) since the audio may contain
    /// sensitive meeting content, with a timeline anchor of its own.
    ///
    /// Nothing is published before the permissions are set: a restart attempt
    /// that throws here is retried, and a retry that found a file already open
    /// would record into it with default permissions.
    func createOutputFile(at url: URL) throws -> AVAudioFile {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: speechSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        do {
            try startSeams.restrictToOwner(url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        // A fresh file gets a fresh wall-clock anchor, kept at the capture's
        // start for a track restarted before it delivered (`+Timeline`).
        // Restarts keep the file and the anchor.
        resetTimelineAnchorForNewFile(rate: Int(speechSampleRate))
        return file
    }

    /// From an attempt the arbiter rejected as stale and
    /// that created the recording's file itself. It may have done so after the
    /// deadline or the stop, when the cleanup had already looked for it: a
    /// header-only file nothing reads and nothing would collect, so it goes.
    /// A file the attempt did not create is not its to remove: it was there
    /// before the start, or an earlier attempt's audio is in it. (`outputURL`
    /// is internal rather than private for this.)
    func removeOutputFileOfStaleAttempt() {
        outputFile = nil
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
    }
}
