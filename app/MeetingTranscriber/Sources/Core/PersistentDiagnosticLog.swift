import Foundation
import os.log

private let logger = Logger(
    subsystem: AppPaths.logSubsystem, category: "PersistentDiagnosticLog",
)

/// Manages a rolling on-disk mirror of the app's log output for the
/// `com.meetingtranscriber*` subsystems. Files are written by
/// `DiagnosticLogStore` (see `Streamer`), one per day; a day that outgrows the
/// size limit is split into two.
/// `DiagnosticExporter` reads from these files when present, so users can
/// reproduce a bug, wait, and still export hours-old logs — beyond the
/// macOS unified-log retention window for `.info`-level entries.
///
/// The writer used to be a `log stream` subprocess. macOS 26 refuses that
/// command, and `OSLogStore`, to a standard (non-admin) user, so the store
/// now records lines in-process as they are logged.
package enum PersistentDiagnosticLog {
    /// `~/Library/Logs/MeetingTranscriber/` — Apple convention, picked up
    /// by Console.app's "Log Reports" tab and not auto-cleaned by macOS.
    package static var logDirectory: URL {
        let logs = AppPaths.logsDir
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        return logs
    }

    /// Default retention in days. Older files are deleted on app launch.
    static let defaultRetentionDays = 30

    /// Cached file-name formatter. UTC so the file boundary is stable
    /// regardless of where the user travels.
    private static let fileNameFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.timeZone = TimeZone(identifier: "UTC")
        return fmt
    }()

    /// File name for a given date, rotating daily.
    static func logFileName(for date: Date) -> String {
        logFileName(forDay: dateString(for: date))
    }

    /// File name for a day given as `dateString(for:)` spells it.
    static func logFileName(forDay day: String) -> String {
        "diagnostics-\(day).log"
    }

    /// Where the first part of a day goes when its file reaches the size limit.
    static func earlierPart(of file: URL) -> URL {
        let name = file.deletingPathExtension().lastPathComponent
        return file.deletingLastPathComponent().appendingPathComponent("\(name)-earlier.log")
    }

    /// Names of the files that can hold a line from between `start` and `end`,
    /// oldest first. A day has a second file only once it was split.
    static func logFileNames(from start: Date, through end: Date) -> [String] {
        // A UTC day always has 86400 seconds, so a step cannot skip one.
        let days = stride(from: start, to: end, by: 86400) + [end]
        return days.map(logFileName(for:)).reduce(into: []) { names, name in
            guard names.last != name else { return }
            names += [earlierPart(of: URL(fileURLWithPath: name)).lastPathComponent, name]
        }
    }

    /// UTC date stamp used to detect day boundaries — same formatter as filenames.
    static func dateString(for date: Date) -> String {
        fileNameFormatter.string(from: date)
    }

    /// True when the file's mtime is older than `retentionDays` ago.
    static func isExpired(modifiedAt date: Date, retentionDays: Int) -> Bool {
        let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86400)
        return date < cutoff
    }

    /// Filter for files we own — only delete things matching our naming pattern,
    /// never random files a user dropped in the directory.
    static func isOurLogFile(_ name: String) -> Bool {
        let pattern = #"^diagnostics-\d{4}-\d{2}-\d{2}(-earlier)?\.log$"#
        return name.range(of: pattern, options: .regularExpression) != nil
    }

    /// The `log stream` predicate that uniquely identified a streamer we spawned
    /// in earlier versions. Kept so the orphan reaper can still kill leftover
    /// `log stream` children from a previous install.
    static let streamPredicate = "subsystem CONTAINS 'com.meetingtranscriber'"

    /// Path of the `log` binary earlier versions spawned. Reused by the reaper.
    static let logExecutablePath = "/usr/bin/log"

    /// PURE: from a snapshot of the process table, pick the pids of orphaned
    /// `log stream` subprocesses WE spawned that survived a crash/SIGKILL and
    /// were re-parented to launchd (PID 1). Matching is deliberately narrow:
    ///
    /// - the command must invoke our exact `log` executable, AND
    /// - the command must carry our `streamPredicate` marker (so a user's own
    ///   unrelated `log stream` is never touched), AND
    /// - the parent must be PID 1 (re-parented orphan — a live streamer of a
    ///   *running* sibling instance still has that instance as its parent and
    ///   is left alone), AND
    /// - the pid is not our own (defence-in-depth; our process isn't `log`
    ///   anyway, but never reap self).
    ///
    /// `command` is the full argv string as `ps -axo command=` renders it.
    static func orphanPids(
        processTable: [(pid: Int32, ppid: Int32, command: String)],
        ownPid: Int32,
    ) -> [Int32] {
        processTable.compactMap { entry in
            guard entry.ppid == 1 else { return nil }
            guard entry.pid != ownPid else { return nil }
            guard entry.command.contains(logExecutablePath) else { return nil }
            guard entry.command.contains(streamPredicate) else { return nil }
            return entry.pid
        }
    }

    /// Convenience: open today's log file as the store target. Returns the
    /// running streamer so the caller can stop it on app shutdown.
    @discardableResult
    package static func startForToday(in directory: URL = logDirectory) throws -> Streamer {
        let streamer = Streamer(logDirectory: directory)
        try streamer.start()
        return streamer
    }

    #if !APPSTORE
        /// Effect shell for the orphan reaper. Snapshots the process table via
        /// `ps`, runs the pure `orphanPids` filter, and SIGTERMs each match.
        ///
        /// Why this exists: earlier versions spawned `log stream`, and a crash /
        /// SIGKILL of the app left that subprocess alive — `stop()`/`deinit`
        /// never ran — so launchd re-parented it to PID 1. Successive launches
        /// stacked those orphans. New launches no longer spawn `log stream`;
        /// the reaper stays so an upgrade still clears leftovers.
        ///
        /// SIGTERM is enough: `log stream` exits cleanly on it. Best-effort: a
        /// `ps` failure is logged and ignored.
        package static func reapOrphans() async {
            let victims = await orphanPids(processTable: snapshotProcessTable(), ownPid: getpid())
            for pid in victims {
                logger.info("reaping orphaned log stream pid=\(pid, privacy: .public)")
                kill(pid, SIGTERM)
            }
        }

        /// How long `ps` may run before the snapshot is given up. It normally
        /// takes well under a second.
        static let psTimeoutSeconds: TimeInterval = 10

        /// Run `ps -axo pid=,ppid=,command=` and parse it into the tuple shape
        /// `orphanPids` consumes. Returns an empty table if `ps` can't be run,
        /// fails, hits `timeout`, or its output was cut off — best-effort, so a
        /// `ps` failure simply reaps nothing. The `=` suffixes suppress the
        /// header row; the first two fields are numeric, the remainder (which
        /// can contain spaces) is the command. `clock` is what `timeout` is
        /// measured on; see `BoundedProcess.init`.
        static func snapshotProcessTable(
            executable: String = "/bin/ps",
            timeout: TimeInterval = psTimeoutSeconds,
            drainGrace: TimeInterval = ProcessOutput.defaultDrainGrace,
            clock: any Clock<Duration> = SuspendingClock(),
        ) async -> [(pid: Int32, ppid: Int32, command: String)] {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = ["-axo", "pid=,ppid=,command="]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            let stdout = ProcessOutput.chunks(of: pipe)
            var cut = false
            let run: (outcome: BoundedProcess.Outcome, output: Data)
            do {
                run = try await ProcessOutput.run(
                    BoundedProcess(proc, clock: clock),
                    timeout: timeout,
                    ending: [stdout.end],
                    drainGrace: drainGrace,
                    onCut: { _ in cut = true },
                    read: { await stdout.chunks.reduce(into: Data()) { $0.append($1) } },
                )
            } catch {
                logger.error("reap_orphans_ps_failed error=\(error.logText, privacy: .public)")
                return []
            }
            // A table stopped at the limit, or cut by a pipe held open after the
            // exit, may end in a truncated row, which must not be matched.
            guard run.outcome != .timedOut, !cut else {
                logger.error("reap_orphans_ps_failed outcome=\(String(describing: run.outcome), privacy: .public) cut=\(cut, privacy: .public)")
                return []
            }
            // A non-zero exit still leaves the rows ps printed whole, so they are
            // used, as before; ps can report an error for a single process.
            if run.outcome != .exited(0) {
                logger.warning("reap_orphans_ps_exit outcome=\(String(describing: run.outcome), privacy: .public)")
            }
            // Decoded row by row: a process with a non-UTF-8 argument loses only
            // its own row, which cannot be one of ours (our arguments are ASCII).
            let rows = run.output.split(separator: UInt8(ascii: "\n")).compactMap { String(bytes: $0, encoding: .utf8) }
            return parseProcessTable(rows.joined(separator: "\n"))
        }

        /// PURE: parse `ps -axo pid=,ppid=,command=` output into tuples. Each line
        /// is `<pid> <ppid> <command…>`; the command can contain spaces so only
        /// the first two whitespace-delimited fields are split off. Malformed or
        /// blank lines are skipped.
        static func parseProcessTable(_ text: String) -> [(pid: Int32, ppid: Int32, command: String)] {
            text.split(separator: "\n").compactMap { rawLine in
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { return nil }
                let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard parts.count == 3,
                      let pid = Int32(parts[0]),
                      let ppid = Int32(parts[1])
                else { return nil }
                return (pid: pid, ppid: ppid, command: String(parts[2]))
            }
        }
    #endif

    /// Delete diagnostic-log files older than `retentionDays`. Non-matching files
    /// (anything `isOurLogFile` refuses) are left alone. Safe to call
    /// multiple times; idempotent. Silently no-ops if the directory is missing.
    package static func cleanup(
        in directory: URL = logDirectory,
        retentionDays: Int = defaultRetentionDays,
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
        ) else {
            return
        }
        for url in entries {
            guard isOurLogFile(url.lastPathComponent) else { continue }
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  isExpired(modifiedAt: mtime, retentionDays: retentionDays)
            else { continue }
            try? fm.removeItem(at: url)
        }
    }

    /// Owns the diagnostic store's file writer. Lifetime is owned by
    /// `AppState`. `start()` opens today's file, `stop()` flushes and closes
    /// it. The file rotates when the store first sees a new UTC day.
    ///
    /// `@unchecked Sendable` because `AppState` holds it across isolation
    /// domains; start/stop are serialised by the store's lock.
    package final class Streamer: @unchecked Sendable {
        private let logDirectory: URL
        private let store: DiagnosticLogStore
        private var _isRunning = false
        private let lock = NSLock()

        /// Thread-safe view of the running flag.
        package var isRunning: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _isRunning
        }

        package init(
            logDirectory: URL = PersistentDiagnosticLog.logDirectory,
            store: DiagnosticLogStore = .shared,
        ) {
            self.logDirectory = logDirectory
            self.store = store
        }

        package func start() throws {
            lock.lock()
            defer { lock.unlock() }
            guard !_isRunning else { return }
            try store.startWriting(to: logDirectory)
            _isRunning = true
            logger.info("persistent_log_writer_started")
        }

        package func stop() {
            lock.lock()
            defer { lock.unlock() }
            guard _isRunning else { return }
            _isRunning = false
            // Logged while the writer is still open, so a clean quit leaves
            // this line in the daily file.
            logger.info("persistent_log_writer_stopped")
            store.stopWriting()
        }

        deinit {
            if _isRunning {
                store.stopWriting()
            }
        }
    }
}
