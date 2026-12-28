@testable import Core
@testable import MeetingTranscriber
import os.log
import XCTest

final class PersistentDiagnosticLogTests: XCTestCase {
    // MARK: - Static helpers

    func test_logFileName_isYYYYMMDD() {
        let date = ISO8601DateFormatter().date(from: "2026-05-04T12:00:00Z") ?? Date()
        XCTAssertEqual(
            PersistentDiagnosticLog.logFileName(for: date),
            "diagnostics-2026-05-04.log",
        )
    }

    func test_isExpired_olderThan30Days_returnsTrue() {
        let cutoff = Date().addingTimeInterval(-31 * 86400)
        XCTAssertTrue(PersistentDiagnosticLog.isExpired(modifiedAt: cutoff, retentionDays: 30))
    }

    func test_isExpired_youngerThan30Days_returnsFalse() {
        let recent = Date().addingTimeInterval(-15 * 86400)
        XCTAssertFalse(PersistentDiagnosticLog.isExpired(modifiedAt: recent, retentionDays: 30))
    }

    func test_isExpired_atBoundary_returnsTrue() {
        let edge = Date().addingTimeInterval(-30 * 86400 - 1)
        XCTAssertTrue(PersistentDiagnosticLog.isExpired(modifiedAt: edge, retentionDays: 30))
    }

    func test_logFileNames_coverEveryUTCDayOfTheWindowInOrder() throws {
        let end = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-05-05T00:05:00Z"))
        func names(_ seconds: TimeInterval) -> [String] {
            PersistentDiagnosticLog.logFileNames(from: end.addingTimeInterval(-seconds), through: end)
        }
        func both(_ day: String) -> [String] {
            ["diagnostics-\(day)-earlier.log", "diagnostics-\(day).log"]
        }
        XCTAssertEqual(names(60), both("2026-05-05"))
        XCTAssertEqual(names(1800), both("2026-05-04") + both("2026-05-05"))
        XCTAssertEqual(names(86400 + 1800), both("2026-05-03") + both("2026-05-04") + both("2026-05-05"))
    }

    func test_isOurLogFile_matchesExpectedPattern() {
        XCTAssertTrue(PersistentDiagnosticLog.isOurLogFile("diagnostics-2026-05-04.log"))
        XCTAssertTrue(PersistentDiagnosticLog.isOurLogFile("diagnostics-2026-12-31.log"))
        XCTAssertTrue(PersistentDiagnosticLog.isOurLogFile("diagnostics-2026-12-31-earlier.log"))
    }

    func test_isOurLogFile_rejectsForeignNames() {
        XCTAssertFalse(PersistentDiagnosticLog.isOurLogFile("readme.md"))
        XCTAssertFalse(PersistentDiagnosticLog.isOurLogFile("diagnostics-bad.log"))
        XCTAssertFalse(PersistentDiagnosticLog.isOurLogFile("diagnostics-26-05-04.log"))
        XCTAssertFalse(PersistentDiagnosticLog.isOurLogFile("diagnostics-2026-05-04.txt"))
        XCTAssertFalse(PersistentDiagnosticLog.isOurLogFile(""))
    }

    // MARK: - cleanup

