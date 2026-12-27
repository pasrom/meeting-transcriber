@testable import Core
import FluidAudio
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// Sortformer and Nemotron 3 mode can return a speaker with segments and no
/// embedding. That speaker still has to reach the naming dialog, and the
/// transcript under their own track.
@MainActor
final class SpeakerWithoutEmbeddingTests: XCTestCase {
    /// Somebody talks, somebody else says "yes" into the end of the sentence,
    /// the first one goes on. Built from frame probabilities by the helpers
    /// Nemotron 3 mode uses; only the two models are left out, so every slot
    /// the plan embeds gets `voice`.
    private static func shortAnswer(voice: [Float]) throws -> SpeechProcessing.DiarizationResult {
        let config = FluidDiarizer.nemotronTimelineConfig
        let frames = 1000 // 10 s
        var predictions = [Float](repeating: 0, count: frames * config.numSpeakers)
        func activate(slot: Int, _ range: Range<Int>) {
            for frame in range {
                predictions[frame * config.numSpeakers + slot] = 0.9
            }
        }
        activate(slot: 0, 0 ..< 500)
        activate(slot: 1, 485 ..< 515) // 0.3 s, the last 0.15 s of it alone
        activate(slot: 0, 600 ..< 1000)

        let timeline = try DiarizerTimeline(allPredictions: predictions, config: config)
        let masks = FluidDiarizer.buildOverlapExcludedMasks(
            predictions: timeline.finalizedPredictions,
            numSpeakers: config.numSpeakers, threshold: config.onsetThreshold,
        )
        let plans = FluidDiarizer.planEmbeddingChunks(
            audioSampleCount: 160_000, masks: masks, samplesPerMaskFrame: 160, weSpeakerFrameCount: 589,
        )
        var embedded: [String: Int] = [:]
        for slot in plans.flatMap(\.slots) {
            embedded["SPEAKER_\(slot)", default: 0] += 1
        }
        return FluidDiarizer.buildResult(
            segments: FluidDiarizer.segments(from: timeline),
            speakerDatabase: FluidDiarizer.aggregateCentroids(
                sums: embedded.mapValues { count in voice.map { $0 * Float(count) } }, counts: embedded,
            ),
        )
    }

    /// The app track's diarization and the microphone's, two different voices.
    private static func oneShortAnswerPerTrack() throws -> [SpeechProcessing.DiarizationResult] {
        try [shortAnswer(voice: [1, 0, 0]), shortAnswer(voice: [0, 1, 0])]
    }

    /// The state is one the diarizer produces, not one made up here.
    func testAShortAnswerIntoASentenceHasSegmentsAndNoEmbedding() throws {
        let result = try Self.shortAnswer(voice: [1, 0, 0])

        XCTAssertEqual(Set(result.segments.map(\.speaker)), ["SPEAKER_0", "SPEAKER_1"])
        XCTAssertEqual(result.embeddings.map { Set($0.keys) }, ["SPEAKER_0"])
    }

    /// One such speaker on each track, both `SPEAKER_1` to their diarizer. The
    /// first pass and a re-run show them as two people, in the dialog and in
    /// the transcript.
    func testTheyKeepTheirRowAndTheirTrack() async throws {
        let setup = try await makeJobAwaitingNaming(tracks: Self.oneShortAnswerPerTrack())

        try assertBothAreThere(setup)

        try await rerun(setup)
        try assertBothAreThere(setup)
    }

    /// A name given to them reaches the transcript and teaches no voice. The
    /// log has their row without candidates, since nothing was compared.
    func testTheirNameIsWrittenAndNoVoiceIsLearned() async throws {
        let setup = try await makeJobAwaitingNaming(tracks: Self.oneShortAnswerPerTrack())

        XCTAssertNil(setup.queue.completeSpeakerNaming(jobID: setup.jobID, result: .confirmed([
            "R_SPEAKER_0": "Speaker A", "R_SPEAKER_1": "Speaker B", "M_SPEAKER_1": "Speaker C",
        ])))
        await waitFor(setup.queue.jobs.first?.state == .done, timeout: regressionCeiling)

        let transcript = try transcript(of: setup)
        XCTAssertTrue(transcript.contains("Speaker B: far end yes"), transcript)
        XCTAssertTrue(transcript.contains("Speaker C: microphone yes"), transcript)
        XCTAssertEqual(SpeakerMatcher(dbPath: setup.speakersDB).allSpeakerNames(), ["Speaker A"])

        var rows: [RecognitionEvent] = []
        await waitFor {
            rows = await setup.log.loadRecent(within: 3600)
            return !rows.isEmpty
        }
        XCTAssertEqual(rows.map(\.label).sorted(), ["M_SPEAKER_0", "M_SPEAKER_1", "R_SPEAKER_0", "R_SPEAKER_1"])
        XCTAssertEqual(
            rows.filter { $0.topCandidates == nil }.map(\.label).sorted(), ["M_SPEAKER_1", "R_SPEAKER_1"],
        )
    }

