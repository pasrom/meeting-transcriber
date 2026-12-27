@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// What the transcript lacks without showing it, said on the job: tracks that
/// were not read.
@MainActor
final class TranscriptionGapWarningTests: XCTestCase {
    private var tmpDir: URL! // swiftlint:disable:this implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "transcription_gaps")
    }

    override func tearDown() async throws {
        tmpDir = nil
        try await super.tearDown()
    }

    // MARK: - Audio tracks

    func testAnImportWithSeveralAudioTracksNamesTheirNumber() async throws {
        let movie = try await makeMultiTrackMovie(tones: [440, 880, 660], in: tmpDir)

        let job = try await processed(mix: movie)

        XCTAssertEqual(job.state, .done)
        XCTAssertEqual(job.warnings, ["Only the first of 3 audio tracks was transcribed"])
    }

    func testAnImportWithOneAudioTrackHasNoWarning() async throws {
        let job = try await processed(mix: createTestAudioFile(in: tmpDir))

        XCTAssertEqual(job.state, .done)
        XCTAssertEqual(job.warnings, [])
    }

    // MARK: - Helpers

    private func makeEngine() -> MockEngine {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 0.4, text: "Hello there")]
        return engine
    }

    private func makeQueue(engine: any TranscribingEngine) -> PipelineQueue {
        PipelineQueue(
            engine: engine,
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: tmpDir.appendingPathComponent("out"),
            logDir: tmpDir,
        )
    }

    private func makeJob(mix: URL?, app: URL? = nil, mic: URL? = nil) -> PipelineJob {
        PipelineJob(meetingTitle: "Gap", appName: "File", mixPath: mix, appPath: app, micPath: mic, micDelay: 0)
    }

    /// The job after its run.
    private func processed(
        mix: URL?, app: URL? = nil, mic: URL? = nil, engine: (any TranscribingEngine)? = nil,
    ) async throws -> PipelineJob {
        let queue = makeQueue(engine: engine ?? makeEngine())
        let job = makeJob(mix: mix, app: app, mic: mic)
        queue.enqueue(job)
        await queue.processNext()
        return try XCTUnwrap(queue.jobs.first { $0.id == job.id })
    }
}