    func test_cleanup_removesExpiredFiles_keepsRecentOnes_doesNotTouchOthers() throws {
        let tmp = try makeTempDirectory(prefix: "PersistentDiagnosticLogTests")

        let expiredFile = tmp.appendingPathComponent("diagnostics-2026-04-01.log")
        let recentFile = tmp.appendingPathComponent("diagnostics-2026-05-01.log")
        let foreign = tmp.appendingPathComponent("readme.md")

        try "old".write(to: expiredFile, atomically: true, encoding: .utf8)
        try "new".write(to: recentFile, atomically: true, encoding: .utf8)
        try "huh".write(to: foreign, atomically: true, encoding: .utf8)

        let oldDate = Date().addingTimeInterval(-31 * 86400)
        try FileManager.default.setAttributes(
            [.modificationDate: oldDate], ofItemAtPath: expiredFile.path,
        )
        // Backdate foreign file too — cleanup must still leave it alone.
        try FileManager.default.setAttributes(
            [.modificationDate: oldDate], ofItemAtPath: foreign.path,
        )

        PersistentDiagnosticLog.cleanup(in: tmp, retentionDays: 30)

        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentFile.path))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: foreign.path),
            "Cleanup must not touch non-matching files even when expired",
        )
    }

    func test_cleanup_emptyDirectory_doesNotCrash() throws {
        let tmp = try makeTempDirectory(prefix: "PersistentDiagnosticLogTests-empty")
        PersistentDiagnosticLog.cleanup(in: tmp, retentionDays: 30)
    }

    func test_cleanup_missingDirectory_doesNotCrash() {
        let bogus = FileManager.default.temporaryDirectory
            .appendingPathComponent("PersistentDiagnosticLogTests-missing-\(UUID().uuidString)")
        PersistentDiagnosticLog.cleanup(in: bogus, retentionDays: 30)
    }

    // MARK: - Orphan reaper (pure matching)

    // The reaper machinery (`parseProcessTable`, `reapOrphans`, …) is `#if
    // !APPSTORE` in the source — `Process`/`ps` are forbidden under sandbox —
    // so these tests are guarded too. `orphanPids` happens to be unguarded, but
    // keeping all reaper tests together under one guard avoids a split that
    // would re-break the appstore build the next time a test moves.
    #if !APPSTORE
        /// A `log stream` we spawned (our predicate marker), re-parented to PID 1,
        /// is reaped.
        func test_orphanPids_matchesOurReparentedStreamer() {
            let cmd = "/usr/bin/log stream --predicate subsystem CONTAINS 'com.meetingtranscriber' --style syslog --info"
            let table: [(pid: Int32, ppid: Int32, command: String)] = [
                (pid: 4242, ppid: 1, command: cmd),
            ]
            XCTAssertEqual(PersistentDiagnosticLog.orphanPids(processTable: table, ownPid: 99), [4242])
        }

        /// A streamer still owned by a *running* sibling instance (ppid != 1) is a
        /// live child, not an orphan — leave it alone.
        func test_orphanPids_skipsLiveChildOfRunningParent() {
            let cmd = "/usr/bin/log stream --predicate subsystem CONTAINS 'com.meetingtranscriber' --style syslog --info"
            let table: [(pid: Int32, ppid: Int32, command: String)] = [
                (pid: 4242, ppid: 777, command: cmd), // parent alive
            ]
            XCTAssertEqual(PersistentDiagnosticLog.orphanPids(processTable: table, ownPid: 99), [])
        }

        /// An unrelated `log stream` the user started for a different subsystem must
        /// never be reaped — matching keys on OUR predicate marker.
        func test_orphanPids_skipsUnrelatedLogStream() {
            let table: [(pid: Int32, ppid: Int32, command: String)] = [
                (pid: 4242, ppid: 1, command: "/usr/bin/log stream --predicate subsystem CONTAINS 'com.apple.network' --style syslog"),
            ]
            XCTAssertEqual(PersistentDiagnosticLog.orphanPids(processTable: table, ownPid: 99), [])
        }

        /// A non-`log` process whose argv happens to mention our predicate (e.g. a
        /// grep over logs) is not our streamer — the `/usr/bin/log` executable match
        /// excludes it.
        func test_orphanPids_skipsNonLogProcessMentioningPredicate() {
            let table: [(pid: Int32, ppid: Int32, command: String)] = [
                (pid: 4242, ppid: 1, command: "grep subsystem CONTAINS 'com.meetingtranscriber' somefile"),
            ]
            XCTAssertEqual(PersistentDiagnosticLog.orphanPids(processTable: table, ownPid: 99), [])
        }

        /// Never reap ourselves even if the row otherwise matches (defence-in-depth).
        func test_orphanPids_neverReapsOwnPid() {
            let cmd = "/usr/bin/log stream --predicate subsystem CONTAINS 'com.meetingtranscriber'"
            let table: [(pid: Int32, ppid: Int32, command: String)] = [
                (pid: 99, ppid: 1, command: cmd),
            ]
            XCTAssertEqual(PersistentDiagnosticLog.orphanPids(processTable: table, ownPid: 99), [])
        }

        /// Several rows at once: only the orphaned, predicate-matching `log` rows
        /// come back, preserving order.
        func test_orphanPids_returnsAllMatchingOrphans() {
            let ourCmd = "/usr/bin/log stream --predicate subsystem CONTAINS 'com.meetingtranscriber' --style syslog --info"
            let table: [(pid: Int32, ppid: Int32, command: String)] = [
                (pid: 10, ppid: 1, command: ourCmd), // orphan ✓
                (pid: 11, ppid: 1, command: "/usr/bin/log stream --predicate subsystem CONTAINS 'com.apple.foo'"), // unrelated ✗
                (pid: 12, ppid: 500, command: ourCmd), // live child ✗
                (pid: 13, ppid: 1, command: ourCmd), // orphan ✓
            ]
            XCTAssertEqual(PersistentDiagnosticLog.orphanPids(processTable: table, ownPid: 99), [10, 13])
        }

        // MARK: - Orphan reaper (process-table parsing)

        /// Parses the `ps -axo pid=,ppid=,command=` shape, keeping spaces inside the
        /// command field intact.
        func test_parseProcessTable_parsesPidPpidAndSpacedCommand() {
            let text = """
              501     1 /usr/bin/log stream --predicate subsystem CONTAINS 'com.meetingtranscriber'
              777   501 /Applications/Foo.app/Contents/MacOS/Foo --flag value
            """
            let rows = PersistentDiagnosticLog.parseProcessTable(text)
            XCTAssertEqual(rows.count, 2)
            XCTAssertEqual(rows[0].pid, 501)
            XCTAssertEqual(rows[0].ppid, 1)
            XCTAssertEqual(rows[0].command, "/usr/bin/log stream --predicate subsystem CONTAINS 'com.meetingtranscriber'")
            XCTAssertEqual(rows[1].pid, 777)
            XCTAssertEqual(rows[1].ppid, 501)
            XCTAssertEqual(rows[1].command, "/Applications/Foo.app/Contents/MacOS/Foo --flag value")
        }

        /// Blank and malformed lines (missing a command field) are skipped, not
        /// treated as a process.
        func test_parseProcessTable_skipsBlankAndMalformedLines() {
            let text = "\n  501     1 /usr/bin/log stream\n\nnotanumber 1 cmd\n  601 2\n"
            let rows = PersistentDiagnosticLog.parseProcessTable(text)
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows[0].pid, 501)
            XCTAssertEqual(rows[0].command, "/usr/bin/log stream")
        }

        /// End-to-end of the pure pair: real `ps`-style text → parse → orphan filter.
        func test_parseThenOrphanPids_endToEnd() {
            let text = """
              900     1 /usr/bin/log stream --predicate subsystem CONTAINS 'com.meetingtranscriber' --style syslog --info
              901   900 /usr/bin/log stream --predicate subsystem CONTAINS 'com.meetingtranscriber'
            """
            let rows = PersistentDiagnosticLog.parseProcessTable(text)
            // 900 is the orphan (ppid 1); 901's parent (900) is alive → live child.
            XCTAssertEqual(PersistentDiagnosticLog.orphanPids(processTable: rows, ownPid: 99), [900])
        }
    #endif

    // MARK: - Streamer day-rotation

    private func makeStreamer(
        directory: URL, clock: @escaping () -> Date,
    ) throws -> (PersistentDiagnosticLog.Streamer, DiagnosticLogStore) {
        let store = DiagnosticLogStore(now: clock)
        let streamer = PersistentDiagnosticLog.Streamer(logDirectory: directory, store: store)
        try streamer.start()
        return (streamer, store)
    }

    func test_streamer_rotatesToNewFileWhenDayChanges() throws {
        let tmp = try makeTempDirectory(prefix: "StreamerRotation")

        var clock = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-05-04T23:59:50Z"),
        )
        let (streamer, store) = try makeStreamer(directory: tmp) { clock }
        defer { streamer.stop() }

        record(store, "before-midnight", at: clock)

        clock = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-05-05T00:00:10Z"),
        )
        record(store, "after-midnight", at: clock)

        let day1 = tmp.appendingPathComponent("diagnostics-2026-05-04.log")
        let day2 = tmp.appendingPathComponent("diagnostics-2026-05-05.log")
        let day1Text = try String(contentsOf: day1)
        let day2Text = try String(contentsOf: day2)

        XCTAssertTrue(day1Text.contains("before-midnight"), day1Text)
        XCTAssertFalse(day1Text.contains("after-midnight"), day1Text)
        XCTAssertTrue(day2Text.contains("after-midnight"), day2Text)
        XCTAssertFalse(day2Text.contains("before-midnight"), day2Text)
    }

    func test_streamer_keepsSameFileWhenDayUnchanged() throws {
        let tmp = try makeTempDirectory(prefix: "StreamerRotation")

        var clock = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-05-04T08:00:00Z"),
        )
        let (streamer, store) = try makeStreamer(directory: tmp) { clock }
        defer { streamer.stop() }

        record(store, "morning-line", at: clock)
        clock = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-05-04T20:00:00Z"),
        )
        record(store, "evening-line", at: clock)

        let day1 = tmp.appendingPathComponent("diagnostics-2026-05-04.log")
        let text = try String(contentsOf: day1)
        XCTAssertTrue(text.contains("morning-line"), text)
        XCTAssertTrue(text.contains("evening-line"), text)
        // No second file should appear.
        let entries = try FileManager.default.contentsOfDirectory(atPath: tmp.path)
        XCTAssertEqual(entries.sorted(), ["diagnostics-2026-05-04.log"])
    }

    /// Regression guard: rotation must open the new handle BEFORE closing
    /// the old one. If the old handle is closed eagerly and the new open
    /// fails, every subsequent `append` would write to a closed FD and
    /// silently drop entries.
    func test_streamer_keepsWritingToOldFileWhenRotationOpenFails() throws {
        let tmp = try makeTempDirectory(prefix: "StreamerRotation")
        // Restore writable perms BEFORE makeTempDirectory's removal teardown
        // runs. addTeardownBlock is LIFO, so this fires first.
        addTeardownBlock {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: tmp.path,
            )
        }

        var clock = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-05-04T23:59:50Z"),
        )
        let (streamer, store) = try makeStreamer(directory: tmp) { clock }
        defer { streamer.stop() }
        record(store, "before-rotate-fail", at: clock)

        // Make the directory read-only so creating tomorrow's file fails.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: tmp.path,
        )

        clock = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-05-05T00:00:10Z"),
        )
        record(store, "after-rotate-fail", at: clock)

        // Old file kept being writable — entry landed there, not dropped.
        let day1 = tmp.appendingPathComponent("diagnostics-2026-05-04.log")
        let text = try String(contentsOf: day1)
        XCTAssertTrue(text.contains("before-rotate-fail"), text)
        XCTAssertTrue(text.contains("after-rotate-fail"), text)
    }

    /// Starting the writer must not spawn `/usr/bin/log`. That command is
    /// what failed for a standard user with "Must be admin to run 'stream'".
    func test_streamer_startDoesNotSpawnLogStream() throws {
        let tmp = try makeTempDirectory(prefix: "StreamerNoLog")
        let store = DiagnosticLogStore()
        let streamer = PersistentDiagnosticLog.Streamer(logDirectory: tmp, store: store)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path), [])
        try streamer.start()
        defer { streamer.stop() }

        XCTAssertTrue(streamer.isRunning)
        let children = try processChildren(of: getpid())
        XCTAssertFalse(
            children.contains { $0.contains("/usr/bin/log") && $0.contains("stream") },
            "persistent diagnostics spawned log stream: \(children)",
        )
    }

    /// A line logged through `Logger` lands in today's file without any
    /// unified-log read. This is the path a standard user depends on.
    func test_streamer_writesAppLoggerLinesToTodaysFile() throws {
        let tmp = try makeTempDirectory(prefix: "StreamerAppLogger")
        let store = DiagnosticLogStore()
        let streamer = PersistentDiagnosticLog.Streamer(logDirectory: tmp, store: store)
        try streamer.start()
        defer { streamer.stop() }

        let marker = "diag-store-\(UUID().uuidString)"
        Logger(subsystem: AppPaths.logSubsystem, category: "PersistentDiagnosticLogTests", store: store)
            .error("\(marker, privacy: .public)")
        store.flush()

        let file = tmp.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: Date()))
        let text = try String(contentsOf: file)
        XCTAssertTrue(text.contains(marker), text)
        XCTAssertNotNil(DiagnosticExporter.parseLineDate(text.split(separator: "\n").first ?? ""))
    }

    /// `persistent_log_writer_stopped` has to be written while the file is
    /// still open, or a clean quit leaves no stop line in the daily log.
    func test_streamer_stopWritesTheStoppedLineToTheFile() throws {
        let tmp = try makeTempDirectory(prefix: "StreamerStoppedLine")
        DiagnosticLogStore.shared.stopWriting()
        let streamer = PersistentDiagnosticLog.Streamer(logDirectory: tmp, store: .shared)
        try streamer.start()
        streamer.stop()

        let file = tmp.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: Date()))
        let text = try String(contentsOf: file)
        XCTAssertTrue(text.contains("persistent_log_writer_stopped"), text)
        XCTAssertFalse(streamer.isRunning)
    }

    /// Records through the same `record(date:)` path the app uses, then
    /// drains the writer so the daily file holds the line.
    private func record(_ store: DiagnosticLogStore, _ message: String, at date: Date) {
        store.record(
            level: "info",
            subsystem: AppPaths.logSubsystem,
            category: "PersistentDiagnosticLogTests",
            message: message,
            date: date,
        )
        store.flush()
    }

    private func processChildren(of pid: Int32) throws -> [String] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-axo", "ppid=,command="]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        // Read before waiting: `ps` can fill the pipe and block if the parent
        // waits first.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let text = String(bytes: data, encoding: .utf8) ?? ""
        return text.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, Int32(parts[0]) == pid else { return nil }
            return String(parts[1])
        }
    }
}