    /// Their row has no suggestion, so in the dialog an empty field is not a
    /// declined one, also after typing in it. The name typed for one is sent.
    func testTheDialogSendsTheirNameAndLeavesAnEmptyOneOut() async throws {
        let setup = try await makeJobAwaitingNaming(tracks: Self.oneShortAnswerPerTrack())
        var answer: PipelineQueue.SpeakerNamingResult?
        let dialog = try SpeakerNamingView(
            data: XCTUnwrap(setup.queue.speakerNamingData(forJobID: setup.jobID)), gracePeriod: 0,
        ) { answer = $0 }
        for (label, name) in [("R_SPEAKER_1", "Speaker B"), ("M_SPEAKER_1", "Speaker C"), ("M_SPEAKER_1", "")] {
            try dialog.inspect().find(viewWithAccessibilityIdentifier: A11yID.speakerName(label)).textField().setInput(name)
        }
        try dialog.inspect().find(button: "Confirm").tap()

        guard case let .confirmed(names) = answer else {
            XCTFail("no confirm: \(String(describing: answer))")
            return
        }
        XCTAssertEqual(names, ["R_SPEAKER_1": "Speaker B"])
        XCTAssertNil(setup.queue.completeSpeakerNaming(jobID: setup.jobID, result: .confirmed(names)))
        await waitFor(setup.queue.jobs.first?.state == .done, timeout: regressionCeiling)
        let transcript = try transcript(of: setup)
        XCTAssertTrue(transcript.contains("Speaker B: far end yes"), transcript)
        XCTAssertTrue(transcript.contains("M_SPEAKER_1: microphone yes"), transcript)
    }

    // MARK: - The participant pre-fill

    /// With 3 s of speech they count as an unnamed voice: the name left over
    /// could be theirs, so the other unnamed voice does not get it.
    func testTheLeftOverParticipantIsNotGivenAwayBesideThem() async throws {
        let setup = try await makeRosterJob(unnamedVoice: 5, withoutEmbedding: 3.5)
        let expected = ["SPEAKER_0": "Speaker A", "SPEAKER_1": "SPEAKER_1", "SPEAKER_2": "SPEAKER_2"]
        XCTAssertEqual(setup.queue.speakerNamingDataByJob[setup.jobID]?.mapping, expected)

        try await rerun(setup)
        XCTAssertEqual(setup.queue.speakerNamingDataByJob[setup.jobID]?.mapping, expected)
    }

    /// A shorter one is ignored, as any short unnamed voice is, so the voice
    /// that was compared still gets the name left over.
    func testAShortOneDoesNotKeepTheParticipantFromAComparedVoice() async throws {
        let setup = try await makeRosterJob(unnamedVoice: 5, withoutEmbedding: 2)
        let expected = ["SPEAKER_0": "Speaker A", "SPEAKER_1": "Speaker B", "SPEAKER_2": "SPEAKER_2"]
        XCTAssertEqual(setup.queue.speakerNamingDataByJob[setup.jobID]?.mapping, expected)

        try await rerun(setup)
        XCTAssertEqual(setup.queue.speakerNamingDataByJob[setup.jobID]?.mapping, expected)
    }

    /// They never get the name themselves, though they are the only ones
    /// unnamed: nothing compared their voice. The pre-fill reaches transcript
    /// and notes unseen when the wait for names runs out.
    func testTheyAreNotGivenTheLeftOverParticipantWhenTheWaitRunsOut() async throws {
        let setup = try await makeRosterJob(unnamedVoice: nil, withoutEmbedding: 3.5)
        let expected = ["SPEAKER_0": "Speaker A", "SPEAKER_2": "SPEAKER_2"]
        XCTAssertEqual(setup.queue.speakerNamingDataByJob[setup.jobID]?.mapping, expected)
        try await rerun(setup)
        XCTAssertEqual(setup.queue.speakerNamingDataByJob[setup.jobID]?.mapping, expected)

        setup.queue.cleanupStalePending(maxAge: 0)
        await waitFor(setup.queue.jobs.first?.state == .done, timeout: regressionCeiling)

        let transcript = try transcript(of: setup)
        XCTAssertTrue(transcript.contains("SPEAKER_2: a line of their own"), transcript)
        XCTAssertFalse(transcript.contains("Speaker B"), transcript)
        let notes = try XCTUnwrap(setup.notes.capturedTranscript)
        XCTAssertFalse(notes.contains("Speaker B"), notes)
    }

    // MARK: - Helpers

