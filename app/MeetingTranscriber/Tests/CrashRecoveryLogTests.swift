@testable import Audio
import Core
@testable import MeetingTranscriber
import XCTest

/// What the log says about a crashed recording that could not be put together:
/// the reason, and neither the name of the recording nor its folder.
final class CrashRecoveryLogTests: XCTestCase {
    func testTheReasonIsReadableAndNamesNoFile() throws {
        let dir = try makeTempDirectory(prefix: "crash_recovery_log")
        let stem = "20260311_190000"
        let temp = dir.appendingPathComponent(stem + "_app16k_raw.tmp")
        try [Float](repeating: 0.3, count: 16000).withUnsafeBytes { try Data($0).write(to: temp) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: temp.path)
        // Read-only, so the tracks cannot be written.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        }
        let since = Date()

        XCTAssertEqual(DualSourceRecorder.recoverCrashedRecordings(in: dir), 0)

        let start = "Could not recover crashed recording <private>: "
        let line = try XCTUnwrap(
            DiagnosticLogStore.shared.snapshot(since: since).map(\.message).last { $0.hasPrefix(start) },
        )
        XCTAssertNotEqual(line, start + "<private>")
        XCTAssertFalse(line.contains(stem), line)
        XCTAssertFalse(line.contains(dir.lastPathComponent), line)
    }
}
