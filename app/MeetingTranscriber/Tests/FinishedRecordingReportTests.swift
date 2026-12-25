@testable import Audio
@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// When a watch loop reports a recording as finished: once it is safe, with the
/// way it really took, and never for one that was lost.
@MainActor
final class FinishedRecordingReportTests: XCTestCase {
    private var reports: [FinishedRecording] = []

    /// A loop whose recorder has a mix, a microphone track and no app track.
    private func makeLoop(
        queue: PipelineQueue?, recordOnlyOutput: URL? = nil, detector: any MeetingDetecting = makeSilentDetector(),
    ) throws -> (WatchLoop, MockRecorder) {
        let staging = try makeTempDirectory(prefix: "finished_recording")
        let (loop, recorder) = makeTestWatchLoop(
            detector: detector, pipelineQueue: queue, recordOnly: { recordOnlyOutput != nil },
            recordOnlyOutputDir: { recordOnlyOutput ?? staging },
        )
        let mix = staging.appendingPathComponent("20260115_110003_mix.wav")
        let mic = staging.appendingPathComponent("20260115_110003_mic.wav")
        for file in [mix, mic] {
            try Data("audio".utf8).write(to: file)
        }
        recorder.mixPath = mix
        recorder.appPath = nil
        recorder.micPath = mic
        loop.onRecordingFinished = { [weak self] in self?.reports.append($0) }
        return (loop, recorder)
    }

    private func record(_ loop: WatchLoop) async throws {
        try await loop.startManualRecording(pid: 42, appName: "Microsoft Teams", title: "Standup")
        await loop.stopManualRecording()
    }

    func testAQueuedRecordingIsReportedWithItsJob() async throws {
        let queue = try PipelineQueue(logDir: makeTempDirectory(prefix: "finished_recording"))
        let (loop, _) = try makeLoop(queue: queue)
        var queuedAtReport: [UUID] = []
        loop.onRecordingFinished = { [weak self] report in
            queuedAtReport = queue.jobs.map(\.id)
            self?.reports.append(report)
        }

        try await record(loop)

        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(queuedAtReport, [job.id], "reported before the job was in the queue")
        XCTAssertEqual(reports, try [FinishedRecording(
            title: MeetingTitle(text: "Standup", origin: XCTUnwrap(job.titleOrigin)), appName: "Microsoft Teams",
            capture: XCTUnwrap(job.capture), outcome: .queued(jobID: job.id),
        )])
    }

    /// The other caller of the stop: a meeting the detector found.
    func testADetectedMeetingIsReported() async throws {
        let queue = try PipelineQueue(logDir: makeTempDirectory(prefix: "finished_recording"))
        let (loop, _) = try makeLoop(queue: queue, detector: FixedMeetingDetector())
        loop.start()
        await waitFor(loop.state == .recording, timeout: .seconds(3))

        await loop.finishForQuit()

        XCTAssertEqual(reports.map(\.outcome), queue.jobs.map { .queued(jobID: $0.id) })
        XCTAssertEqual(reports.count, 1)
    }

    func testARecordOnlyRecordingIsReportedWithTheFilesItLeft() async throws {
        let queue = try PipelineQueue(logDir: makeTempDirectory(prefix: "finished_recording"))
        let output = try makeTempDirectory(prefix: "finished_recording_output").withoutLinks
        let (loop, _) = try makeLoop(queue: queue, recordOnlyOutput: output)

        try await record(loop)

        XCTAssertEqual(reports.map(\.outcome), [.recordOnly(RecordOnlyOutput(
            mix: output.appendingPathComponent("20260115_110003_mix.wav"), app: nil,
            mic: output.appendingPathComponent("20260115_110003_mic.wav"),
            sidecar: output.appendingPathComponent("20260115_110003_meta.json"),
        ))])
        XCTAssertEqual(queue.jobs.count, 0)
    }

    func testARecordOnlyWriteThatFailedIsNotReported() async throws {
        let (loop, _) = try makeLoop(queue: nil, recordOnlyOutput: URL(fileURLWithPath: "/dev/null/cannot-write"))
        try await record(loop)
        XCTAssertNotNil(loop.lastError, "test premise")
        XCTAssertEqual(reports, [])
    }

    func testAStopThatFailedIsNotReported() async throws {
        let queue = try PipelineQueue(logDir: makeTempDirectory(prefix: "finished_recording"))
        let (loop, recorder) = try makeLoop(queue: queue)
        // Without a mix the double's stop throws `noAudioData`.
        recorder.mixPath = nil
        try await record(loop)
        XCTAssertTrue(recorder.stopCalled, "test premise")
        XCTAssertEqual(reports, [])
    }

    func testARecordingWithoutAQueueIsNotReported() async throws {
        let (loop, recorder) = try makeLoop(queue: nil)
        try await record(loop)
        XCTAssertTrue(recorder.stopCalled, "test premise")
        XCTAssertEqual(reports, [])
    }
}
