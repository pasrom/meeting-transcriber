@testable import Audio
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// Which `/v1` calls, and which answers of the naming dialog, write voices to `speakers.json`, as `docs/automation-api.md` states it.
/// Driven through the `PipelineController` methods the routes call and through the dialog
/// itself, down to the file.
/// What an echo-affected recording holds back is in `SpeakerNamingSessionTests`.
@MainActor
final class NamingSpeakerDatabaseTests: XCTestCase {
    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    private var controller: PipelineController!
    // swiftlint:enable implicitly_unwrapped_optional

    /// Two voices, the ones `enrollBothVoices` stores.
    private let diarized = DiarizationResult(
        segments: [
            .init(start: 0, end: 5, speaker: "SPEAKER_00"),
            .init(start: 5, end: 10, speaker: "SPEAKER_01"),
        ],
        speakingTimes: ["SPEAKER_00": 5, "SPEAKER_01": 5],
        autoNames: [:],
        embeddings: ["SPEAKER_00": [1, 0, 0], "SPEAKER_01": [0, 1, 0]],
    )

    private var speakersDB: URL {
        tmpDir.appendingPathComponent("speakers.json")
    }

    private var matcher: SpeakerMatcher {
        SpeakerMatcher(dbPath: speakersDB)
    }

    private var recognitionLog: RecognitionStatsLog {
        RecognitionStatsLog(path: tmpDir.appendingPathComponent("recognition_log.jsonl"))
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
        diarization.resultToReturn = diarized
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
                recognitionStatsLog: recognitionLog,
            )),
        )
    }

    override func tearDown() async throws {
        controller = nil
        tmpDir = nil
        try await super.tearDown()
    }

    /// An imported file, processed until it waits for speaker names.
    private func jobAwaitingNaming(participants: [String] = [], dualTrack: Bool = false) async throws -> UUID {
        let job = try PipelineJob(
            meetingTitle: "Standup", appName: "File",
            mixPath: createTestAudioFile(in: tmpDir),
            appPath: dualTrack ? createTestAudioFile(in: tmpDir) : nil,
            micPath: dualTrack ? createTestAudioFile(in: tmpDir) : nil,
            micDelay: 0, participants: participants,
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

    /// Empties `label`'s field in the dialog, confirms, and returns the finished transcript.
    private func emptyAndConfirm(_ label: String, jobID: UUID) async throws -> String {
        let queue = controller.queue
        let data = try XCTUnwrap(queue.speakerNamingData(forJobID: jobID))
        let dialog = SpeakerNamingView(data: data, gracePeriod: 0) { result in
            _ = queue.completeSpeakerNaming(jobID: jobID, result: result)
        }
        try dialog.inspect().find(viewWithAccessibilityIdentifier: A11yID.speakerName(label)).textField().setInput("")
        try dialog.inspect().find(button: "Confirm").tap()
        await finish(jobID)
        return try String(contentsOf: XCTUnwrap(queue.job(withID: jobID)?.transcriptPath), encoding: .utf8)
    }

    /// The recognition log's row for `label`, written on a task of its own.
    private func loggedAction(for label: String) async throws -> RecognitionAction {
        let log = recognitionLog
        var row: RecognitionEvent?
        let deadline = ContinuousClock.now + .seconds(5)
        while row == nil, ContinuousClock.now < deadline {
            row = await log.loadRecent(within: 3600).first { $0.label == label }
            if row == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let found = try XCTUnwrap(row, "no recognition row for \(label)")
        XCTAssertNil(found.userName)
        return found.action
    }

    // MARK: - The naming dialog

    func testEmptyingARecognizedNameInTheDialogDeclinesIt() async throws {
        try enrollBothVoices()
        let before = try XCTUnwrap(matcher.loadDB().first { $0.name == "Speaker B" })
        let id = try await jobAwaitingNaming()
        assertBothVoicesRecognized(id)

        let transcript = try await emptyAndConfirm("SPEAKER_01", jobID: id)

        XCTAssertTrue(transcript.contains("Speaker A: Hello"), transcript)
        XCTAssertTrue(transcript.contains("SPEAKER_01: Hi"), transcript)
        XCTAssertFalse(transcript.contains("Speaker B"), transcript)
        let after = try XCTUnwrap(matcher.loadDB().first { $0.name == "Speaker B" })
        XCTAssertEqual(after.useCount, before.useCount, "the declined voice was stored")
        XCTAssertEqual(after.embeddings, before.embeddings, "the declined voice was stored")
        XCTAssertEqual(controller.queue.job(withID: id)?.notesSpeakerNames?.sorted(), ["SPEAKER_01", "Speaker A"])
        let action = try await loggedAction(for: "SPEAKER_01")
        XCTAssertEqual(action, .skipped)
    }

    /// A name from the participant list has no voice behind it yet, so a stored one would be new.
    func testEmptyingAParticipantSuggestionInTheDialogStoresNoNewVoice() async throws {
        matcher.saveDB([StoredSpeaker(name: "Speaker A", embeddings: [[1, 0, 0]])])
        let id = try await jobAwaitingNaming(participants: ["Speaker A", "Speaker B"])
        assertBothVoicesRecognized(id)

        let transcript = try await emptyAndConfirm("SPEAKER_01", jobID: id)

        XCTAssertTrue(transcript.contains("SPEAKER_01: Hi"), transcript)
        XCTAssertFalse(transcript.contains("Speaker B"), transcript)
        XCTAssertEqual(storedNames, ["Speaker A"])
    }

    func testEmptyingANameOfADualTrackRecordingDeclinesIt() async throws {
        try enrollBothVoices()
        let before = try XCTUnwrap(matcher.loadDB().first { $0.name == "Speaker B" })
        let id = try await jobAwaitingNaming(dualTrack: true)
        let suggested = try XCTUnwrap(controller.queue.speakerNamingData(forJobID: id)).mapping
        let label = try XCTUnwrap(suggested.first { $0.value == "Speaker B" }?.key)
        XCTAssertNotEqual(SpeakerKey(encoded: label).track, .single, "test premise: a label with its track's prefix")

        let transcript = try await emptyAndConfirm(label, jobID: id)

        XCTAssertTrue(transcript.contains("\(label): "), transcript)
        XCTAssertFalse(transcript.contains("Speaker B"), transcript)
        XCTAssertEqual(matcher.loadDB().first { $0.name == "Speaker B" }?.useCount, before.useCount)
    }

    /// The enrollment sheet shares the dialog. The label sent as its own name is neither stored
    /// nor reported as a name whose sample was unusable.
    func testAnEmptiedSuggestionEnrollsNothingAndIsNotReported() throws {
        try enrollBothVoices()
        let before = matcher.loadDB().map(\.useCount)
        let payload = VoiceEnrollmentLogic.buildNamingPayload(
            url: URL(fileURLWithPath: "/tmp/voice-enrollment-test.wav"),
            diarization: diarized, matcher: matcher,
        )
        XCTAssertEqual(payload.namingData.mapping["SPEAKER_00"], "Speaker A", "test premise: the voice was recognized")
        var answer: PipelineQueue.SpeakerNamingResult?
        let dialog = SpeakerNamingView(data: payload.namingData, gracePeriod: 0) { answer = $0 }
        for label in ["SPEAKER_00", "SPEAKER_01"] {
            try dialog.inspect().find(viewWithAccessibilityIdentifier: A11yID.speakerName(label)).textField().setInput("")
        }
        try dialog.inspect().find(button: "Confirm").tap()

        let outcome = try VoiceEnrollmentLogic.handleNamingResult(
            XCTUnwrap(answer), payload: payload, matcher: matcher,
        )

        guard case let .stage(.done(savedNames, notice)) = outcome else {
            XCTFail("Expected .stage(.done), got \(outcome)")
            return
        }
        XCTAssertTrue(savedNames.isEmpty)
        XCTAssertNil(notice)
        XCTAssertEqual(matcher.loadDB().map(\.useCount), before)
    }

    // MARK: - /v1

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
