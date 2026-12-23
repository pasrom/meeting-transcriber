@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Both sidecars report the stop the recorder took when the capture ended, not
/// the time they are written, which is after the mix. Driven through a whole
/// recording, so the way from the recorder to the file is what is pinned.
@MainActor
final class RecordingStopTimeSidecarTests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_777_000_000.2)

    /// Record from `start` to `stop` with both tracks and return the
    /// sidecar the recording leaves behind, as the JSON a consumer reads.
    private func recordedSidecar(stop: Date, recordOnly: Bool) async throws -> [String: Any] {
        let dir = try makeTempDirectory(prefix: "stop_time_sidecar")
        let stem = "20260503_120000"
        let urls = [RecordingFileSuffix.mix, RecordingFileSuffix.app, RecordingFileSuffix.mic]
            .map { dir.appendingPathComponent(stem + $0) }
        for url in urls {
            try Data("RIFF".utf8).write(to: url)
        }
        let output = dir.appendingPathComponent("output", isDirectory: true)
        let (loop, recorder) = try makeTestWatchLoop(
            pipelineQueue: makeIsolatedQueue(), recordOnly: { recordOnly }, recordOnlyOutputDir: { output },
        )
        (recorder.mixPath, recorder.appPath, recorder.micPath) = (urls[0], urls[1], urls[2])
        recorder.recordingStartDate = Self.start
        recorder.recordingStopDate = stop

        try await loop.startManualRecording(pid: 42, appName: "Microsoft Teams", title: "Standup")
        await loop.stopManualRecording()

        let sidecar = recordOnly
            ? output.appendingPathComponent(stem + RecordingSidecar.filenameSuffix)
            : dir.appendingPathComponent(stem + RecordingSidecar.recordingFilenameSuffix)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
    }

    func testBothSidecarsReportTheRecordersStopDate() async throws {
        for recordOnly in [true, false] {
            let sidecar = try await recordedSidecar(stop: Self.start.addingTimeInterval(60), recordOnly: recordOnly)

            XCTAssertEqual(sidecar["startedAt"] as? String, "2026-04-24T03:06:40Z", "recordOnly: \(recordOnly)")
            XCTAssertEqual(sidecar["stoppedAt"] as? String, "2026-04-24T03:07:40Z", "recordOnly: \(recordOnly)")
        }
    }

    /// The sidecar holds whole seconds, so a recording that starts and stops
    /// within one second reports the same time twice. That is the truth at this
    /// resolution, and no second is added to hide it.
    func testARecordingWithinOneSecondReportsEqualTimes() async throws {
        for recordOnly in [true, false] {
            let sidecar = try await recordedSidecar(stop: Self.start.addingTimeInterval(0.7), recordOnly: recordOnly)

            XCTAssertEqual(sidecar["startedAt"] as? String, "2026-04-24T03:06:40Z", "recordOnly: \(recordOnly)")
            XCTAssertEqual(sidecar["stoppedAt"] as? String, "2026-04-24T03:06:40Z", "recordOnly: \(recordOnly)")
        }
    }
}
