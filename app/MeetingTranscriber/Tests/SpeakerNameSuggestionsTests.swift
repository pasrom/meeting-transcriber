@testable import Audio
@testable import Core
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// Names a program outside the app suggests: when they are asked for, how long they
/// are kept, and that none of them reaches anything unless the user takes it.
@MainActor
final class SpeakerNameSuggestionsTests: XCTestCase {
    private static let suggested = "HOOKNAME"
    private static let listed = "HOOKPERSON"
    private static let voice = "SPEAKER_0"

    // swiftlint:disable implicitly_unwrapped_optional
    private var dir: URL!
    private var diarizer: MockDiarization!
    // swiftlint:enable implicitly_unwrapped_optional
    private var needed: [UUID] = []
    private var settled: [UUID] = []

    override func setUp() async throws {
        try await super.setUp()
        dir = try makeTempDirectory(prefix: "name_suggestions")
        diarizer = MockDiarization()
        diarizer.resultToReturn = Self.diarization()
    }

    override func tearDown() async throws {
        dir = nil
        diarizer = nil
        try await super.tearDown()
    }

    // swiftlint:disable:next discouraged_optional_collection
    nonisolated private static func diarization(embeddings: [String: [Float]]? = ["SPEAKER_0": [1, 0, 0], "SPEAKER_1": [0, 1, 0]]) -> DiarizationResult {
        DiarizationResult(
            segments: [.init(start: 0, end: 5, speaker: "SPEAKER_0"), .init(start: 5, end: 10, speaker: "SPEAKER_1")],
            speakingTimes: ["SPEAKER_0": 5, "SPEAKER_1": 5],
            autoNames: [:], embeddings: embeddings,
        )
    }

    // MARK: - Fixture

    private func makeQueue() -> PipelineQueue {
        let engine = MockEngine()
        engine.segmentsToReturn = [.init(start: 0, end: 5, text: "Hello"), .init(start: 5, end: 10, text: "Good morning")]
        let (diarizer, database, notes) = (diarizer!, dir.appendingPathComponent("speakers.json"), EchoingNotes())
        // swiftlint:disable:previous force_unwrapping
        let queue = PipelineQueue(
            engine: engine, diarizationFactory: { diarizer }, protocolGeneratorFactory: { notes },
            outputDir: dir, logDir: dir, stagingDir: dir.appendingPathComponent("staging"), diarizeEnabled: true,
            speakerMatcherFactory: { SpeakerMatcher(dbPath: database) },
            recognitionStatsLog: RecognitionStatsLog(path: dir.appendingPathComponent("recognition.jsonl")),
            inFlightRuns: InFlightRunRegistry(),
        )
        queue.onSpeakerNamesNeeded = { [weak self] in self?.needed.append($0) }
        queue.onSpeakerNamesSettled = { [weak self] in self?.settled.append($0) }
        return queue
    }

    private func makeJob(autoSkipNaming: Bool = false) throws -> PipelineJob {
        let audio = dir.appendingPathComponent("source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let start = Date(timeIntervalSince1970: 1_777_000_000)
        var job = try PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: createTestAudioFile(in: audio), appPath: nil, micPath: nil, micDelay: 0,
            capture: CaptureWindow(startedAt: start, endedAt: start.addingTimeInterval(60), timelineStartedAt: start),
        )
        job.autoSkipNaming = autoSkipNaming
        return job
    }

    /// A job that waits for names, and a name suggested for its voice.
    private func makeWaitingJob() async throws -> (queue: PipelineQueue, job: UUID) {
        let queue = makeQueue()
        let job = try makeJob()
        queue.enqueue(job)
        await queue.awaitProcessing()
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise")
        try suggest(to: queue, job.id)
        XCTAssertEqual(queue.speakerNameSuggestions(forJobID: job.id)?.names, [Self.voice: Self.suggested], "test premise")
        return (queue, job.id)
    }

    private func suggest(to queue: PipelineQueue, _ job: UUID) throws {
        let speakers = try XCTUnwrap(queue.speakersToName(ofJob: job))
        queue.suggestSpeakerNames(
            .init(source: "teams-names", revision: speakers.revision, state: .names([Self.voice: Self.suggested], participants: [Self.listed])), forJob: job,
        )
    }

    private func rerun(_ queue: PipelineQueue, _ job: UUID) async throws {
        XCTAssertNil(queue.completeSpeakerNaming(jobID: job, result: .rerun(.exactly(2))), "test premise")
        for task in try XCTUnwrap(queue.naming.lateWork[job]?.values, "test premise") {
            await task.value
        }
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise")
    }

