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

    private let lock = NSLock()
    private var entries: [DiagnosticLogEntry] = []
    /// Date of the newest line dropped from the in-memory window. Nil until
    /// the first batch drop. `GET /log` uses it to set `truncated` when the
    /// requested window reaches a line the store no longer holds.
    private var newestDroppedDate: Date?
    private var writing = false
    private let writer = DispatchQueue(label: "com.meetingtranscriber.diagnostic-log-store.writer")
    private var fileDirectory: URL?
    private var fileHandle: FileHandle?
    private var openedDateString: String?
    private var loggedWriteFailure = false
    private let now: () -> Date
    private let processName: String
    private let processIdentifier: Int32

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
    ) {
        self.now = now
        self.processName = processName
        self.processIdentifier = processIdentifier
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
        entries.append(entry)
        if entries.count >= 2 * Self.memoryCapacity {
            let dropCount = entries.count - Self.memoryCapacity
            if let dropped = entries.prefix(dropCount).map(\.date).max(),
               newestDroppedDate.map({ dropped > $0 }) ?? true {
                newestDroppedDate = dropped
            }
            entries.removeFirst(dropCount)
        }
        if writing, level != "debug" {
            writer.async { self.writeOnWriter(entry) }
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
        return (entries.filter { $0.date >= since }, newestDroppedDate)
    }

    /// Open today's file in `directory` and write lines recorded before
    /// writing started, each to the daily file of its own timestamp. Safe to
    /// call again: a second start is a no-op while writing is already on.
    func startWriting(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lock.lock()
        if writing {
            lock.unlock()
            return
        }
        let pending = entries.filter { $0.level != "debug" }
        // Set before the replay so a line recorded while the replay runs is
        // enqueued behind it on `writer`, rather than missed or written twice.
        writing = true
        lock.unlock()
        do {
            try writer.sync {
                fileDirectory = directory
                for entry in pending {
                    writeOnWriter(entry)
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
            openedDateString = nil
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

    private func writeOnWriter(_ entry: DiagnosticLogEntry) {
        openOrRotate(to: entry.date)
        let line = formatLine(entry) + "\n"
        writeBytes(Data(line.utf8))
    }

    private func writeBytes(_ data: Data) {
        do {
            try fileHandle?.write(contentsOf: data)
            if fileHandle != nil {
                loggedWriteFailure = false
            }
        } catch {
            logWriteFailure("diagnostic log write failed \(DiagnosticExporter.errorCode(error))")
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

    /// Open or create the daily file with `O_APPEND`, `O_NOFOLLOW` and
    /// owner-only mode. Two copies of the app can share the log folder, so
    /// each write has to land at the current end of file rather than at a
    /// remembered offset. `O_NOFOLLOW` refuses a symbolic link in place of
    /// the day's file, so `fchmod` on the opened descriptor cannot change
    /// another file's permissions.
    private func openFile(for date: Date) throws {
        guard let directory = fileDirectory else { return }
        let target = directory.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: date))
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
        openedDateString = PersistentDiagnosticLog.dateString(for: date)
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
