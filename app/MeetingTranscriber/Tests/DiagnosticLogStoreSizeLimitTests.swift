@testable import Core
@testable import MeetingTranscriber
import XCTest

/// What happens to a day's diagnostic log file that reaches its size limit.
final class DiagnosticLogStoreSizeLimitTests: XCTestCase {
    /// A store whose clock stands at noon UTC on 2026-05-04 and whose file is
    /// full after `limit` bytes.
    private func limitedStore(_ limit: Int) throws -> DiagnosticLogStore {
        let noon = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-05-04T12:00:00Z"))
        return DiagnosticLogStore(now: { noon }, partSizeLimit: limit)
    }

    private func log(_ message: String, in store: DiagnosticLogStore) {
        store.record(level: "info", subsystem: AppPaths.logSubsystem, category: "t", message: message)
        store.flush()
    }

    private func contents(_ name: String, in directory: URL) throws -> String {
        try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
    }

    private static let dayFile = "diagnostics-2026-05-04.log"
    private static let earlierFile = "diagnostics-2026-05-04-earlier.log"

    /// The first full file costs no line: it is set aside, and the file that
    /// goes on says where the earlier lines are.
    func testAFullDailyFileIsSetAsideAndWritingGoesOn() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreFull")
        let store = try limitedStore(1)
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        log("first", in: store)
        log("second", in: store)

        let earlier = try contents(Self.earlierFile, in: tmp)
        let current = try contents(Self.dayFile, in: tmp)
        XCTAssertTrue(earlier.contains(": first\n"), earlier)
        XCTAssertTrue(current.contains(": second\n"), current)
        XCTAssertTrue(
            current.contains("daily_log_file_full earlier_lines=\(Self.earlierFile) removed=false\n"), current,
        )
    }

    /// From the second full file on, the oldest lines go. The newest stay, and
    /// the file says that lines are missing.
    func testASecondFullFileDropsTheOldestLinesAndSaysSo() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreFullTwice")
        let store = try limitedStore(1)
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        log("first", in: store)
        log("second", in: store)
        log("third", in: store)

        let earlier = try contents(Self.earlierFile, in: tmp)
        let current = try contents(Self.dayFile, in: tmp)
        XCTAssertFalse((earlier + current).contains(": first\n"))
        XCTAssertTrue(earlier.contains(": second\n"), earlier)
        XCTAssertTrue(current.contains(": third\n"), current)
        let notice = try XCTUnwrap(current.split(separator: "\n").first)
        XCTAssertTrue(notice.hasSuffix("daily_log_file_full earlier_lines=\(Self.earlierFile) removed=true"), current)
        // Dated like any line, so an export keeps it when it is in the window.
        XCTAssertNotNil(DiagnosticExporter.parseLineDate(notice))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path).count, 2)
    }

    /// Two copies of the app share the file. The second one finds it already
    /// set aside; doing so again would throw the first one's half away.
    func testASecondWriterFollowsToTheNewFileInsteadOfSettingItAsideAgain() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreFullShared")
        let roomy = String(repeating: "x", count: 400)
        let one = try limitedStore(400)
        let two = try limitedStore(400)
        try one.startWriting(to: tmp)
        defer { one.stopWriting() }
        try two.startWriting(to: tmp)
        defer { two.stopWriting() }

        log("full \(roomy)", in: one)
        log("one goes on", in: one)
        log("two goes on", in: two)

        let earlier = try contents(Self.earlierFile, in: tmp)
        let current = try contents(Self.dayFile, in: tmp)
        XCTAssertTrue(earlier.contains(roomy), earlier)
        XCTAssertTrue(current.contains(": one goes on\n"), current)
        XCTAssertTrue(current.contains(": two goes on\n"), current)
    }

    /// When the full file cannot be set aside, going over the limit is the
    /// lesser harm: the newest lines are the ones a report needs.
    func testAFullFileThatCannotBeSetAsideKeepsTakingLines() throws {
        let tmp = try makeTempDirectory(prefix: "DiagnosticLogStoreFullBlocked")
        try FileManager.default.createDirectory(
            at: tmp.appendingPathComponent(Self.earlierFile), withIntermediateDirectories: true,
        )
        let store = try limitedStore(1)
        try store.startWriting(to: tmp)
        defer { store.stopWriting() }

        log("first", in: store)
        log("second", in: store)

        let current = try contents(Self.dayFile, in: tmp)
        XCTAssertTrue(current.contains(": first\n"), current)
        XCTAssertTrue(current.contains(": second\n"), current)
    }
}
