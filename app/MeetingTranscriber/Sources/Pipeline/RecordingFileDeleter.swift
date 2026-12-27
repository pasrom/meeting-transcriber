import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "RecordingRetention")

/// Deletes files off the main actor.
///
/// A remove can stall for seconds on a folder Spotlight is indexing, the same
/// stall `SnapshotWriterActor` keeps away from the UI for the queue snapshot.
/// Awaiting this actor is a real suspension, so the deletes never run on the
/// caller's thread.
package actor RecordingFileDeleter {
    private let remove: @Sendable (URL) throws -> Void

    /// Removes one file with `unlink(2)`, which fails on a folder and removes
    /// a link rather than what it points to. Unlike `removeItem`, it cannot
    /// take a folder's contents with it, so a folder that replaced the file
    /// after the last check is safe even in that window.
    static func unlinkFile(_ url: URL) throws {
        let result = url.withUnsafeFileSystemRepresentation { path in path.map(unlink) ?? -1 }
        guard result != 0 else { return }
        let code = errno
        if code == ENOENT { throw CocoaError(.fileNoSuchFile) }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    init(remove: @escaping @Sendable (URL) throws -> Void = RecordingFileDeleter.unlinkFile) {
        self.remove = remove
    }

    /// Delete each of `urls` and return the ones that are gone afterwards,
    /// including those already missing. A failure is logged and the file left
    /// out of the result, so it stays listed for the next pass.
    ///
    /// Only regular files are removed. A path that is now a folder or a link
    /// is skipped and stays listed: removing a folder would take everything
    /// in it, and a link is not the recording.
    func delete(_ urls: [URL]) -> [URL] {
        urls.filter { url in
            guard RecordingRetentionPolicy.isRegularFileOrGone(url) else {
                logger.warning("Retention skipped a listed path that is not a regular file")
                return false
            }
            do {
                try remove(url)
                return true
            } catch CocoaError.fileNoSuchFile {
                return true
            } catch {
                // Private: a file-system error names the file, and the file name
                // is the meeting title.
                logger.warning("Could not delete a retained recording: \(error.localizedDescription, privacy: .private)")
                return false
            }
        }
    }
}
