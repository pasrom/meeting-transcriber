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

    // MARK: - export of a split day

    private struct SplitDay {
        let store: DiagnosticLogStore
        let directory: URL
        let file: URL
    }

    /// A day whose files take one line each, after `lines` were logged.
    private func splitDay(_ lines: [String]) throws -> SplitDay {
        let store = DiagnosticLogStore(partSizeLimit: 1)
        let directory = try makeTempDirectory(prefix: "diag-export")
        try store.startWriting(to: directory)
        for line in lines { record(line, at: now, in: store) }
        store.flush()
        let file = directory.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: now))
        let earlier = PersistentDiagnosticLog.earlierPart(of: file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: earlier.path), "precondition: the day was split")
        return SplitDay(store: store, directory: directory, file: file)
    }

    private func export(_ day: SplitDay) throws -> String {
        let out = makeTempFile(suffix: ".log")
        _ = try DiagnosticExporter.export(
            to: out, info: info, windowSeconds: 1800, logDirectory: day.directory,
            fallback: .memory(of: day.store), now: now,
        )
        return try String(contentsOf: out, encoding: .utf8)
    }

    private func occurrences(of text: String, in written: String) -> Int {
        written.components(separatedBy: text).count - 1
    }

    /// A day that outgrew the size limit is in two files, and the export needs both.
    func test_export_splitDay_readsTheEarlierPartFirst() throws {
        let day = try splitDay(["before the split", "after the split"])
        defer { day.store.stopWriting() }

        let written = try export(day)

        let before = try XCTUnwrap(written.range(of: "before the split"), written)
        let after = try XCTUnwrap(written.range(of: "after the split"), written)
        XCTAssertLessThan(before.lowerBound, after.lowerBound)
        XCTAssertFalse(written.contains("running app's memory"), written)
    }

    /// One part is there, the other is not to be had: its lines come from
    /// memory, and those of the readable part are not listed again.
    func test_export_splitDay_oneFileUnavailable_listsEachLineOnce() throws {
        for isGone in [false, true] {
            let day = try splitDay(["before the split", "after the split"])
            defer { day.store.stopWriting() }
            if isGone {
                try FileManager.default.moveItem(at: day.file, to: day.directory.appendingPathComponent("moved"))
            } else {
                try makeUnreadable(day.file)
            }

            let written = try export(day)

            XCTAssertEqual(occurrences(of: "before the split", in: written), 1, written)
            XCTAssertEqual(occurrences(of: "after the split", in: written), 1, written)
        }
    }

    /// The full file was set aside, but a new one cannot be opened, so the
    /// earlier part goes on taking the lines. A folder in the new file's place
    /// makes the open fail, with the rename done here as another copy would.
    func test_export_splitDay_newFileNotOpened_listsEachLineOnce() throws {
        let store = DiagnosticLogStore(partSizeLimit: 1)
        let directory = try makeTempDirectory(prefix: "diag-export")
        try store.startWriting(to: directory)
        defer { store.stopWriting() }
        let file = directory.appendingPathComponent(PersistentDiagnosticLog.logFileName(for: now))
        let earlier = PersistentDiagnosticLog.earlierPart(of: file)
        let day = SplitDay(store: store, directory: directory, file: file)
        var logged: [String] = []
        func log(_ line: String) {
            record(line, at: now, in: store)
            store.flush()
            logged.append(line)
        }

        log("first line")
        try FileManager.default.moveItem(at: file, to: earlier)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        log("second line")
        log("third line")
        XCTAssertTrue(try String(contentsOf: earlier, encoding: .utf8).contains("third line"), "precondition")
        var written = try export(day)
        for line in logged {
            XCTAssertEqual(occurrences(of: line, in: written), 1, written)
        }

        try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent("moved"))
        log("fourth line")
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("fourth line"), "precondition")
        written = try export(day)
        for line in logged {
            XCTAssertEqual(occurrences(of: line, in: written), 1, written)
        }
    }

    /// The lines of a part that was replaced are gone from disk, but memory may
    /// still have them.
    func test_export_daySplitTwice_takesTheRemovedLinesFromMemory() throws {
        let day = try splitDay(["first line", "second line", "third line"])
        defer { day.store.stopWriting() }

        let written = try export(day)

        for text in ["first line", "second line", "third line"] {
            XCTAssertEqual(occurrences(of: text, in: written), 1, written)
        }
    }
}
