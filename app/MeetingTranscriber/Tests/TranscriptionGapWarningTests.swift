@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// What the transcript lacks without showing it, said on the job: tracks that
/// were not read, passages the engine cut short, and a trim that did not run.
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

    // MARK: - Length limit

    func testPassagesTheEngineCutShortAreNamedOnTheJob() async throws {
        let engine = CutShortEngine(passages: ["mix_16k.wav": 1])

        let job = try await processed(mix: createTestAudioFile(in: tmpDir), engine: engine)

        XCTAssertEqual(job.warnings, [Self.truncated("one passage", "recording")])
    }

    func testEachTrackNamesItsOwnCutPassages() async throws {
        let engine = CutShortEngine(passages: ["app_16k.wav": 3, "mic_16k.wav": 1])

        let job = try await processed(
            mix: nil, app: createTestAudioFile(in: tmpDir), mic: createTestAudioFile(in: tmpDir), engine: engine,
        )

        XCTAssertEqual(
            job.warnings.filter { $0.hasPrefix("Some speech") },
            [Self.truncated("3 passages", "app-audio track"), Self.truncated("one passage", "microphone track")],
        )
    }

    // MARK: - Voice activity detection

    /// Offline without the model, the detector throws. The recording is then
    /// transcribed whole. A `CancellationError` for a job still in the queue
    /// is a failure like any other.
    func testAFailedVoiceActivityDetectionKeepsTheTranscript() async throws {
        for error in [URLError(.notConnectedToInternet) as any Error & Sendable, CancellationError()] {
            let engine = makeEngine()

            let job = try await processed(mix: createTestAudioFile(in: tmpDir), engine: engine, vadError: error)

            XCTAssertEqual(job.state, .done)
            XCTAssertEqual(engine.transcribeCallCount, 1)
            XCTAssertEqual(
                job.warnings, ["Voice activity detection could not run, so silence was not trimmed"],
            )
        }
    }

    func testACancellationDuringVoiceActivityDetectionTranscribesNothing() async throws {
        let engine = makeEngine()
        let audio = try createTestAudioFile(in: tmpDir)
        // The detector reports a cancelled download as its own kind of error.
        for error in [CancellationError() as any Error, URLError(.cancelled)] {
            let queue = makeQueue(engine: engine)
            let job = makeJob(mix: audio)
            queue.vad = FluidVAD(threshold: 0.5) { _ in
                await queue.cancelJob(id: job.id)
                throw error
            }
            queue.enqueue(job)
            await queue.processNext()

            XCTAssertNil(queue.jobs.first { $0.id == job.id })
        }
        XCTAssertEqual(engine.transcribeCallCount, 0)
    }

    // MARK: - Helpers

    private static func truncated(_ passages: String, _ track: String) -> String {
        "Some speech may be missing from the transcript: the engine reached its length limit in \(passages) of the \(track)"
    }

    private func makeEngine() -> MockEngine {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 0.4, text: "Hello there")]
        return engine
    }

    private func makeQueue(engine: any TranscribingEngine, trims: Bool = true) -> PipelineQueue {
        PipelineQueue(
            engine: engine,
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: tmpDir.appendingPathComponent("out"),
            logDir: tmpDir,
            vadConfig: trims ? VADConfig(threshold: 0.5) : nil,
        )
    }

    private func makeJob(mix: URL?, app: URL? = nil, mic: URL? = nil) -> PipelineJob {
        PipelineJob(meetingTitle: "Gap", appName: "File", mixPath: mix, appPath: app, micPath: mic, micDelay: 0)
    }

    /// The job after its run. Voice activity detection is on only to fail with `vadError`.
    private func processed(
        mix: URL?, app: URL? = nil, mic: URL? = nil, engine: (any TranscribingEngine)? = nil, vadError: (any Error & Sendable)? = nil,
    ) async throws -> PipelineJob {
        let queue = makeQueue(engine: engine ?? makeEngine(), trims: vadError != nil)
        if let vadError {
            queue.vad = FluidVAD(threshold: 0.5) { _ in throw vadError }
        }
        let job = makeJob(mix: mix, app: app, mic: mic)
        queue.enqueue(job)
        await queue.processNext()
        return try XCTUnwrap(queue.jobs.first { $0.id == job.id })
    }
}

/// Cuts a given number of passages short per file name; like the real engine,
/// it reports the count for the last file only.
private final class CutShortEngine: TranscribingEngine {
    let modelState: EngineModelState = .loaded
    let downloadProgress = 1.0
    let transcriptionProgress = 1.0
    private(set) var truncatedPassages = 0
    private let passages: [String: Int]

    init(passages: [String: Int]) {
        self.passages = passages
    }

    func loadModel() {}

    func transcribeSegments(audioPath: URL, choices _: TranscriptionChoices) -> [TimestampedSegment] {
        truncatedPassages = passages[audioPath.lastPathComponent] ?? 0
        return [TimestampedSegment(start: 0, end: 0.4, text: "Hello there")]
    }
}
