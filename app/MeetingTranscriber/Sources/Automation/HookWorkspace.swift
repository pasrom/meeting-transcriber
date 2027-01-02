#if !APPSTORE
    import Core
    import Foundation
    import os

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Hooks")

    /// What one run of a hook has of its own on disk: a folder to work in, with
    /// copies of the files the event is about, its standard input and its
    /// standard error, and its standard output when it is asked something.
    ///
    /// The streams are files and not pipes, already unlinked when the program
    /// starts. A program that never reads its input, or closes it, then blocks
    /// and breaks nothing, and one that outlives the app can go on writing: a
    /// pipe whose reader is gone would end it with SIGPIPE. The space is free
    /// again as soon as the last process holding a file has closed it.
    final class HookWorkspace: Sendable {
        /// Past this, `trimErrorOutput` empties standard error. A sample and not
        /// a cap: a program can write any amount between two looks.
        static let maxErrorBytes = 1024 * 1024

        /// The app makes notes from transcripts of up to 16 MiB
        /// (`PipelineQueue.maxTranscriptBytes`), and notes can hold one in full.
        /// More is no file of the app's, and could fill the disk.
        static let maxCopyBytes = 32 * 1024 * 1024
        private static let chunk = 1024 * 1024

        /// Of a name nobody else gives a folder there, since leftovers are removed.
        private static let prefix = "meeting-transcriber-hook-"

        /// A file could not be copied; `label` is its `HookFileCopy.label`.
        struct CopyError: Error {
            let label: String
        }

        let folder: URL
        let input: FileHandle
        let errorOutput: FileHandle
        /// Nil for an event, where nobody reads it.
        let output: FileHandle?
        /// What a ready-made hook is told, an address or a secret included, and
        /// so in no file. Closed in every other program the app starts.
        let settings: Pipe?
        /// The end of what was emptied out of the file.
        private let trimmed = OSAllocatedUnfairLock(initialState: Data())

        /// - Parameter parent: where the folder goes, the user's temporary folder.
        /// - Parameter hasSettings: whether `handOver` will be called.
        /// - Parameter keepsOutput: whether `answer` will be.
        init(in parent: URL, input payload: Data, hasSettings: Bool = false, keepsOutput: Bool = false) throws {
            folder = parent.appendingPathComponent(Self.prefix + UUID().uuidString, isDirectory: true)
            // Only the user can enter it, so nobody else sees the payload in
            // the moment before it is unlinked either.
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700],
            )
            HookFolderOwner(pid: getpid())?.write(on: folder)
            do {
                let stdin = folder.appendingPathComponent("stdin")
                try FileHandle(fileDescriptor: Self.open(stdin, O_WRONLY | O_CREAT | O_EXCL), closeOnDealloc: true)
                    .write(contentsOf: payload)
                // Opened again to read only: the program cannot change what it
                // was sent, and starts at the first byte.
                input = try FileHandle(fileDescriptor: Self.open(stdin, O_RDONLY), closeOnDealloc: true)
                try FileManager.default.removeItem(at: stdin)
                errorOutput = try Self.stream("stderr", in: folder)
                output = keepsOutput ? try Self.stream("stdout", in: folder) : nil
                settings = hasSettings ? Pipe() : nil
                // Whatever else the app starts meanwhile.
                for end in [settings?.fileHandleForReading, settings?.fileHandleForWriting].compactMap(\.self) {
                    guard fcntl(end.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw POSIXError(.EBADF) }
                }
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }

        /// A file for what the program writes. Appending, so that it goes on at the
        /// start of the file after that was emptied, instead of leaving a hole.
        private static func stream(_ name: String, in folder: URL) throws -> FileHandle {
            let file = folder.appendingPathComponent(name)
            let handle = try FileHandle(fileDescriptor: open(file, O_RDWR | O_CREAT | O_EXCL | O_APPEND), closeOnDealloc: true)
            try FileManager.default.removeItem(at: file)
            return handle
        }

        /// Puts all of the settings into the pipe and closes it, before there is
        /// a program: nothing waits for one that does not read them. Throws when
        /// they do not fit, which `HookSettingValue.limit` rules out.
        func handOver(_ lines: Data) throws {
            guard let end = settings?.fileHandleForWriting else { return }
            _ = fcntl(end.fileDescriptor, F_SETFL, O_NONBLOCK)
            let written = lines.withUnsafeBytes { Darwin.write(end.fileDescriptor, $0.baseAddress, $0.count) }
            guard written == lines.count else { throw POSIXError(.EMSGSIZE) }
            try end.close()
        }

        /// Puts a copy of each file into the folder, for the user to read only:
        /// the program may not be let into the folder the file is in, and the app
        /// is. Throws a `CopyError` for the first that could not be made, and
        /// `CancellationError` when `isAbandoned` says that nobody waits for them.
        func add(_ copies: [HookFileCopy], isAbandoned: () -> Bool = { false }) throws {
            // The files can be on a slow volume.
            assert(!Thread.isMainThread, "files are copied off the main thread")
            for copy in copies {
                do {
                    try add(copy, isAbandoned: isAbandoned)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let error = error as NSError
                    // Not its text, which names the file.
                    logger.error(
                        "hook_copy_failed file=\(copy.label, privacy: .public) error=\(error.domain, privacy: .public)/\(error.code, privacy: .public)",
                    )
                    throw CopyError(label: copy.label)
                }
            }
        }

        /// The content alone and no clone where that is small: a clone brings
        /// the locks and attributes of the original along.
        ///
        /// From a regular file only, as the app writes them, and with no link on
        /// the way: `HookFileCopy.source` has none, so one that is there now was
        /// put there since, and can lead to a file only the app may read.
        private func add(_ copy: HookFileCopy, isAbandoned: () -> Bool) throws {
            if isAbandoned() { throw CancellationError() }
            let target = folder.appendingPathComponent(copy.path)
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700],
            )
            let original: URL
            switch copy.source {
            case let .file(url):
                original = url

            case let .text(text):
                try FileHandle(fileDescriptor: Self.open(target, O_WRONLY | O_CREAT | O_EXCL, mode: 0o400), closeOnDealloc: true)
                    .write(contentsOf: Data(text.utf8))
                return
            }
            let source = try FileHandle(
                fileDescriptor: Self.open(original, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK), closeOnDealloc: true,
            )
            var file = stat()
            guard fstat(source.fileDescriptor, &file) == 0, file.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EFTYPE) }
            if file.st_size > Self.maxCopyBytes {
                guard copy.mayBeCloned else { throw POSIXError(.EFBIG) }
                try Self.clone(source.fileDescriptor, to: target)
                return
            }
            let destination = try FileHandle(
                fileDescriptor: Self.open(target, O_WRONLY | O_CREAT | O_EXCL, mode: 0o400), closeOnDealloc: true,
            )
            var left = Self.maxCopyBytes
            while let data = try source.read(upToCount: Self.chunk), !data.isEmpty {
                if isAbandoned() { throw CancellationError() }
                left -= data.count
                // It can have grown since the look at its size.
                guard left >= 0 else { throw POSIXError(.EFBIG) }
                try destination.write(contentsOf: data)
            }
        }

        /// Takes no time and no space, and a change to either file is not seen in
        /// the other. Fails on another volume than the one of the original: a
        /// recording is hundreds of megabytes.
        private static func clone(_ source: Int32, to target: URL) throws {
            guard fclonefileat(source, AT_FDCWD, target.path, UInt32(CLONE_NOOWNERCOPY)) == 0,
                  // A lock would keep the folder from being removed.
                  lchflags(target.path, 0) == 0, chmod(target.path, 0o400) == 0
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }

        /// From now on the folder is there for this program.
        func belongs(to pid: pid_t) {
            HookFolderOwner(pid: pid)?.write(on: folder)
        }

        private static func open(_ url: URL, _ flags: Int32, mode: mode_t = 0o600) throws -> Int32 {
            let descriptor = Darwin.open(url.path, flags | O_CLOEXEC, mode)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return descriptor
        }

        /// Takes the folder away. Whatever is still running in it keeps going.
        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }

        /// Removes the folders of runs whose end no app saw, because it quit or
        /// crashed before. One whose program still runs stays, and so does one
        /// another running copy of the app is just filling.
        static func removeAbandoned(in parent: URL) {
            let files = FileManager.default
            for name in (try? files.contentsOfDirectory(atPath: parent.path)) ?? [] where name.hasPrefix(prefix) {
                let item = parent.appendingPathComponent(name, isDirectory: true)
                // Not a link by that name.
                guard let values = try? files.attributesOfItem(atPath: item.path), values[.type] as? FileAttributeType == .typeDirectory
                else { continue }
                if let owner = HookFolderOwner(of: item) {
                    guard !owner.isRunning else { continue }
                } else {
                    // Its app ended, or is, between making and marking it.
                    guard let changed = values[.modificationDate] as? Date, changed.timeIntervalSinceNow < -3600 else { continue }
                }
                try? files.removeItem(at: item)
            }
        }

        /// Empties standard error once it is past `maxErrorBytes`, keeping its
        /// end. A program that writes without end would otherwise fill the
        /// disk, and with it end the recording that may be running; stopping it
        /// instead would punish one that is only talkative.
        func trimErrorOutput() {
            trimmed.withLock { trimmed in
                guard errorSize > Self.maxErrorBytes else { return }
                trimmed = errorTail(after: trimmed)
                ftruncate(errorOutput.fileDescriptor, 0)
            }
        }

        /// The last `HookRunner.errorTailBytes` the program wrote, as text.
        var errorText: String {
            let tail = trimmed.withLock { errorTail(after: $0) }
            // The cut can fall inside a character; its rest is no text.
            let start = tail.firstIndex { $0 & 0xC0 != 0x80 } ?? tail.endIndex
            // Lossy on purpose: one stray byte must not cost the whole text.
            // swiftlint:disable:next optional_data_string_conversion
            return String(decoding: tail[start...], as: UTF8.self)
        }

        /// Whether the program has written more than an answer may hold. No hard
        /// limit: looked at once a second, and a program can write any amount in
        /// between, as it can to any other file with the rights of the user.
        var hasTooMuchOutput: Bool {
            output.map { Self.size(of: $0) > HookRunner.maxAnswerBytes } ?? false
        }

        /// What the program wrote, to be read after its end. Nil when that is too
        /// much, and never more than that in memory, whatever a child of it that
        /// goes on adds meanwhile.
        func answer() -> Data? {
            guard let output else { return Data() }
            var buffer = [UInt8](repeating: 0, count: HookRunner.maxAnswerBytes + 1)
            let count = max(0, pread(output.fileDescriptor, &buffer, buffer.count, 0))
            return count < buffer.count ? Data(buffer.prefix(count)) : nil
        }

        private static func size(of file: FileHandle) -> Int {
            var status = stat()
            return fstat(file.fileDescriptor, &status) == 0 ? Int(status.st_size) : 0
        }

        private var errorSize: Int {
            Self.size(of: errorOutput)
        }

        private func errorTail(after earlier: Data) -> Data {
            let wanted = HookRunner.errorTailBytes
            var buffer = [UInt8](repeating: 0, count: wanted)
            let count = pread(errorOutput.fileDescriptor, &buffer, wanted, off_t(max(0, errorSize - wanted)))
            return Data((earlier + buffer.prefix(max(0, count))).suffix(wanted))
        }
    }
#endif
