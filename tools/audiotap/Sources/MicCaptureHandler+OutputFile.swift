import Foundation

/// The recording's file at the edges of an attempt, on the restart queue.
extension MicCaptureHandler {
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
