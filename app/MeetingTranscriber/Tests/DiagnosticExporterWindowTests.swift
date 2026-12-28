@testable import Core
@testable import MeetingTranscriber
import os
import XCTest

/// Where the lines of the export's window come from: the files of its days, or the memory of the running app.
/// What the export says about a source that has none is in `DiagnosticExporterTests`.
final class DiagnosticExporterWindowTests: XCTestCase {
    private let info = DiagnosticExporter.HeaderInfo(
        appVersion: "1.0", commit: "abc", macOSVersion: "14.5", settings: [:],
    )

    private let now = Date()

    private let noFallback = DiagnosticExporter.LogSource(name: "TestSource") { _ in .init(lines: []) }

    private func entry(_ text: String, at date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        return "\(fmt.string(from: date))  localhost MeetingTranscriber[1234]: \(text)\n"
    }

    // MARK: - export across midnight

    /// Five minutes after midnight UTC, when most of the window lies in the
    /// file of the day before.
    private func justAfterMidnight() throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-05-05T00:05:00Z"))
    }

    func test_export_justAfterMidnight_readsYesterdaysFileToo() throws {
        let midnight = try justAfterMidnight()
        let dir = try makeTempDirectory(prefix: "diag-export")
        try (entry("too old", at: midnight.addingTimeInterval(-7200))
            + entry("before midnight", at: midnight.addingTimeInterval(-600)))
            .write(to: dir.appendingPathComponent("diagnostics-2026-05-04.log"), atomically: true, encoding: .utf8)
        try entry("after midnight", at: midnight.addingTimeInterval(-60))
            .write(to: dir.appendingPathComponent("diagnostics-2026-05-05.log"), atomically: true, encoding: .utf8)
        let out = makeTempFile(suffix: ".log")

        let count = try DiagnosticExporter.export(
            to: out, info: info, windowSeconds: 1800, logDirectory: dir, fallback: noFallback, now: midnight,
        )

        let written = try String(contentsOf: out, encoding: .utf8)
        XCTAssertEqual(count, 2, written)
        XCTAssertFalse(written.contains("too old"), written)
        let before = try XCTUnwrap(written.range(of: "before midnight"), written)
        let after = try XCTUnwrap(written.range(of: "after midnight"), written)
        XCTAssertLessThan(before.lowerBound, after.lowerBound)
    }

    /// Entries from one day do not hide that the other day's file failed.
    func test_export_justAfterMidnight_unreadableYesterday_isNamedNextToTodaysEntries() throws {
        let midnight = try justAfterMidnight()
        let dir = try makeTempDirectory(prefix: "diag-export")
        let yesterday = dir.appendingPathComponent("diagnostics-2026-05-04.log")
        try entry("hidden", at: midnight.addingTimeInterval(-600))
            .write(to: yesterday, atomically: true, encoding: .utf8)
        try makeUnreadable(yesterday)
        try entry("after midnight", at: midnight.addingTimeInterval(-60))
            .write(to: dir.appendingPathComponent("diagnostics-2026-05-05.log"), atomically: true, encoding: .utf8)
        let out = makeTempFile(suffix: ".log")

        let count = try DiagnosticExporter.export(
            to: out, info: info, windowSeconds: 1800, logDirectory: dir,
            fallback: noFallback, now: midnight,
        )

        let written = try String(contentsOf: out, encoding: .utf8)
        XCTAssertEqual(count, 1, written)
        XCTAssertTrue(written.contains(
            "# Part of the diagnostic log could not be read (error domain NSCocoaErrorDomain, code 257).",
        ), written)
        XCTAssertTrue(written.contains("after midnight"), written)
    }

    // MARK: - export from memory

    private func record(_ message: String, at date: Date, in store: DiagnosticLogStore, level: String = "info") {
        store.record(level: level, subsystem: "com.meetingtranscriber", category: "t", message: message, date: date)
    }

    /// What Settings runs: no source named, no file in the folder. The lines
    /// this process logged are exported, in the shape the file has.
    func test_export_noFile_takesTheLinesTheAppHoldsInMemory() throws {
        let marker = "memory-\(UUID().uuidString)"
        record(marker, at: now, in: .shared)
        let dir = try makeTempDirectory(prefix: "diag-export")
        let out = makeTempFile(suffix: ".log")

        let count = try DiagnosticExporter.export(
            to: out, info: info, windowSeconds: 1800, logDirectory: dir, now: now,
        )

        let written = try String(contentsOf: out, encoding: .utf8)
        XCTAssertGreaterThanOrEqual(count, 1)
        XCTAssertTrue(written.contains(
            "# There is no diagnostic log file for that window; "
                + "the entries below are from the running app's memory.",
        ), written)
        let line = try XCTUnwrap(written.split(separator: "\n").first { $0.contains(marker) }, written)
        XCTAssertNotNil(DiagnosticExporter.parseLineDate(line), String(line))
    }

    /// The file still has lines of an earlier run, but the writer of this one
    /// could not start: without the lines in memory the export would look
    /// complete and miss the run it was made from.
    func test_export_writerNotRunning_addsTheMemoryLinesToTheFileEntries() throws {
        let store = DiagnosticLogStore()
        record("this run", at: now, in: store)
        record("this run, detail", at: now, in: store, level: "debug")
        let dir = try makeTempDirectory(prefix: "diag-export")
        try entry("earlier run", at: now.addingTimeInterval(-600)).write(
            to: dir.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: now)),
            atomically: true, encoding: .utf8,
        )
        let out = makeTempFile(suffix: ".log")

        let count = try DiagnosticExporter.export(
            to: out, info: info, windowSeconds: 1800, logDirectory: dir, fallback: .memory(of: store), now: now,
        )

        let written = try String(contentsOf: out, encoding: .utf8)
        XCTAssertEqual(count, 2, written)
        let earlier = try XCTUnwrap(written.range(of: "earlier run"), written)
        let notice = try XCTUnwrap(written.range(
            of: "# The diagnostic log file does not have the entries below, "
                + "which can lie between those above in time; they are from the running app's memory.\n",
        ), written)
        let current = try XCTUnwrap(written.range(of: "this run"), written)
        XCTAssertLessThan(earlier.lowerBound, notice.lowerBound)
        XCTAssertLessThan(notice.lowerBound, current.lowerBound)
        // The file never holds debug lines, so its stand-in does not either.
        XCTAssertFalse(written.contains("this run, detail"), written)
    }

    /// While the writer runs, every line in memory is in the file as well.
    func test_export_writerRunning_writesEachLineOnce() throws {
        let store = DiagnosticLogStore()
        let dir = try makeTempDirectory(prefix: "diag-export")
        try store.startWriting(to: dir)
        defer { store.stopWriting() }
        record("only once", at: now, in: store)
        store.flush()
        let out = makeTempFile(suffix: ".log")

        let count = try DiagnosticExporter.export(
            to: out, info: info, windowSeconds: 1800, logDirectory: dir, fallback: .memory(of: store), now: now,
        )

        let written = try String(contentsOf: out, encoding: .utf8)
        XCTAssertEqual(count, 1, written)
    }

    /// A store whose disk is full while `full` is set.
    private func store(full: OSAllocatedUnfairLock<Bool>) -> DiagnosticLogStore {
        let append: @Sendable (FileHandle, Data) throws -> Void = { handle, data in
            guard !full.withLock({ $0 }) else { throw POSIXError(.ENOSPC) }
            try handle.write(contentsOf: data)
        }
        return DiagnosticLogStore(append: append)
    }

    /// The writer runs, but the disk is full: what the file misses comes from
    /// memory, and what it has is not listed again.
    func test_export_failedWrites_addsOnlyTheLinesTheFileMisses() throws {
        let full = OSAllocatedUnfairLock(initialState: false)
        let store = store(full: full)
        let dir = try makeTempDirectory(prefix: "diag-export")
        try store.startWriting(to: dir)
        defer { store.stopWriting() }
        record("before the failure", at: now, in: store)
        store.flush()
        full.withLock { $0 = true }
        record("during the failure", at: now, in: store)
        store.flush()
        full.withLock { $0 = false }
        record("after the failure", at: now, in: store)
        let out = makeTempFile(suffix: ".log")

        let count = try DiagnosticExporter.export(
            to: out, info: info, windowSeconds: 1800, logDirectory: dir, fallback: .memory(of: store), now: now,
        )

        let written = try String(contentsOf: out, encoding: .utf8)
        XCTAssertEqual(count, 3, written)
        for text in ["before the failure", "during the failure", "after the failure"] {
            XCTAssertEqual(written.components(separatedBy: text).count, 2, written)
        }
        XCTAssertTrue(written.contains("they are from the running app's memory.\n"), written)
        XCTAssertFalse(written.contains("no longer in memory"), written)
    }

    /// Today's file cannot be opened, so its lines go on into yesterday's. An
    /// export that reads yesterday's file must not list them twice.
    func test_export_newDaysFileNotOpened_listsEachLineOnce() throws {
        let midnight = try justAfterMidnight()
        let store = DiagnosticLogStore { midnight.addingTimeInterval(-600) }
        let dir = try makeTempDirectory(prefix: "diag-export")
        try store.startWriting(to: dir)
        defer { store.stopWriting() }
        record("before midnight", at: midnight.addingTimeInterval(-600), in: store)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("diagnostics-2026-05-05.log"), withIntermediateDirectories: true,
        )
        record("after midnight", at: midnight.addingTimeInterval(-60), in: store)
        let out = makeTempFile(suffix: ".log")

        let count = try DiagnosticExporter.export(
            to: out, info: info, windowSeconds: 1800, logDirectory: dir, fallback: .memory(of: store), now: midnight,
        )

        let written = try String(contentsOf: out, encoding: .utf8)
        XCTAssertEqual(count, 2, written)
    }

    /// Memory is bounded. When it is the only source and has already dropped
    /// lines of the window, the export must not pass for a complete one.
    func test_export_linesDroppedFromMemory_areMentionedFirst() throws {
        let store = DiagnosticLogStore()
        for index in 0 ..< 2 * DiagnosticLogStore.memoryCapacity {
            record("line \(index)", at: now, in: store)
        }
        let dir = try makeTempDirectory(prefix: "diag-export")
        let out = makeTempFile(suffix: ".log")

        let count = try DiagnosticExporter.export(
            to: out, info: info, windowSeconds: 1800, logDirectory: dir,
            fallback: .memory(of: store), now: now,
        )

        let written = try String(contentsOf: out, encoding: .utf8)
        XCTAssertEqual(count, DiagnosticLogStore.memoryCapacity)
        XCTAssertTrue(written.contains(
            "# ---\n# Some older lines of that window may not have been written to the file and are no longer in memory.\n",
        ), String(written.prefix(600)))
    }
}
