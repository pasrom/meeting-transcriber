@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// The app ends while the model writes the meeting notes. The next launch makes
/// them from the saved transcript, and they carry the same speaker names, in
/// the frontmatter and for the Notion export, as the interrupted run's would.
@MainActor
final class ResumedNotesSpeakerNamesTests: XCTestCase {
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!
    private let gate = AsyncGate()

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "resumed-notes-names")
    }

    /// Never gets to its answer while the test looks at what was saved.
    private struct StuckGenerator: ProtocolGenerating {
        let gate: AsyncGate

        func generate(
            transcript _: String, title _: String?, diarized _: Bool, meetingStartTime _: Date?, instructions _: ProtocolInstructions,
        ) async throws -> String {
            await gate.wait()
            throw CancellationError()
        }
    }

    private func makeQueue(
        generator: any ProtocolGenerating, embeddings: [String: [Float]]? = nil, // swiftlint:disable:this discouraged_optional_collection
    ) -> PipelineQueue {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello everyone")]
        let diarization = MockDiarization()
        diarization.resultToReturn = DiarizationResult(
            segments: [.init(start: 0, end: 5, speaker: "SPEAKER_0")], speakingTimes: ["SPEAKER_0": 5],
            autoNames: ["SPEAKER_0": "Speaker A"], embeddings: embeddings,
        )
        return PipelineQueue(
            engine: engine, diarizationFactory: { diarization }, protocolGeneratorFactory: { generator },
            outputDir: tmpDir, logDir: tmpDir, stagingDir: tmpDir.appendingPathComponent("staging"), diarizeEnabled: true,
            transcriptOutputOptionsProvider: {
                TranscriptOutputOptions(
                    includeFullTranscriptInProtocol: false, saveRawTranscriptSeparately: true,
                    useAITitleForFilenames: false, addFrontmatterToNotes: true,
                )
            },
            inFlightRuns: InFlightRunRegistry(),
        )
    }

    private func enqueueJob(in queue: PipelineQueue) throws {
        try queue.enqueue(PipelineJob(
            meetingTitle: "Sync", appName: "Teams",
            mixPath: createTestAudioFile(in: tmpDir), appPath: nil, micPath: nil, micDelay: 0,
        ))
    }

    /// What the next launch makes of the state on disk while `interrupted`
    /// hangs in the model call.
    private func notesAfterRelaunch(of interrupted: PipelineQueue) async throws -> String {
        addTeardownBlock { [gate] in await gate.open() }
        await waitFor { await self.gate.hasWaiter }
        XCTAssertEqual(interrupted.jobs.first?.state, .generatingProtocol, "test premise: it hangs in the notes")
        await interrupted.awaitSnapshotFlush()
        interrupted.retire()

        let relaunched = makeQueue(generator: MockProtocolGen())
        relaunched.loadSnapshot()
        XCTAssertEqual(
            relaunched.protocolResumeDispositions.values.first, .resumeProtocolOnly,
            "test premise: only the notes are made again",
        )
        await relaunched.awaitProcessing()
        let job = try XCTUnwrap(relaunched.jobs.first)
        XCTAssertEqual(job.state, .done)
        return try String(contentsOf: XCTUnwrap(job.protocolPath), encoding: .utf8)
    }

    func testNamesTheRunFoundItselfAreKept() async throws {
        let queue = makeQueue(generator: StuckGenerator(gate: gate))
        try enqueueJob(in: queue)

        let notes = try await notesAfterRelaunch(of: queue)

        XCTAssertTrue(notes.contains("speakers:\n  - \"Speaker A\"\n"), notes)
    }

    /// The confirm enters the notes state before it knows its names are
    /// written, so the save that belongs to the state alone would miss them.
    func testNamesTheUserConfirmedAreKept() async throws {
        let queue = makeQueue(generator: StuckGenerator(gate: gate), embeddings: ["SPEAKER_0": [1, 0, 0]])
        try enqueueJob(in: queue)
        await queue.awaitProcessing()
        let id = try XCTUnwrap(queue.jobs.first?.id)
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise: it asks for the names")

        queue.completeSpeakerNaming(jobID: id, result: .confirmed(["SPEAKER_0": "Speaker B"]))
        let notes = try await notesAfterRelaunch(of: queue)

        XCTAssertTrue(notes.contains("speakers:\n  - \"Speaker B\"\n"), notes)
    }
}
