import Darwin
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppTrackWriter")

/// POSIX `write()`: descriptor, bytes, count; the bytes taken, or -1 with `errno` set.
typealias PosixWrite = (Int32, UnsafeRawPointer, Int) -> Int

/// What became of one `writeAllToFileHandle` call.
struct FileWriteOutcome: Equatable {
    /// The bytes that reached the file.
    let written: Int
    /// The `errno` that ended it early, nil when everything was written. 0 when
    /// `write()` took nothing without naming an error.
    let errorCode: Int32?
}

/// Writes the app track to its file and keeps it aligned when a write fails.
///
/// What could not be written is skipped, not dropped: the file position moves
/// past it, so the audio that follows lands where it belongs. The file system
/// fills a skipped stretch with zeros, which is silence, and needs no space
/// for it where it stores holes, as APFS does. Skipping counts bytes, so a
/// sample cut in half by a partial write does not shift the ones after it.
/// `TimelineAnchor` counts every frame handed over here as written, and that
/// stays true this way.
///
/// `finish` does the same for an outage that lasts to the stop, so the file is
/// always as long as the recording. Used only on the capture's write queue.
final class AppTrackWriter: @unchecked Sendable {
    let outages: TrackOutageLog
    private var reportedSeekFailure = false
    /// Where the file begins on the host clock, for the time of day. Its own
    /// lock: read after a stop that did not wait for a stuck write.
    private let fileStart = OSAllocatedUnfairLock<(seconds: Double?, isUnsure: Bool)>(initialState: (nil, false))
    /// The write call. A test replaces it, before the capture starts, with one
    /// that fails the way a full disk does.
    var writeBytes: PosixWrite = { Darwin.write($0, $1, $2) }

    /// While more audio waits behind the one being written: `write` then keeps
    /// its bytes for one larger write, `gatherLimit` at the most. On a volume
    /// that takes long for every write, 10 s of buffers one by one would hold a
    /// stop or a restart for minutes. Whoever sets it calls `flush` at the end.
    var gathers = false
    /// One second of the 16 kHz track. A failed write loses that much at most.
    private static let gatherLimit = Int(speechSampleRate) * MemoryLayout<Float>.size
    private var gathered: [UInt8] = []
    private var gatheredBytesPerSecond = 0

    init(eventLog: CaptureEventLog) {
        outages = TrackOutageLog(channel: .app, eventLog: eventLog)
    }

    /// Nil without a first sample, and once the track shifted (`reportFailedSeek`).
    var fileStartSeconds: Double? {
        fileStart.withLock { $0.isUnsure ? nil : $0.seconds }
    }

    /// With every buffer; the first one counts.
    func noteFileStart(_ seconds: Double?) {
        fileStart.withLock { if $0.seconds == nil { $0.seconds = seconds } }
    }

    /// Write `count` bytes to `fd`, or move past what did not fit.
    /// `bytesPerSecond` says how much audio that is.
    func write(_ data: UnsafeRawPointer, count: Int, bytesPerSecond: Int, to fd: Int32) {
        if bytesPerSecond != gatheredBytesPerSecond { flush(to: fd) }
        guard gathers || !gathered.isEmpty else {
            writeNow(data, count: count, bytesPerSecond: bytesPerSecond, to: fd)
            return
        }
        gatheredBytesPerSecond = bytesPerSecond
        gathered.append(contentsOf: UnsafeRawBufferPointer(start: data, count: count))
        if !gathers || gathered.count >= Self.gatherLimit { flush(to: fd) }
    }

    /// Write what was gathered, if anything.
    func flush(to fd: Int32?) {
        guard let fd, !gathered.isEmpty else { return }
        let bytes = gathered
        gathered = []
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            writeNow(base, count: raw.count, bytesPerSecond: gatheredBytesPerSecond, to: fd)
        }
    }

    private func writeNow(_ data: UnsafeRawPointer, count: Int, bytesPerSecond: Int, to fd: Int32) {
        let outcome = writeAllToFileHandle(fd, data, count: count, using: writeBytes)
        let missing = count - outcome.written
        guard let errorCode = outcome.errorCode else {
            outages.noteWritten(seconds: Double(count) / Double(max(bytesPerSecond, 1)))
            return
        }
        skip(bytes: missing, in: fd)
        outages.noteLost(
            seconds: Double(missing) / Double(max(bytesPerSecond, 1)), errorCode: errorCode,
            cause: "errno=\(errorCode) (\(String(cString: strerror(errorCode))))",
        ) { TrackWriteFailure(errorCode: errorCode) }
    }

    /// Move past `count` bytes, which then read as silence: what a failed write
    /// lost, or a gap in which nothing was captured. Takes no time however long
    /// the gap is. The file grows only with the next write, so a crash in
    /// between leaves it as it was before the gap. What was gathered goes first.
    func skip(bytes count: Int, in fd: Int32) {
        flush(to: fd)
        if lseek(fd, off_t(count), SEEK_CUR) < 0 { reportFailedSeek(errno) }
    }

    /// At the stop: give a file that ends in an outage its full length, which
    /// no later write does. It has no header, so its length is all that says
    /// how long it is, and a raw track's rate is inferred from it.
    func finish(_ fd: Int32?) {
        outages.logSummary()
        guard let fd else { return }
        let (position, end) = (lseek(fd, 0, SEEK_CUR), lseek(fd, 0, SEEK_END))
        guard end >= 0, position > end else { return }
        if ftruncate(fd, position) != 0 {
            logger.error("App audio: the track could not be brought to its full length, errno=\(errno, privacy: .public)")
        }
    }

    /// Once per recording: what follows is then early by what is missing.
    private func reportFailedSeek(_ code: Int32) {
        guard !reportedSeekFailure else { return }
        reportedSeekFailure = true
        fileStart.withLock { $0.isUnsure = true }
        logger.error("App audio: could not move past what is missing, errno=\(code, privacy: .public); the track shifts")
    }
}

@available(macOS 14.2, *)
public extension AudioCaptureSession {
    /// Why this recording's app track lost audio on the way to its file, nil
    /// when every write worked. Not terminal: the capture tries every buffer.
    /// Latched for the recording and read from the channel-health poll.
    var appWriteFailure: TrackWriteFailure? {
        appCapture?.trackWriter.outages.failure
    }
}
