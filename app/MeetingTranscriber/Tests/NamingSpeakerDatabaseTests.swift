@testable import Audio
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// Which `/v1` calls write voices to `speakers.json`, as `docs/automation-api.md` states it.
/// Driven through the `PipelineController` methods the routes call, down to the file.
/// What an echo-affected recording holds back is in `SpeakerNamingSessionTests`.
@MainActor
final class NamingSpeakerDatabaseTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var controller: PipelineController!
    // swiftlint:enable implicitly_unwrapped_optional

    private var speakersDB: URL {
        tmpDir.appendingPathComponent("speakers.json")
    }

    private var matcher: SpeakerMatcher {
        SpeakerMatcher(dbPath: speakersDB)
    }

    private var storedNames: [String] {
        matcher.loadDB().map(\.name).sorted()
    }

    override func setUp() async throws {
        try await super.setUp()
        let dir = try makeTempDirectory(prefix: "NamingSpeakerDatabaseTests")
        tmpDir = dir
        let suite = "NamingSpeakerDatabaseTests-\(getpid())-\(UUID().uuidString)"
        let settings = try AppSettings(
            defaults: XCTUnwrap(DefaultsSuite.open(suite)),
            defaultOutputDir: dir.appendingPathComponent("output", isDirectory: true),
        )
        addTeardownBlock { DefaultsSuite.remove(suite) }

        let engine = MockEngine()
        engine.segmentsToReturn = [
            TimestampedSegment(start: 0, end: 5, text: "Hello"),
            TimestampedSegment(start: 5, end: 10, text: "Hi"),
        ]
        let diarization = MockDiarization()
        diarization.resultToReturn = DiarizationResult(
            segments: [
                .init(start: 0, end: 5, speaker: "SPEAKER_00"),
                .init(start: 5, end: 10, speaker: "SPEAKER_01"),
            ],
            speakingTimes: ["SPEAKER_00": 5, "SPEAKER_01": 5],
            autoNames: [:],
            embeddings: ["SPEAKER_00": [1, 0, 0], "SPEAKER_01": [0, 1, 0]],
        )
        let dbPath = speakersDB
        let matcherFactory = { SpeakerMatcher(dbPath: dbPath) }
        controller = PipelineController(
            settings: settings,
            notifier: RecordingNotifier(),
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: dir, initialQueue: PipelineQueue(
                engine: engine,
                diarizationFactory: { diarization },
                protocolGeneratorFactory: { nil },
                outputDir: dir,
                logDir: dir,
                diarizeEnabled: true,
                speakerMatcherFactory: matcherFactory,
            )),
        )
    }

    override func tearDown() async throws {
        controller = nil
        tmpDir = nil
        try await super.tearDown()
    }

    /// An imported file, processed until it waits for speaker names.
    private func jobAwaitingNaming() async throws -> UUID {
        let job = try PipelineJob(
            meetingTitle: "Standup", appName: "File",
            mixPath: createTestAudioFile(in: tmpDir), appPath: nil, micPath: nil, micDelay: 0,
        )
        controller.queue.enqueue(job)
        await waitFor(state(of: job.id) == .speakerNamingPending, timeout: .seconds(10))
        XCTAssertEqual(state(of: job.id), .speakerNamingPending, "test premise: the job waits for names")
        return job.id
    }

    /// Stores the voices the diarizer returns as Speaker A and Speaker B; returns the file's bytes.
    @discardableResult
    private func enrollBothVoices() throws -> Data {
        matcher.mutateDB { speakers in
            speakers = [
                StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]]),
                StoredSpeaker(name: "Speaker B", embeddings: [[0, 1, 0]]),
            ]
        }
        return try Data(contentsOf: speakersDB)
    }

    private func assertBothVoicesRecognized(_ jobID: UUID, line: UInt = #line) {
        XCTAssertEqual(
            controller.namingStatus(forID: jobID)?.speakers.map(\.suggested), ["Speaker A", "Speaker B"],
            "test premise", line: line,
        )
    }

    private func state(of jobID: UUID) -> JobState? {
        controller.queue.job(withID: jobID)?.state
    }

    private func finish(_ jobID: UUID) async {
        await waitFor(state(of: jobID) == .done, timeout: .seconds(10))
        XCTAssertEqual(state(of: jobID), .done)
    }

    func testConfirmingStoresTheRenamedVoiceOnly() async throws {
        let id = try await jobAwaitingNaming()

        XCTAssertTrue(controller.confirmNaming(jobID: id, mapping: ["SPEAKER_00": "Speaker A"]))
        await finish(id)

        XCTAssertEqual(storedNames, ["Speaker A"], "a label without a name is not a voice to remember")
    }

    /// A suggestion missing from the mapping counts as confirmed; the label itself as the name declines it.
    func testConfirmingStoresAnOmittedSuggestionButNotADeclinedOne() async throws {
        try enrollBothVoices()
        let before = Dictionary(uniqueKeysWithValues: matcher.loadDB().map { ($0.name, $0.useCount) })
        let id = try await jobAwaitingNaming()
        assertBothVoicesRecognized(id)

        XCTAssertTrue(controller.confirmNaming(jobID: id, mapping: ["SPEAKER_01": "SPEAKER_01"]))
        await finish(id)

        let gained = matcher.loadDB().filter { $0.useCount > before[$0.name, default: 0] }.map(\.name)
        XCTAssertEqual(gained, ["Speaker A"])
        XCTAssertEqual(storedNames, ["Speaker A", "Speaker B"])
    }

    /// Both voices are recognized, so there are names a store would accept; the file must not change.
    func testSkippingStoresNoVoice() async throws {
        let before = try enrollBothVoices()
        let id = try await jobAwaitingNaming()
        assertBothVoicesRecognized(id)

        XCTAssertTrue(controller.skipNaming(jobID: id))
        await finish(id)

        XCTAssertEqual(try Data(contentsOf: speakersDB), before)
    }

    func testBlockingTranscribeStoresNoVoice() async throws {
        let before = try enrollBothVoices()
        let result = try await controller.transcribeAndWait(
            path: createTestAudioFile(in: tmpDir), maxWaitSeconds: 10, pollInterval: .milliseconds(10),
        )

        guard case let .completed(dto) = result else { XCTFail("expected .completed, got \(result)"); return }
        XCTAssertEqual(dto.state, .done)
        let transcript = try String(contentsOfFile: XCTUnwrap(dto.transcriptPath), encoding: .utf8)
        XCTAssertTrue(transcript.contains("Speaker A: Hello"), "test premise: the voices were recognized: \(transcript)")
        XCTAssertTrue(transcript.contains("Speaker B: Hi"), "test premise: the voices were recognized: \(transcript)")
        XCTAssertEqual(try Data(contentsOf: speakersDB), before)
    }
}
