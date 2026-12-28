import Darwin
import Foundation
import os.log

/// Failure logger for the store itself. Spelled `os.Logger` so a write error
/// cannot recurse into this store.
private let diagnosticLogStoreFailureLogger = os.Logger(
    subsystem: AppPaths.logSubsystem,
    category: "DiagnosticLogStore",
)

/// One diagnostics line held in memory and written to the persistent log file.
package struct DiagnosticLogEntry: Sendable, Equatable {
    package let date: Date
    package let level: String
    package let subsystem: String
    package let category: String
    package let message: String
}

/// In-process mirror of the app's own log lines.
///
/// Standard users on macOS 26 cannot run `log stream`, `log show`, or open
/// `OSLogStore`, including `OSLogStore(scope: .currentProcessIdentifier)`.
/// Measured on macOS 26.6.2: opening that store as a standard user fails with
/// `Foundation._GenericObjCError` code 0. The persistent diagnostics file and
/// `GET /log` therefore cannot read the unified log for those users. This
/// store records each line when `AppLogger` writes it, keeps a bounded
/// in-memory window for live reads, and appends the same lines to the daily
/// file `DiagnosticExporter` already reads.
///
/// The in-memory append is synchronous. Formatting and the file write run on
/// `writer`, so a capture or device-change thread that logs does not wait on
/// disk. `flush()` drains that queue.
///
/// `@unchecked Sendable`: memory and the writing flag go through `lock`.
/// File handles are touched only on `writer`.
package final class DiagnosticLogStore: @unchecked Sendable {
    package static let shared = DiagnosticLogStore()

    /// Matches `GET /log`'s `maxLimit`, so a live read can still return the
    /// newest 5000 lines of this process. The buffer may hold up to twice
    /// that between drops: once it reaches `2 * memoryCapacity` the older
    /// half is removed in one go, the same amortised bound `RPCLogCollector`
    /// uses, rather than shifting the array on every line.
    static let memoryCapacity = 5000

    /// A line in memory, and the daily file that has it as well: nil while its
    /// write is pending, and for good when it was not written.
    private struct Held {
        let entry: DiagnosticLogEntry
        var file: String?
    }

    /// Size at which a day's file is full. A day keeps two such files, so it
    /// always has its newest 25 MB, six times what the app wrote on the busiest
    /// of 30 measured days (4.2 MB), and 30 days stay below 1.5 GB.
    static let defaultPartSizeLimit = 25 * 1024 * 1024

    private let lock = NSLock()
    private var held: [Held] = []
    /// How many lines were dropped from the front of `held`, so a line's number
    /// in the order of recording stays valid across drops.
    private var droppedCount = 0
    /// Date of the newest line dropped from the in-memory window. Nil until
    /// the first batch drop. `GET /log` uses it to set `truncated` when the
    /// requested window reaches a line the store no longer holds.
    private var newestDroppedDate: Date?
    /// The same for the lines that no file had when they were dropped. Counts a
    /// line still queued for the file too, which takes thousands logged at once.
    private var newestLostDate: Date?
    private var writing = false
    private let append: @Sendable (FileHandle, Data) throws -> Void
    private let writer = DispatchQueue(label: "com.meetingtranscriber.diagnostic-log-store.writer")
    private var fileDirectory: URL?
    private var fileHandle: FileHandle?
    private var openedFile: URL?
    private var openedDateString: String?
    /// The name the open file has on disk: the one in `openedFile`, or the
    /// earlier part's after a rename whose new file could not be opened.
    private var openedName: String?
    /// Set when a full file could not be set aside, so that is not tried again
    /// for every line. Opening another file clears it.
    private var keepsFullFile = false
    private var loggedWriteFailure = false
    private let now: () -> Date
    private let processName: String
    private let processIdentifier: Int32
    private let partSizeLimit: Int

    private static let stampFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        return fmt
    }()

    package init(
        now: @escaping () -> Date = { Date() },
        processName: String = ProcessInfo.processInfo.processName,
        processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier,
        append: @escaping @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) },
        partSizeLimit: Int = defaultPartSizeLimit,
    ) {
        self.append = append
        self.now = now
        self.processName = processName
        self.processIdentifier = processIdentifier
        self.partSizeLimit = partSizeLimit
    }

    /// Record one line. Always kept in memory. `.debug` stays in memory for
    /// `GET /log` and is not written to disk: the old `log stream --info`
    /// file did not keep debug lines either, and a 30-day debug file would
    /// grow without helping an export a user shares.
    package func record(
        level: String,
        subsystem: String,
        category: String,
        message: String,
        date: Date? = nil,
    ) {
        let entry = DiagnosticLogEntry(
            date: date ?? now(),
            level: level,
            subsystem: subsystem,
            category: category,
            message: message,
        )
        lock.lock()
        held.append(Held(entry: entry))
        if held.count >= 2 * Self.memoryCapacity {
            let dropCount = held.count - Self.memoryCapacity
            let dropped = held.prefix(dropCount)
            newestDroppedDate = (dropped.map(\.entry.date) + [newestDroppedDate].compactMap(\.self)).max()
            let lost = dropped.filter { $0.file == nil && $0.entry.level != "debug" }
            newestLostDate = (lost.map(\.entry.date) + [newestLostDate].compactMap(\.self)).max()
            held.removeFirst(dropCount)
            droppedCount += dropCount
        }
        if writing, level != "debug" {
            let number = droppedCount + held.count - 1
            writer.async { self.writeOnWriter(entry, number: number) }
        }
        lock.unlock()
    }

    /// Entries from `since` on, oldest first. May include more than
    /// `memoryCapacity` lines until the next batch drop; callers that need a
    /// hard cap, such as `GET /log`, apply their own limit.
    package func snapshot(since: Date) -> [DiagnosticLogEntry] {
        read(since: since).entries
    }

    /// Snapshot plus the newest dropped line's date, taken under one lock so
    /// a drop cannot land between the two reads and hide a missing line.
    package func read(since: Date) -> (entries: [DiagnosticLogEntry], newestDroppedDate: Date?) {
        lock.lock()
        defer { lock.unlock() }
        return (held.map(\.entry).filter { $0.date >= since }, newestDroppedDate)
    }

    /// The lines from `since` on that belong in the daily file, in its format,
    /// each with the file that has it. A line without one was not written: the
    /// writer never started, or the write failed.
    func fileLines(since: Date) -> DiagnosticExporter.LogReading {
        lock.lock()
        let end = droppedCount + held.count
        lock.unlock()
        // Every line before `end` that is to be written is queued by now, so
        // once the queue has drained, no write among them is still pending.
        return writer.sync {
            lock.lock()
            let recent = held.prefix(max(0, end - droppedCount))
                .filter { $0.entry.date >= since && $0.entry.level != "debug" }
            let lost = newestLostDate
            lock.unlock()
            return DiagnosticExporter.LogReading(
                lines: recent.map { line in
                    DiagnosticExporter.LogLine(date: line.entry.date, text: formatLine(line.entry), file: line.file)
                },
                newestLostDate: lost,
            )
        }
    }

    /// Open today's file in `directory` and write the lines no file has yet,
    /// each to the daily file of its own timestamp. Safe to call again: a
    /// second start is a no-op while writing is already on.
    func startWriting(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lock.lock()
        if writing {
            lock.unlock()
            return
        }
        let pending = held.enumerated()
            .filter { $0.element.entry.level != "debug" && $0.element.file == nil }
            .map { (number: droppedCount + $0.offset, entry: $0.element.entry) }
        // Set before the replay so a line recorded while the replay runs is
        // enqueued behind it on `writer`, rather than missed or written twice.
        writing = true
        lock.unlock()
        do {
            try writer.sync {
                fileDirectory = directory
                for line in pending {
                    writeOnWriter(line.entry, number: line.number)
                }
                try openFile(for: now())
            }
        } catch {
            stopWriting()
            throw error
        }
    }

    /// Flush and close the current file. Memory is kept so `GET /log` still
    /// works after the writer stops.
    func stopWriting() {
        lock.lock()
        writing = false
        lock.unlock()
        writer.sync {
            try? fileHandle?.synchronize()
            try? fileHandle?.close()
            fileHandle = nil
            fileDirectory = nil
            openedFile = nil
            openedDateString = nil
            openedName = nil
        }
    }

    /// Drain pending writes and push buffered bytes to disk. No-op when
    /// writing is off.
    package func flush() {
        writer.sync {
            try? fileHandle?.synchronize()
        }
    }

    /// Format one entry the way `DiagnosticExporter.parseLineDate` expects:
    /// a syslog-style timestamp, then the rest of the line. Call only from
    /// `writer`; `stampFormatter` is not thread-safe.
    func formatLine(_ entry: DiagnosticLogEntry) -> String {
        let stamp = Self.stampFormatter.string(from: entry.date)
        let body = entry.message.replacingOccurrences(of: "\n", with: "\n    ")
        return "\(stamp)  localhost \(processName)[\(processIdentifier)]: "
            + "[\(entry.level)] \(entry.subsystem)/\(entry.category): \(body)"
    }

    /// `number` is the line's place in the order of recording.
    private func writeOnWriter(_ entry: DiagnosticLogEntry, number: Int) {
        openOrRotate(to: entry.date)
        splitWhenFull()
        let line = formatLine(entry) + "\n"
        // The open file, not the file of the line's own day: when that one
        // could not be opened, the line goes into the one before.
        guard writeBytes(Data(line.utf8)), let openedName else { return }
        lock.lock()
        defer { lock.unlock() }
        guard number >= droppedCount else { return }
        held[number - droppedCount].file = openedName
    }

    /// Whether the open file took `data`.
    private func writeBytes(_ data: Data) -> Bool {
        guard let fileHandle else { return false }
        do {
            try append(fileHandle, data)
            loggedWriteFailure = false
            return true
        } catch {
            logWriteFailure("diagnostic log write failed \(DiagnosticExporter.errorCode(error))")
            return false
        }
    }

    private func openOrRotate(to date: Date) {
        let stamp = PersistentDiagnosticLog.dateString(for: date)
        if fileHandle != nil, stamp == openedDateString { return }
        do {
            try openFile(for: date)
        } catch {
            logWriteFailure("diagnostic log open failed errno=\(posixErrno(from: error))")
        }
    }

    /// Set a full file aside as the day's earlier part, replacing the one before
    /// it, and go on in a new file that says so. If that fails, the lines keep
    /// going to the full file: the newest ones matter more than the limit.
    private func splitWhenFull() {
        guard let handle = fileHandle, let file = openedFile, !keepsFullFile else { return }
        let fd = handle.fileDescriptor
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_size >= off_t(partSizeLimit) else { return }
        // Another copy of the app may be at the same point. Whoever has the
        // lock moves the file; the other sees below that it was moved. Not
        // waiting for the lock costs at most a few lines over the limit.
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { if fileHandle === handle { flock(fd, LOCK_UN) } }

        var current = stat()
        let isCurrent = lstat(file.path, &current) == 0
            && current.st_ino == opened.st_ino && current.st_dev == opened.st_dev
        let earlier = PersistentDiagnosticLog.earlierPart(of: file)
        let removesLines = isCurrent && FileManager.default.fileExists(atPath: earlier.path)
        if isCurrent, rename(file.path, earlier.path) != 0 {
            keepsFullFile = true
            logWriteFailure("diagnostic log split failed errno=\(errno)")
            return
        }
        // Also false for a file somebody deleted; its lines count as unwritten.
        let isEarlier = lstat(earlier.path, &current) == 0
            && current.st_ino == opened.st_ino && current.st_dev == opened.st_dev
        let newName = isEarlier ? earlier.lastPathComponent : nil
        // Once per move: while the new file cannot be opened, every line gets
        // here again, and the marks already name the earlier part.
        if openedName != newName {
            moveMarks(from: file.lastPathComponent, to: newName, replacing: earlier)
        }
        do {
            try openFile(at: file)
        } catch {
            logWriteFailure("diagnostic log open failed errno=\(posixErrno(from: error))")
            return
        }
        guard isCurrent else { return }
        let notice = DiagnosticLogEntry(
            date: now(),
            level: "notice",
            subsystem: AppPaths.logSubsystem,
            category: "DiagnosticLogStore",
            message: "daily_log_file_full earlier_lines=\(earlier.lastPathComponent) removed=\(removesLines)",
        )
        _ = writeBytes(Data((formatLine(notice) + "\n").utf8))
    }

    /// After `name` became the earlier part, or was lost when `newName` is nil:
    /// its lines in memory are marked with the new name, and those of the part
    /// it replaced with none, so an export takes them from memory.
    private func moveMarks(from name: String, to newName: String?, replacing earlier: URL) {
        openedName = newName
        lock.lock()
        defer { lock.unlock() }
        for index in held.indices {
            if held[index].file == earlier.lastPathComponent {
                held[index].file = nil
            } else if held[index].file == name {
                held[index].file = newName
            }
        }
    }

    private func openFile(for date: Date) throws {
        guard let directory = fileDirectory else { return }
        try openFile(at: directory.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: date)))
        openedDateString = PersistentDiagnosticLog.dateString(for: date)
    }

    /// Open or create the daily file with `O_APPEND`, `O_NOFOLLOW` and
    /// owner-only mode. Two copies of the app can share the log folder, so
    /// each write has to land at the current end of file rather than at a
    /// remembered offset. `O_NOFOLLOW` refuses a symbolic link in place of
    /// the day's file, so `fchmod` on the opened descriptor cannot change
    /// another file's permissions.
    private func openFile(at target: URL) throws {
        let fd = open(
            target.path,
            O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW,
            mode_t(FileManager.ownerOnlyPermissions),
        )
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // `open` applies the mode only when it creates the file. An existing
        // file from an earlier build may still be group- or world-readable.
        let chmodFailed = fchmod(fd, mode_t(FileManager.ownerOnlyPermissions)) != 0
        let chmodErrno = errno
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // Open the new handle before closing the old one. If this open had
        // failed, the caller keeps the previous file.
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = handle
        openedFile = target
        openedName = target.lastPathComponent
        keepsFullFile = false
        loggedWriteFailure = false
        if chmodFailed {
            logWriteFailure("diagnostic log chmod failed errno=\(chmodErrno)")
        }
    }

    private func posixErrno(from error: any Error) -> String {
        if let posix = error as? POSIXError {
            return String(posix.code.rawValue)
        }
        return DiagnosticExporter.errorCode(error)
    }

    private func logWriteFailure(_ message: String) {
        guard !loggedWriteFailure else { return }
        loggedWriteFailure = true
        diagnosticLogStoreFailureLogger.error("\(message, privacy: .public)")
    }
}