    private func finish(_ queue: PipelineQueue) async {
        await waitFor(queue.jobs.allSatisfy { $0.state == .done } && queue.naming.lateWork.isEmpty, timeout: .seconds(10))
        await queue.awaitSnapshotFlush()
    }

    // MARK: - When they are asked for

    func testAJobThatWaitsForNamesSaysSo() async throws {
        let (queue, job) = try await makeWaitingJob()
        XCTAssertEqual(needed, [job])
        XCTAssertEqual(queue.speakersToName(ofJob: job)?.labels, [Self.voice, "SPEAKER_1"])
        XCTAssertEqual(queue.speakersToName(ofJob: job)?.segments?.map(\.text), ["Hello", "Good morning"])
        XCTAssertEqual(settled, [])
    }

    func testAJobNobodyNamesAsksNobody() async throws {
        let queue = makeQueue()
        try queue.enqueue(makeJob(autoSkipNaming: true))
        await queue.awaitProcessing()
        XCTAssertEqual(queue.jobs.first?.state, .done, "test premise")
        XCTAssertEqual(needed, [])
    }

    func testARestartAsksNobody() async throws {
        let (earlier, _) = try await makeWaitingJob()
        await earlier.awaitSnapshotFlush()
        needed = []
        let queue = makeQueue()
        queue.loadSnapshot()
        XCTAssertEqual(queue.pendingSpeakerNamingJobs.count, 1, "test premise")
        XCTAssertEqual(needed, [])
    }

    // MARK: - How long they are kept

    func testARerunWithNewLabelsAsksAgainAndDropsTheOldNames() async throws {
        let (queue, job) = try await makeWaitingJob()

        try await rerun(queue, job)

        XCTAssertNil(queue.speakerNameSuggestions(forJobID: job), "the label can be another voice now")
        XCTAssertEqual(needed, [job, job])
        XCTAssertEqual(settled, [], "the job still waits")
    }

    func testARerunThatFailsKeepsTheNames() async throws {
        let (queue, job) = try await makeWaitingJob()
        diarizer.resultToReturn = Self.diarization(embeddings: nil)

        try await rerun(queue, job)

        XCTAssertNotNil(queue.lateRerunFailure(forJobID: job), "test premise")
        XCTAssertEqual(queue.speakerNameSuggestions(forJobID: job)?.names, [Self.voice: Self.suggested])
        XCTAssertEqual(needed, [job], "the labels are the same, so there is nothing to ask")
    }

    func testAnAnswerDuringARerunIsKeptAndOneForOldLabelsIsNot() async throws {
        let (queue, job) = try await makeWaitingJob()
        let revision = try XCTUnwrap(queue.speakersToName(ofJob: job)).revision
        queue.suggestSpeakerNames(nil, forJob: job)
        XCTAssertNil(queue.speakerNameSuggestions(forJobID: job))

        queue.updateJobState(id: job, to: .diarizing)
        try suggest(to: queue, job)
        XCTAssertNotNil(queue.speakerNameSuggestions(forJobID: job))

        queue.suggestSpeakerNames(.init(source: "teams-names", revision: UUID(), state: .names([Self.voice: "Kim"])), forJob: job)
        XCTAssertEqual(queue.speakerNameSuggestions(forJobID: job)?.names, [Self.voice: Self.suggested])
        XCTAssertEqual(queue.speakersToName(ofJob: job)?.revision, revision)
    }

    func testAnAnsweredOrCancelledJobTakesNoMoreNames() async throws {
        let answers: [(PipelineQueue, UUID) -> Void] = [
            { queue, job in queue.completeSpeakerNaming(jobID: job, result: .confirmed([:])) },
            { queue, job in queue.completeSpeakerNaming(jobID: job, result: .skipped) },
            { queue, job in queue.cancelJob(id: job) },
        ]
        for (index, answer) in answers.enumerated() {
            let (queue, job) = try await makeWaitingJob()
            let speakers = try XCTUnwrap(queue.speakersToName(ofJob: job))
            settled = []

            answer(queue, job)

            XCTAssertTrue(settled.contains(job), "answer \(index)")
            XCTAssertNil(queue.naming.nameSuggestions[job], "answer \(index)")
            XCTAssertNil(queue.speakersToName(ofJob: job), "answer \(index)")
            queue.suggestSpeakerNames(.init(source: "late", revision: speakers.revision, state: .asking), forJob: job)
            XCTAssertNil(queue.naming.nameSuggestions[job], "answer \(index)")
            await finish(queue)
        }
    }

