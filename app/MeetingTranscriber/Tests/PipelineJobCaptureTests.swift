@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// `PipelineJob.capture`: set for a recording this app ended, and kept by the
/// snapshot to the last digit, since a hook is told the same times after a
/// relaunch.
@MainActor
final class PipelineJobCaptureTests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_777_000_000.112)
    private static let stop = Date(timeIntervalSince1970: 1_777_000_060.871)

    func testARecordingHandsItsCaptureWindowToTheJob() async throws {
        let queue = try makeIsolatedQueue()
        let (loop, recorder) = makeTestWatchLoop(pipelineQueue: queue)
        recorder.mixPath = try makeTempDirectory(prefix: "job_capture").appendingPathComponent("mix.wav")
        recorder.recordingStartDate = Self.start
        recorder.recordingStopDate = Self.stop

        try await loop.startManualRecording(pid: 42, appName: "Microsoft Teams", title: "Standup")
        await loop.stopManualRecording()

        XCTAssertEqual(queue.jobs.first?.capture, CaptureWindow(startedAt: Self.start, endedAt: Self.stop))
    }

    func testTheSnapshotKeepsTheWindowAndReadsOlderJobsWithoutOne() throws {
        let dir = try makeTempDirectory(prefix: "job_capture")
        let window = CaptureWindow(startedAt: Self.start, endedAt: Self.stop)
        let recorded = PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0, capture: window,
        )
        let older = PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
            meetingStartTime: Self.start,
        )
        try PipelineSnapshot.save([recorded, older], to: dir)

        let file = dir.appendingPathComponent(PipelineSnapshot.snapshotFilename)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        XCTAssertNil(saved.last?["capture"], "test premise: the key is missing, as in a snapshot of an older version")

        let restored = try XCTUnwrap(PipelineSnapshot.load(from: dir))
        XCTAssertEqual(restored.map(\.capture), [window, nil])
    }
}
