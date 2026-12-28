@testable import Core
@testable import MeetingTranscriber
import XCTest

/// Where the lines of the export's window come from: the files of all its days.
/// What the export says about a source that has none is in `DiagnosticExporterTests`.
final class DiagnosticExporterWindowTests: XCTestCase {
    private let info = DiagnosticExporter.HeaderInfo(
        appVersion: "1.0", commit: "abc", macOSVersion: "14.5", settings: [:],
    )

    private let noFallback = DiagnosticExporter.LogSource(name: "TestSource") { _ in [] }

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
}