    // MARK: - That none is taken by itself

    /// Every file the app wrote that holds the suggested name or the listed one.
    private func filesWithTheName() throws -> [String] {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        return files.filter { file in
            guard let data = try? Data(contentsOf: file) else { return false }
            return [Self.suggested, Self.listed].contains { data.contains(Data($0.utf8)) }
        }.map(\.lastPathComponent)
    }

    func testNoWayOfNamingByItselfTakesASuggestedName() async throws {
        let ways: [(name: String, end: (PipelineQueue, UUID) async throws -> Void)] = [
            ("skip", { queue, job in queue.completeSpeakerNaming(jobID: job, result: .skipped) }),
            ("skip over the API", { queue, job in queue.completeSpeakerNaming(jobID: job, result: .skipped, source: .rpc) }),
            ("the end of the wait", { queue, _ in queue.naming.cleanupStalePending(pendingJobs: queue.pendingSpeakerNamingJobs, maxAge: -1) }),
            ("confirm with the field empty", { queue, job in queue.completeSpeakerNaming(jobID: job, result: .confirmed([:])) }),
            ("leave the voice out", { queue, job in
                let data = try XCTUnwrap(queue.speakerNamingDataByJob[job])
                let answer = try XCTUnwrap(LeaveOutAnswer(leavingOut: [Self.voice], names: [:], of: data))
                XCTAssertNil(queue.completeSpeakerNaming(jobID: job, result: .leavingOut(answer)))
            }),
            ("a re-run, then skip", { queue, job in
                try await self.rerun(queue, job)
                try self.suggest(to: queue, job)
                queue.completeSpeakerNaming(jobID: job, result: .skipped)
            }),
            ("a handler whose answer is refused", { queue, job in
                let recordings = self.dir.appendingPathComponent("recordings")
                for name in try FileManager.default.contentsOfDirectory(atPath: recordings.path) where name.hasSuffix(".wav") {
                    try FileManager.default.removeItem(at: recordings.appendingPathComponent(name))
                }
                queue.speakerNamingHandler = { _ in .rerun(.exactly(2)) }
                try queue.naming.invokeHandler(jobID: job, data: XCTUnwrap(queue.speakerNamingDataByJob[job]))
            }),
        ]
        for way in ways {
            let (queue, job) = try await makeWaitingJob()
            try await way.end(queue, job)
            await finish(queue)

            XCTAssertEqual(queue.jobs.first?.state, .done, "test premise: \(way.name)")
            XCTAssertEqual(try filesWithTheName(), [], way.name)
        }
    }

    func testARestartForgetsThem() async throws {
        let (earlier, job) = try await makeWaitingJob()
        await earlier.awaitSnapshotFlush()
        let queue = makeQueue()
        queue.loadSnapshot()
        XCTAssertNotNil(queue.speakerNamingDataByJob[job], "test premise")
        XCTAssertNil(queue.speakerNameSuggestions(forJobID: job))
        XCTAssertEqual(try filesWithTheName(), [])

        queue.completeSpeakerNaming(jobID: job, result: .skipped)
        await finish(queue)
        XCTAssertEqual(try filesWithTheName(), [])
    }

    /// The control of the two above: once the user confirms the name, it is where
    /// they looked for it.
    func testAConfirmedNameIsFoundWhereTheOthersLook() async throws {
        let (queue, job) = try await makeWaitingJob()
        queue.completeSpeakerNaming(jobID: job, result: .confirmed([Self.voice: Self.suggested]))
        await finish(queue)

        let files = try filesWithTheName()
        XCTAssertTrue(files.contains { $0.hasSuffix(".txt") }, "\(files)")
        XCTAssertTrue(files.contains { $0.hasSuffix(".md") }, "\(files)")
        XCTAssertTrue(files.contains("speakers.json"), "\(files)")
        XCTAssertTrue(files.contains("recognition.jsonl"), "\(files)")
    }
}

/// Notes that repeat the transcript.
private final class EchoingNotes: ProtocolGenerating {
    func generate(
        transcript: String, title _: String?, diarized _: Bool, meetingStartTime _: Date?, instructions _: ProtocolInstructions,
    ) -> String {
        "# Notes\n\n\(transcript)"
    }
}
