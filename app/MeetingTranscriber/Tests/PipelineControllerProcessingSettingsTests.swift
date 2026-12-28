@testable import Audio
@testable import Core
@testable import MeetingTranscriber
import os
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// A change in Settings reaches the next job of the queue the controller
/// already built: nobody has to stop and start watching for it, and somebody
/// who only imports files never does.
@MainActor
final class PipelineControllerProcessingSettingsTests: XCTestCase {
    /// Says one line, after running `onTranscribe`.
    private final class SpeakingEngine: MockEngine {
        var onTranscribe: () -> Void = {}

        init(_ text: String) {
            super.init()
            segmentsToReturn = [.init(start: 0, end: 1, text: text)]
        }

        override func transcribeSegments(audioPath: URL, choices: TranscriptionChoices) throws -> [TimestampedSegment] {
            onTranscribe()
            return try super.transcribeSegments(audioPath: audioPath, choices: choices)
        }
    }

    // swiftlint:disable implicitly_unwrapped_optional
    private var tmpDir: URL!
    /// Settings over a per-test `UserDefaults` suite, never `.standard`.
    private var settings: AppSettings!
    // swiftlint:enable implicitly_unwrapped_optional
    private let first = SpeakingEngine("first engine")
    private let second = SpeakingEngine("second engine")
    /// The engine chosen in Settings, as the controller's provider reads it.
    private lazy var chosen: MockEngine = first

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "PipelineControllerProcessingSettingsTests")
        let suite = "PipelineControllerProcessingSettingsTests-\(getpid())-\(UUID().uuidString)"
        settings = try AppSettings(
            defaults: XCTUnwrap(DefaultsSuite.open(suite)),
            defaultOutputDir: tmpDir.appendingPathComponent("output", isDirectory: true),
        )
        settings.protocolProvider = .none
        settings.diarize = false
        addTeardownBlock { DefaultsSuite.remove(suite) }
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    private func makeController() -> PipelineController {
        let pc = PipelineController(
            settings: settings, notifier: RecordingNotifier(),
            queueEnvironment: IsolatedQueueEnvironment.make(logDir: tmpDir),
        )
        pc.activate { [weak self] in self?.chosen }
        pc.ensureQueue()
        return pc
    }

    /// Imports a file through the controller and waits for its job to end.
    private func importFile(into pc: PipelineController) async throws {
        let result = try await pc.transcribeAndWait(
            path: createTestAudioFile(in: tmpDir), maxWaitSeconds: 60, pollInterval: .milliseconds(10),
        )
        guard case let .completed(job) = result else {
            XCTFail("the import did not finish: \(result)")
            return
        }
        XCTAssertEqual(job.state, .done, job.error ?? "")
    }

    /// Imports the two tracks of a call as one job and returns its transcript.
    private func importCall(into pc: PipelineController) async throws -> String {
        let folder = tmpDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = try createTestAudioFile(in: tmpDir)
        let tracks = ["call_app.wav", "call_mic.wav"].map { folder.appendingPathComponent($0) }
        for track in tracks {
            try FileManager.default.copyItem(at: source, to: track)
        }

        let ids = pc.enqueueExistingFilesReturningIDs(tracks)
        XCTAssertEqual(ids.count, 1, "test premise: the two files are one job")
        let id = try XCTUnwrap(ids.first)
        _ = await pc.waitForTerminal(jobID: id, maxWaitSeconds: 60)
        let job = try XCTUnwrap(pc.queue.jobs.first { $0.id == id })
        return try String(contentsOf: XCTUnwrap(job.transcriptPath, job.error ?? ""), encoding: .utf8)
    }

    func testAnImportAfterAnEngineChangeUsesTheNewEngine() async throws {
        let pc = makeController()
        try await importFile(into: pc)
        XCTAssertEqual(first.transcribeCallCount, 1, "test premise")

        chosen = second
        try await importFile(into: pc)

        XCTAssertEqual(first.transcribeCallCount, 1)
        XCTAssertEqual(second.transcribeCallCount, 1)
    }

    /// A meeting waiting for speaker names keeps the queue from being replaced,
    /// possibly for days, and must not keep the old engine with it.
    func testAMeetingWaitingForNamesDoesNotHoldTheOldEngine() async throws {
        let pc = makeController()
        pc.queue.insertJobForTesting(mixPath: tmpDir.appendingPathComponent("waiting.wav"), state: .speakerNamingPending)

        chosen = second
        try await importFile(into: pc)

        XCTAssertEqual(first.transcribeCallCount, 0)
        XCTAssertEqual(second.transcribeCallCount, 1)
    }

    /// Both tracks of a call come from one engine, also when it is changed
    /// between them.
    func testAJobKeepsTheEngineItStartedWith() async throws {
        first.onTranscribe = { [weak self] in
            guard let self else { return }
            chosen = second
        }

        _ = try await importCall(into: makeController())

        XCTAssertEqual(first.transcribeCallCount, 2)
        XCTAssertEqual(second.transcribeCallCount, 0)
    }

    /// Only a recording with a microphone track of its own shows "Your name".
    func testARecordingAfterANameChangeShowsTheNewName() async throws {
        settings.micName = "Speaker A"
        let pc = makeController()
        let built = pc.queue
        let before = try await importCall(into: pc)
        XCTAssertTrue(before.contains("Speaker A: first engine"), before)

        settings.micName = "Speaker B"
        let after = try await importCall(into: pc)

        XCTAssertIdentical(pc.queue, built, "test premise: the queue was not replaced")
        XCTAssertTrue(after.contains("Speaker B: first engine"), after)
        XCTAssertFalse(after.contains("Speaker A"), after)
    }

    /// Without diarization the merged tracks are the transcript, so the name
    /// they get then is the one the user reads.
    func testANameChangedDuringTheTranscriptionIsForTheNextRecording() async throws {
        settings.micName = "Speaker A"
        first.onTranscribe = { [settings] in settings?.micName = "Speaker B" }

        let transcript = try await importCall(into: makeController())

        XCTAssertEqual(settings.micName, "Speaker B", "test premise: changed during the run")
        XCTAssertTrue(transcript.contains("Speaker A: first engine"), transcript)
        XCTAssertFalse(transcript.contains("Speaker B"), transcript)
    }

    func testTheOtherProcessingSettingsReachTheBuiltQueue() {
        let pc = makeController()
        let built = pc.queue

        settings.diarize = true
        settings.speakerRange = SpeakerCountRange(min: 3, max: 5)
        settings.vadEnabled = true
        settings.vadThreshold = 0.7

        XCTAssertIdentical(pc.queue, built, "test premise: the queue was not replaced")
        let used = pc.queue.processingSettings
        XCTAssertEqual(used?.diarizeEnabled, true)
        XCTAssertEqual(used?.speakerRange, SpeakerCountRange(min: 3, max: 5))
        XCTAssertEqual(used?.vadConfig?.threshold, 0.7)
    }

    /// The cached VAD keeps the threshold it was made with, so another one
    /// needs another VAD, and the same one must not load the model again.
    func testAChangedThresholdReplacesTheCachedVAD() {
        let queue = makeController().queue
        let cached = queue.vad(for: VADConfig(threshold: 0.5))

        XCTAssertIdentical(queue.vad(for: VADConfig(threshold: 0.5)), cached)
        let replacement = queue.vad(for: VADConfig(threshold: 0.7))

        XCTAssertEqual(replacement.threshold, 0.7)
        XCTAssertIdentical(queue.vad, replacement, "the next job reuses it")
    }

    /// A threshold changed between the start of a run and its trimming is for
    /// the next job.
    func testAJobTrimsWithTheThresholdItStartedWith() async throws {
        var threshold: Float = 0.7
        let engine = first
        let settingsNow = {
            defer { threshold = 0.5 }
            return JobProcessingSettings(
                engine: engine, diarizeEnabled: false, speakerRange: .auto,
                vadConfig: VADConfig(threshold: threshold), micLabel: "Me",
            )
        }
        let queue = PipelineQueue(
            engine: engine,
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { nil },
            outputDir: tmpDir.appendingPathComponent("out"),
            logDir: tmpDir,
            processingSettings: settingsNow,
        )
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let atTheStart = FluidVAD(threshold: 0.7) { _ in
            loads.withLock { $0 += 1 }
            throw URLError(.notConnectedToInternet)
        }
        queue.vad = atTheStart

        try queue.enqueue(PipelineJob(
            meetingTitle: "Import", appName: "File", mixPath: createTestAudioFile(in: tmpDir),
            appPath: nil, micPath: nil, micDelay: 0,
        ))
        await queue.processNext()

        XCTAssertIdentical(queue.vad, atTheStart)
        XCTAssertEqual(loads.withLock(\.self), 1)
        XCTAssertEqual(engine.transcribeCallCount, 1)
    }

    /// The same through a job: the VAD the import ran with is the one for the
    /// threshold of that moment.
    func testAnImportAfterAThresholdChangeUsesTheNewThreshold() async throws {
        try skipIfCIWithoutE2EOptIn("requires the VAD model")
        settings.vadEnabled = true
        settings.vadThreshold = 0.5
        let pc = makeController()
        var thresholds: [Float?] = []
        first.onTranscribe = { [weak pc] in thresholds.append(pc?.queue.vad?.threshold) }

        try await importFile(into: pc)
        settings.vadThreshold = 0.7
        try await importFile(into: pc)

        XCTAssertEqual(thresholds, [0.5, 0.7])
    }
}