    /// A job whose roster names two people. `SPEAKER_0` matches the first,
    /// `SPEAKER_1` speaks for `unnamedVoice` seconds and matches nobody, and
    /// `SPEAKER_2` has `withoutEmbedding` seconds and no embedding.
    private func makeRosterJob(unnamedVoice: TimeInterval?, withoutEmbedding: TimeInterval) async throws -> Setup {
        var segments: [SpeechProcessing.DiarizationResult.Segment] = [
            .init(start: 0, end: 5, speaker: "SPEAKER_0"),
            .init(start: 10, end: 10 + withoutEmbedding, speaker: "SPEAKER_2"),
        ]
        var times = ["SPEAKER_0": 5, "SPEAKER_2": withoutEmbedding]
        var embeddings: [String: [Float]] = ["SPEAKER_0": [1, 0, 0]]
        if let unnamedVoice {
            segments.append(.init(start: 5, end: 5 + unnamedVoice, speaker: "SPEAKER_1"))
            times["SPEAKER_1"] = unnamedVoice
            embeddings["SPEAKER_1"] = [0, 1, 0]
        }
        return try await makeJobAwaitingNaming(
            tracks: [.init(segments: segments, speakingTimes: times, autoNames: [:], embeddings: embeddings)],
            participants: ["Speaker A", "Speaker B"],
        ) { matcher in
            _ = matcher.updateDB(
                mapping: ["SPEAKER_0": "Speaker A"], embeddings: ["SPEAKER_0": [1, 0, 0]],
                speakingTimes: ["SPEAKER_0": 60],
            )
        }
    }

    private struct Setup {
        let queue: PipelineQueue
        let jobID: UUID
        let speakersDB: URL
        let log: RecognitionStatsLog
        let notes: MockProtocolGen
    }

    private func rerun(_ setup: Setup) async throws {
        XCTAssertNil(setup.queue.completeSpeakerNaming(jobID: setup.jobID, result: .rerun(.auto)))
        for task in try XCTUnwrap(setup.queue.naming.lateWork[setup.jobID]?.values) {
            await task.value
        }
        XCTAssertNil(setup.queue.lateRerunFailure(forJobID: setup.jobID), "test premise: the re-run worked")
    }

    /// A dual-source job when `tracks` holds the app's and the microphone's
    /// diarization, a single-source one when it holds one.
    private func makeJobAwaitingNaming(
        tracks: [SpeechProcessing.DiarizationResult], participants: [String] = [],
        enroll: (SpeakerMatcher) -> Void = { _ in },
    ) async throws -> Setup {
        let dir = try makeTempDirectory(prefix: "speaker_without_embedding")
        let speakersDB = dir.appendingPathComponent("speakers.json")
        let log = RecognitionStatsLog(path: dir.appendingPathComponent("recognition_log.jsonl"))
        enroll(SpeakerMatcher(dbPath: speakersDB))
        let diarizer = MockDiarization()
        diarizer.mode = .nemotron
        // In every run the app track comes first, then the microphone's.
        diarizer.onRun = { call in diarizer.resultToReturn = tracks[(call - 1) % tracks.count] }
        let notes = MockProtocolGen()
        let engine = MockEngine()
        engine.segmentsToReturn = [
            TimestampedSegment(start: 0, end: 5, text: "Hello"),
            TimestampedSegment(start: 10, end: 12, text: "a line of their own"),
        ]
        engine.segmentsByPathSuffix = [
            "app_16k.wav": [
                TimestampedSegment(start: 0, end: 4.8, text: "far end line"),
                TimestampedSegment(start: 4.85, end: 5.15, text: "far end yes"),
            ],
            "mic_16k.wav": [
                TimestampedSegment(start: 4.85, end: 5.15, text: "microphone yes"),
                TimestampedSegment(start: 6, end: 10, text: "microphone line"),
            ],
        ]
        let queue = PipelineQueue(
            engine: engine, diarizationFactory: { diarizer }, protocolGeneratorFactory: { notes },
            outputDir: dir, logDir: dir, stagingDir: dir.appendingPathComponent("staging"),
            diarizeEnabled: true, speakerMatcherFactory: { SpeakerMatcher(dbPath: speakersDB) },
            recognitionStatsLog: log, inFlightRuns: InFlightRunRegistry(),
        )
        let job = try PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: createTestAudioFile(in: dir),
            appPath: tracks.count == 2 ? createTestAudioFile(in: dir) : nil,
            micPath: tracks.count == 2 ? createTestAudioFile(in: dir) : nil, micDelay: 0,
            participants: participants,
        )
        queue.enqueue(job)
        await queue.awaitProcessing()
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise")
        return Setup(queue: queue, jobID: job.id, speakersDB: speakersDB, log: log, notes: notes)
    }

    private func assertBothAreThere(_ setup: Setup, line: UInt = #line) throws {
        let shown = try XCTUnwrap(setup.queue.speakerNamingDataByJob[setup.jobID], line: line)
        XCTAssertEqual(
            shown.mapping,
            Dictionary(uniqueKeysWithValues: ["R_SPEAKER_0", "R_SPEAKER_1", "M_SPEAKER_0", "M_SPEAKER_1"].map { ($0, $0) }),
            line: line,
        )
        let transcript = try transcript(of: setup)
        XCTAssertTrue(transcript.contains("R_SPEAKER_1: far end yes"), transcript, line: line)
        XCTAssertTrue(transcript.contains("M_SPEAKER_1: microphone yes"), transcript, line: line)
    }

    private func transcript(of setup: Setup) throws -> String {
        try String(contentsOf: XCTUnwrap(setup.queue.jobs.first?.transcriptPath), encoding: .utf8)
    }
}
