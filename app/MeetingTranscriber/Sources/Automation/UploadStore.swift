import Audio
import Core

#if !APPSTORE
    import Foundation
    import os
    import UniformTypeIdentifiers

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "UploadStore")

    /// Where the body of one `POST /v1/upload` is written while it arrives.
    /// `finish` and `discard` are the only ways a sink ends; whichever comes
    /// first ends it, and every later call of either does nothing (`finish`
    /// then throws). The connection reader writes from its actor, so a sink
    /// is `Sendable`; a test injects one that fails.
    package protocol UploadSink: AnyObject, Sendable {
        func write(_ data: Data) throws
        /// Close the file and give it its final name, which is returned.
        func finish() throws -> URL
        /// Close the file and delete it.
        func discard()
    }

    enum UploadSinkError: Error {
        case ended
    }

    /// What the connection reader does with an upload once its head is
    /// known: refuse it with a response, or write its body to a sink.
    enum UploadAdmission: Sendable {
        case refuse(HTTPResponse)
        case accept(any UploadSink)
    }

    /// The production sink: `<id>.<ext>.part`, opened 0600 with `O_EXCL`,
    /// renamed to `<id>.<ext>` when complete.
    final class FileUploadSink: UploadSink {
        private struct State {
            var fd: Int32
            var ended = false
        }

        let partURL: URL
        let finalURL: URL
        private let state: OSAllocatedUnfairLock<State>
        private let onEnd: @Sendable () -> Void

        /// Nil when the file cannot be created; `errno` says why.
        init?(finalURL: URL, onEnd: @escaping @Sendable () -> Void) {
            let partURL = finalURL.appendingPathExtension("part")
            let fd = open(partURL.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(FileManager.ownerOnlyPermissions))
            guard fd >= 0 else {
                logger.error("Upload file not created (errno \(errno, privacy: .public))") // before anything can overwrite it
                return nil
            }
            self.partURL = partURL
            self.finalURL = finalURL
            state = OSAllocatedUnfairLock(initialState: State(fd: fd))
            self.onEnd = onEnd
        }

        func write(_ data: Data) throws {
            try state.withLock { state in
                guard !state.ended else { throw UploadSinkError.ended }
                try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < raw.count {
                        let written = Darwin.write(state.fd, base + offset, raw.count - offset)
                        if written < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        offset += written
                    }
                }
            }
        }

        func finish() throws -> URL {
            let failure: Int32? = try state.withLock { state in
                guard !state.ended else { throw UploadSinkError.ended }
                state.ended = true
                let closed = close(state.fd) == 0
                guard closed, rename(partURL.path, finalURL.path) == 0 else {
                    let failure = errno
                    unlink(partURL.path)
                    return failure
                }
                return nil
            }
            onEnd()
            if let failure { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
            return finalURL
        }

        func discard() {
            let ended = state.withLock { state in
                guard !state.ended else { return false }
                state.ended = true
                close(state.fd)
                unlink(partURL.path)
                return true
            }
            if ended { onEnd() }
        }
    }

    /// The uploads of one `DebugRPCServer`: admission, the unused uploads and
    /// their IDs, and the start sweep. One per server, like its idempotency
    /// store, so an ID is as short-lived as the token: unknown after a
    /// restart.
    ///
    /// An upload ID is 32 lowercase hex characters from 16 random bytes and
    /// names the stored file `<id>.<ext>`; a client's string is only ever
    /// compared with the IDs held here, never put into a path.
    ///
    /// The disk bound counts the folder itself: every file of the store's
    /// pattern, being received, unused, or owned by a job that still reads it.
    /// The queue has no length limit, so files owned by jobs need a bound of
    /// their own, and the folder is the one count that includes them.
    @MainActor
    package final class UploadStore {
        package struct Limits {
            var maxInFlight = 2
            var maxUnused = 8
            var maxStored = 16
            /// Free space kept on the volume: an upload larger than what is
            /// available minus this is refused with 507.
            var freeSpaceReserve: Int64 = 1 << 30
        }

        enum Refusal: Error, Equatable {
            /// No `filename`, one that does not decode, no extension, or an
            /// empty body.
            case badRequest
            /// An extension the import panel does not accept.
            case unsupportedType
            /// Two uploads already being received.
            case busy
            /// The folder holds its limit of files and none is unused.
            case full
            /// Not enough free space for the declared length.
            case insufficientStorage
            /// The folder or file could not be created, or no random ID.
            case failed
        }

        package struct Unused: Equatable {
            package let id: String
            package let url: URL
            package let title: String
        }

        /// What an upload ID stands for: an unused upload, the job already made
        /// from it, or nothing (never issued, dropped as the oldest unused, or
        /// from an earlier server start).
        enum Resolution: Equatable {
            case unused(Unused)
            case used(jobID: UUID)
            case unknown
        }

        let directory: URL
        let limits: Limits
        /// Uploads being received. Shared with their sinks, which end on the
        /// reader's actor: released by the sink's end only, so every admitted
        /// upload counts down exactly once, before its response is sent.
        let inFlight = OSAllocatedUnfairLock(initialState: 0)
        /// Unused uploads in arrival order, oldest first.
        private(set) var unused: [Unused] = []
        /// Upload ID -> the job made from it, bounded like the idempotency
        /// keys, so a repeated request returns that job instead of a second run.
        private var used = IdempotencyStore()
        private let ffmpegAvailable: () -> Bool
        private let availableCapacity: (URL) -> Int64?
        private let randomBytes: (Int) throws -> [UInt8]
        private let makeSink: SinkFactory

        /// Opens the sink for an upload's final URL; `onEnd` must run once when
        /// the sink ends. Nil when the file cannot be created. A test injects
        /// a sink that fails.
        package typealias SinkFactory = (URL, @escaping @Sendable () -> Void) -> (any UploadSink)?
        nonisolated static func fileSink(_ url: URL, onEnd: @escaping @Sendable () -> Void) -> (any UploadSink)? {
            FileUploadSink(finalURL: url, onEnd: onEnd)
        }

        package init(
            directory: URL,
            limits: Limits = Limits(),
            ffmpegAvailable: @escaping () -> Bool = { FFmpegHelper.isAvailable },
            availableCapacity: @escaping (URL) -> Int64? = UploadStore.volumeAvailableCapacity,
            randomBytes: @escaping (Int) throws -> [UInt8] = UploadStore.secureRandomBytes,
            makeSink: @escaping SinkFactory = UploadStore.fileSink,
        ) {
            self.directory = directory
            self.limits = limits
            self.ffmpegAvailable = ffmpegAvailable
            self.availableCapacity = availableCapacity
            self.randomBytes = randomBytes
            self.makeSink = makeSink
        }

        // MARK: - Names

        /// `<32 hex>.<ext>`, with or without `.part`. A stray file such as
        /// `.DS_Store` is neither counted nor swept.
        nonisolated static func isStoreFileName(_ name: String) -> Bool {
            name.wholeMatch(of: /[0-9a-f]{32}\.[a-z0-9]{1,5}(\.part)?/) != nil
        }

        /// Whether `id` has the shape of an upload ID. Checked before any
        /// lookup, so a malformed one is a 400, not a 404.
        nonisolated static func isWellFormedID(_ id: String) -> Bool {
            id.wholeMatch(of: /[0-9a-f]{32}/) != nil
        }

        /// The `filename` query value, percent-decoded; `+` stays a plus. Nil
        /// when missing or not decodable.
        nonisolated static func decodedFilename(_ raw: String?) -> String? {
            guard let decoded = raw?.removingPercentEncoding, !decoded.isEmpty else { return nil }
            return decoded
        }

        /// The text after the last dot, lowercased, when it is 1 to 5 ASCII
        /// letters or digits. The loader picks its decoder by it.
        nonisolated static func fileExtension(of filename: String) -> String? {
            guard let dot = filename.lastIndex(of: ".") else { return nil }
            let ext = filename[filename.index(after: dot)...]
            guard ext.wholeMatch(of: /[A-Za-z0-9]{1,5}/) != nil else { return nil }
            return ext.lowercased()
        }

        /// The job title for an upload: the stem of the last path component of
        /// the client's file name (`/` or `\` separated, so a Windows path
        /// gives its file name too), without control characters or line
        /// breaks, at most 80 characters, "Upload" when nothing is left.
        /// Display text and input to the output basename, whose slug keeps
        /// only its own set of characters, never a path component of the
        /// upload itself.
        nonisolated static func title(fromFilename raw: String?) -> String {
            let name = decodedFilename(raw).map { String($0.split { $0 == "/" || $0 == "\\" }.last ?? "") } ?? ""
            let stem = name.lastIndex(of: ".").map { String(name[..<$0]) } ?? name
            let dropped = CharacterSet.controlCharacters.union(.newlines)
            let cleaned = String(String.UnicodeScalarView(stem.unicodeScalars.filter { !dropped.contains($0) }))
                .trimmingCharacters(in: .whitespaces)
            let title = String(cleaned.prefix(80))
            return title.isEmpty ? "Upload" : title
        }

        /// Whether the import panel accepts `ext`: the upload route and the
        /// panel share one list, so MKV and WebM only with ffmpeg.
        func acceptsExtension(_ ext: String) -> Bool {
            guard let type = UTType(filenameExtension: ext) else { return false }
            return AudioImportTypes.pickerTypes(ffmpegAvailable: ffmpegAvailable()).contains { type.conforms(to: $0) }
        }

        // MARK: - Admission

        /// Admit one upload, or say why not. Checked in this order, and nothing
        /// is dropped here: an old unused upload goes only once a new one is
        /// stored completely (`register`), so a refused or failed upload never
        /// costs one.
        func admit(filename raw: String?, declaredLength: Int) -> Result<any UploadSink, Refusal> {
            guard let filename = Self.decodedFilename(raw), let ext = Self.fileExtension(of: filename),
                  declaredLength > 0 else { return .failure(.badRequest) }
            guard acceptsExtension(ext) else { return .failure(.unsupportedType) }
            guard inFlight.withLock({ $0 }) < limits.maxInFlight else { return .failure(.busy) }
            guard storedFileNames().count < limits.maxStored || !unused.isEmpty else { return .failure(.full) }
            if let available = availableCapacity(directory), Int64(declaredLength) > available - limits.freeSpaceReserve {
                return .failure(.insufficientStorage)
            }
            guard prepareDirectory(), let bytes = try? randomBytes(16), bytes.count == 16 else { return .failure(.failed) }
            let id = bytes.map { String(format: "%02x", $0) }.joined()
            let count = inFlight
            count.withLock { $0 += 1 }
            guard let sink = makeSink(directory.appendingPathComponent("\(id).\(ext)"), { count.withLock { $0 -= 1 } }) else {
                count.withLock { $0 -= 1 }
                return .failure(.failed)
            }
            return .success(sink)
        }

        /// Record a completely stored upload as unused and return its ID. Then,
        /// while more than `maxUnused` are unused or more than `maxStored`
        /// files are at rest (uploads still arriving are not counted here;
        /// they hold up to `maxInFlight` more), the oldest other unused upload
        /// is dropped. When none is left to drop and the folder is still over
        /// its limit, the new file is discarded instead and nil returned: the
        /// new upload is never dropped behind a 200. That happens when the
        /// intended victim was turned into a job while this upload arrived,
        /// or when two uploads admitted against one victim were both at rest
        /// before either was recorded: the first recorded counts the other's
        /// file too, drops the victim, is still over the limit and is refused,
        /// and the second then fits. Recorded one after the other instead, both
        /// complete and the second drops the first, by the same oldest-unused
        /// rule.
        func register(_ file: URL, title: String) -> String? {
            let id = file.deletingPathExtension().lastPathComponent
            unused.append(Unused(id: id, url: file, title: title))
            var atRest = storedFileNames().count { !$0.hasSuffix(".part") }
            while unused.count > limits.maxUnused || atRest > limits.maxStored {
                guard let victim = unused.firstIndex(where: { $0.id != id }) else {
                    unused.removeAll { $0.id == id }
                    Self.remove(file)
                    return nil
                }
                Self.remove(unused.remove(at: victim).url)
                atRest -= 1
            }
            return id
        }

        // MARK: - Turning an upload into a job

        /// Look up a well-formed ID; the caller checks the shape first
        /// (`isWellFormedID`), so a malformed one is a 400, not a 404.
        func resolve(_ id: String) -> Resolution {
            if let jobID = used.lookup(id)?.first { return .used(jobID: jobID) }
            return unused.first { $0.id == id }.map(Resolution.unused) ?? .unknown
        }

        /// The upload `id` is now `jobID`'s: it leaves the unused uploads, so
        /// it is never dropped or turned into a second job. The caller enqueues
        /// and records in one main-actor turn, with no `await` between, so two
        /// requests naming one ID cannot both enqueue it.
        func markUsed(_ id: String, jobID: UUID) {
            unused.removeAll { $0.id == id }
            used.remember(id, [jobID])
        }

        // MARK: - Folder

        private var swept = false

        /// Delete every file of the store's pattern, `.part` included, whose
        /// name is not in `keeping`. Once per store, at server start, before
        /// any upload can arrive: the listener can report ready again while it
        /// runs, and a second sweep would delete this server's own unused and
        /// arriving uploads.
        func sweep(keeping names: Set<String>) {
            guard !swept else { return }
            swept = true
            for name in storedFileNames() where !names.contains(name) {
                Self.remove(directory.appendingPathComponent(name))
            }
        }

        private func storedFileNames() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter(Self.isStoreFileName)
        }

        /// Create the folder 0700, or put that mode back on an existing one.
        private func prepareDirectory() -> Bool {
            let fm = FileManager.default
            let mode = [FileAttributeKey.posixPermissions: FileManager.ownerOnlyDirectoryPermissions]
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: mode)
                try fm.setAttributes(mode, ofItemAtPath: directory.path)
                return true
            } catch {
                logger.error("Uploads folder not usable: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }

        private static func remove(_ url: URL) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch CocoaError.fileNoSuchFile {
                // Already gone.
            } catch {
                logger.error("Upload not deleted: \(error.localizedDescription, privacy: .public)")
            }
        }

        // MARK: - Production sources

        /// Space available on the volume holding `url` (or its nearest
        /// existing ancestor): the figure for important usage, else the plain
        /// one when that is nil or 0. Nil when neither can be read.
        nonisolated static func volumeAvailableCapacity(_ url: URL) -> Int64? {
            var probe = url
            while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
                probe.deleteLastPathComponent()
            }
            let values = try? probe.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
            ])
            if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
            return values?.volumeAvailableCapacity.map(Int64.init)
        }

        /// Bytes from `SecRandomCopyBytes`; throws when it fails, and then the
        /// upload is refused. No fallback: the ID is the only thing between a
        /// token holder and another upload.
        nonisolated static func secureRandomBytes(_ count: Int) throws -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: count)
            let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
            guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
            return bytes
        }
    }
#endif
