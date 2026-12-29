import Foundation
import os

/// A track of a stopped recording whose last audio is not in its file yet, or
/// all files of a recording, whose marker gets the offset between them after that.
///
/// The stop waits for that audio only briefly, since it runs on the main thread
/// and the disk may not answer. Whoever reads or deletes the file waits for this
/// instead, off that thread. There is no limit: only the process has that audio,
/// and a write that never returns would hold up reading the file just as well.
public final class UnfinishedTrack: Sendable {
    /// Every one of this process that is still being written.
    private static let unfinished = OSAllocatedUnfairLock<[UnfinishedTrack]>(initialState: [])

    private let files: [URL]
    private let written = DispatchGroup()

    convenience init(file: URL) {
        self.init(files: [file])
    }

    public init(files: [URL]) {
        self.files = files.map(\.standardizedFileURL)
        written.enter()
        Self.unfinished.withLock { $0.append(self) }
    }

    /// The last byte is in the file and the file is closed. Once.
    public func finish() {
        Self.unfinished.withLock { $0.removeAll { $0 === self } }
        written.leave()
    }

    public var isFinished: Bool {
        written.wait(timeout: .now()) == .success
    }

    /// Returns once the file is complete, also in a cancelled task.
    public func finished() async {
        await withCheckedContinuation { continuation in
            written.notify(queue: .global(qos: .userInitiated)) { continuation.resume() }
        }
    }

    /// Whether `file` is still being written after its recording was stopped.
    public static func includes(_ file: URL) -> Bool {
        let file = file.standardizedFileURL
        return unfinished.withLock { $0.contains { $0.files.contains(file) } }
    }

    /// Returns once no track of this process is unfinished.
    public static func waitForAll() async {
        while let track = unfinished.withLock({ $0.first }) {
            await track.finished()
        }
    }
}
