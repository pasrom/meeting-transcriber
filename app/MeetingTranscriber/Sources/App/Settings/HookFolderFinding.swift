#if !APPSTORE
    import Darwin
    import Foundation
    import os

    /// What the form says about the folder of a ready-made hook. None of it keeps
    /// the hook from being saved: a disk can be away for a while.
    enum HookFolderFinding: Equatable {
        /// Nothing there, or a file.
        case missing
        case notWritable
        /// Measured with NFS: macOS refuses a hook's new files there.
        case networkVolume
        /// Nobody has tried a hook there yet.
        case iCloudDrive
        case doesNotAnswer
        /// The app may not look, or the disk refused.
        case unknown

        /// How long the disk has before the form says that it does not answer.
        static let patience = Duration.seconds(3)

        /// Asks the disk, so it can take as long as that likes: never on the main
        /// thread, see `HookFolderLooks`.
        static func look(at path: String) -> Self? {
            var (file, volume) = (stat(), statfs())
            guard stat(path, &file) == 0 else { return [ENOENT, ENOTDIR].contains(errno) ? .missing : .unknown }
            guard file.st_mode & S_IFMT == S_IFDIR else { return .missing }
            guard statfs(path, &volume) == 0 else { return .unknown }
            guard volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return .networkVolume }
            guard access(path, W_OK) == 0 else { return .notWritable }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            let isInICloud = path.contains("/Library/Mobile Documents/")
                || (try? folder.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
            return isInICloud ? .iCloudDrive : nil
        }
    }

    /// Looks at folders, each on a thread of its own, which nothing can end while
    /// the disk hangs. So there is one look at a folder at a time: who asks
    /// meanwhile gets the answer of that one.
    final class HookFolderLooks: Sendable {
        typealias Findings = AsyncStream<HookFolderFinding?>

        static let shared = HookFolderLooks()

        /// Who waits for the look at a folder, by the bytes of its path. A folder
        /// that is not in it is not being looked at.
        private let waiting = OSAllocatedUnfairLock(initialState: [[UInt8]: [UUID: Findings.Continuation]]())

        /// What `look` finds, and `doesNotAnswer` before that when it takes long.
        func findings(
            at path: String, clock: any Clock<Duration> = ContinuousClock(), look: @escaping @Sendable (String) -> HookFolderFinding?,
        ) -> Findings {
            let ((findings, sink), id, key) = (Findings.makeStream(), UUID(), Array(path.utf8))
            let limit = Task { [waiting] in
                guard await (try? clock.sleep(for: HookFolderFinding.patience)) != nil else { return }
                // Under the lock, and only to one that still waits: said after the
                // answer of the disk, it would be the last word.
                waiting.withLock { _ = $0[key]?[id]?.yield(.doesNotAnswer) }
            }
            sink.onTermination = { [waiting] _ in
                limit.cancel()
                waiting.withLock { _ = $0[key]?.removeValue(forKey: id) }
            }
            let isFirst = waiting.withLock { waiting in
                defer { waiting[key, default: [:]][id] = sink }
                return waiting[key] == nil
            }
            guard isFirst else { return findings }
            Thread.detachNewThread { [waiting] in
                let finding = look(path)
                for sink in (waiting.withLock { $0.removeValue(forKey: key) } ?? [:]).values {
                    sink.yield(finding)
                    sink.finish()
                }
            }
            return findings
        }
    }
#endif
