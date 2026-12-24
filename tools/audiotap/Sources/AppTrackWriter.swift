import Darwin
import Foundation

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
/// always as long as the recording. Used only on the capture's write queue, and
/// by the stop once that queue has been drained.
final class AppTrackWriter: @unchecked Sendable {
    /// The write call. A test replaces it, before the capture starts, with one
    /// that fails the way a full disk does.
    var writeBytes: PosixWrite = { Darwin.write($0, $1, $2) }

    /// Write `count` bytes to `fd`, or move past what did not fit.
    func write(_ data: UnsafeRawPointer, count: Int, to fd: Int32) {
        let outcome = writeAllToFileHandle(fd, data, count: count, using: writeBytes)
        guard outcome.errorCode != nil else { return }
        lseek(fd, off_t(count - outcome.written), SEEK_CUR)
    }

    /// At the stop: give a file that ends in an outage its full length, which
    /// no later write does. It has no header, so its length is all that says
    /// how long it is, and a raw track's rate is inferred from it.
    func finish(_ fd: Int32?) {
        guard let fd else { return }
        let (position, end) = (lseek(fd, 0, SEEK_CUR), lseek(fd, 0, SEEK_END))
        guard end >= 0, position > end else { return }
        ftruncate(fd, position)
    }
}
