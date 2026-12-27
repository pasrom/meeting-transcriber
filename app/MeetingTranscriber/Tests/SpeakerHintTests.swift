@testable import Audio
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// Whether the meeting-notes prompt explains the speaker labels: exactly when
/// the transcript it is sent with has them.
@MainActor
final class SpeakerHintTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var dir: URL!

    override func setUp() async throws {
        try await super.setUp()
        dir = try makeTempDirectory(prefix: "speaker_hint")
    }

    override func tearDown() async throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
        try await super.tearDown()
    }

    // MARK: - Through the pipeline

    func testADiarizedMeetingGetsTheHint() async throws {
        let generator = try await run(text: "Hello everyone", diarize: true)
        XCTAssertEqual(generator.capturedTranscript, "[00:00] SPEAKER_00: Hello everyone")
        XCTAssertTrue(try XCTUnwrap(generator.capturedDiarized))
    }

    /// The text looks like a label on every line; the segments know better.
    func testAnUndiarizedMeetingWhoseTextLooksLabelledGetsNoHint() async throws {
        let generator = try await run(text: "Agenda: the budget", diarize: false)
        XCTAssertEqual(generator.capturedTranscript, "[00:00] Agenda: the budget")
        XCTAssertFalse(try XCTUnwrap(generator.capturedDiarized))
    }

    func testTwoTracksWithoutDiarizationGetTheHint() async throws {
        let generator = try await run(text: "Hello everyone", diarize: false, twoTracks: true)
        XCTAssertTrue(try XCTUnwrap(generator.capturedTranscript).contains("] Remote: Hello everyone"))
        XCTAssertTrue(try XCTUnwrap(generator.capturedDiarized))
    }

    /// The first pass can leave the transcript without labels; a re-run from
    /// the naming dialog then writes them.
    func testALateRerunThatRewritesTheTranscriptRecordsItsSpeakers() async throws {
        let tracks = try makeTracks()
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello everyone")]
        let generator = MockProtocolGen()
        let queue = makeQueue(engine: engine, generator: generator, diarize: true)
        var answers: [PipelineQueue.SpeakerNamingResult] = [.rerun(.exactly(2)), .confirmed(["SPEAKER_00": "Speaker A"])]
        queue.speakerNamingHandler = { [weak queue] _ in
            if answers.count == 2 { queue?.jobs[0].transcriptHasSpeakers = false }
            return answers.removeFirst()
        }
        var job = makeJob(mix: tracks[0])
        job.autoSkipNaming = false
        queue.enqueue(job)
        await queue.awaitProcessing()
        await waitFor(queue.jobs.first?.state == .done, timeout: .seconds(10))

        XCTAssertEqual(answers.count, 0, "test premise: re-run, then confirmed")
        XCTAssertEqual(generator.capturedTranscript, "[00:00] Speaker A: Hello everyone")
        XCTAssertTrue(try XCTUnwrap(generator.capturedDiarized))
    }

    func testTheRecordOutlivesARelaunch() throws {
        var job = makeJob()
        job.transcriptHasSpeakers = false
        let restored = try JSONDecoder().decode(PipelineJob.self, from: JSONEncoder().encode(job))
        XCTAssertFalse(try XCTUnwrap(restored.transcriptHasSpeakers))
    }

    // MARK: - A transcript without its segments

    func testAPickedTranscriptWithLabelsGetsTheHint() async throws {
        let transcript = [
            TimestampedSegment(start: 0, end: 5, text: "Good morning.", speaker: "Speaker A"),
            TimestampedSegment(start: 5, end: 9, text: "[Music]\n[Music]", speaker: "Me"),
            TimestampedSegment(start: 3700, end: 3705, text: "Bye.", speaker: "R_SPEAKER_1"),
        ].transcriptText(note: "Only one track", micMuted: [.init(start: 6, end: 7)])
        let diarized = try await diarizedForPickedTranscript(transcript)
        XCTAssertTrue(diarized, "no hint for:\n\(transcript)")
    }

    func testAPickedTranscriptWithoutLabelsGetsNoHint() async throws {
        for texts in [["[Music]", "Good morning."], ["Agenda: the budget", "Good morning."], []] {
            let transcript = texts.enumerated().map { index, text in
                TimestampedSegment(start: Double(index), end: Double(index + 1), text: text)
            }.transcriptText(note: "Only one track", micMuted: [])
            let diarized = try await diarizedForPickedTranscript(transcript)
            XCTAssertFalse(diarized, "a hint for:\n\(transcript)")
        }
    }

    func testAPickedTranscriptWithNamesOfSeveralWordsGetsTheHint() async throws {
        let transcript = "[00:00] Speaker A from Sales: Good morning.\n[00:05] Dr. Speaker B: Hello: again."
        let diarized = try await diarizedForPickedTranscript(transcript)
        XCTAssertTrue(diarized)
    }

    func testASpokenColonFarIntoTheOnlyLineIsNoLabel() async throws {
        for line in ["[00:00] So what we agreed last week was: wait.", "[00:00] \(String(repeating: "a", count: 41)): wait."] {
            let diarized = try await diarizedForPickedTranscript(line)
            XCTAssertFalse(diarized, "a hint for:\n\(line)")
        }
    }

    /// With the lines not told apart, only the first one would be looked at.
    func testAPickedTranscriptWithWindowsLineEndsIsReadLineByLine() async throws {
        let unlabelled = try await diarizedForPickedTranscript("[00:00] Agenda: the budget\r\n[00:05] Good morning.\r\n")
        XCTAssertFalse(unlabelled)
        let labelled = try await diarizedForPickedTranscript("[00:00] Me: Hello.\r\n[00:05] Remote: Good morning.\r\n")
        XCTAssertTrue(labelled)
    }

    // MARK: - The record

    func testALabelOnASuppressedSegmentAloneDoesNotCount() {
        var echo = TimestampedSegment(start: 0, end: 1, text: "Hello", speaker: "Me")
        echo.suppressed = true
        let plain = TimestampedSegment(start: 1, end: 2, text: "Hello")
        XCTAssertFalse([echo, plain].hasSpeakerLabels)
        echo.suppressed = false
        XCTAssertTrue([echo, plain].hasSpeakerLabels)
    }

    /// The retry renders a new transcript, perhaps without diarization.
    func testARetryForgetsTheRecord() {
        var job = makeJob()
        job.transcriptHasSpeakers = true
        job.prepareForRetry()
        XCTAssertNil(job.transcriptHasSpeakers)
    }

    // MARK: - Helpers

    private func diarizedForPickedTranscript(_ transcript: String) async throws -> Bool {
        let file = dir.appendingPathComponent("\(UUID().uuidString).txt")
        try transcript.write(to: file, atomically: true, encoding: .utf8)
        let generator = MockProtocolGen()
        let queue = makeQueue(engine: MockEngine(), generator: generator, diarize: false)
        queue.enqueueNotes(fromTranscripts: [file])
        await queue.awaitProcessing()
        return try XCTUnwrap(generator.capturedDiarized)
    }

    private func run(text: String, diarize: Bool, twoTracks: Bool = false) async throws -> MockProtocolGen {
        let tracks = try makeTracks()
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: text)]
        let generator = MockProtocolGen()
        let queue = makeQueue(engine: engine, generator: generator, diarize: diarize)
        queue.enqueue(makeJob(mix: tracks[0], app: twoTracks ? tracks[1] : nil, mic: twoTracks ? tracks[2] : nil))
        await queue.awaitProcessing()
        return generator
    }

    private func makeTracks() throws -> [URL] {
        try ["mix", "app", "mic"].map { track in
            let url = dir.appendingPathComponent("audio_\(track).wav")
            try AudioMixer.saveWAV(samples: [Float](repeating: 0.1, count: 16000 * 6), sampleRate: 16000, url: url)
            return url
        }
    }

    private func makeJob(mix: URL? = nil, app: URL? = nil, mic: URL? = nil) -> PipelineJob {
        PipelineJob(
            meetingTitle: "Sync", appName: "Teams", mixPath: mix, appPath: app, micPath: mic, micDelay: 0, autoSkipNaming: true,
        )
    }

    private func makeQueue(engine: MockEngine, generator: MockProtocolGen, diarize: Bool) -> PipelineQueue {
        let diarization = MockDiarization()
        // With an embedding, so that there is a voice to name.
        diarization.resultToReturn = DiarizationResult(
            segments: [.init(start: 0, end: 5, speaker: "SPEAKER_00")], speakingTimes: ["SPEAKER_00": 5],
            autoNames: [:], embeddings: ["SPEAKER_00": [1, 0, 0]],
        )
        return PipelineQueue(
            engine: engine, diarizationFactory: { diarization }, protocolGeneratorFactory: { generator },
            outputDir: dir, logDir: dir, diarizeEnabled: diarize, micLabel: "Me", inFlightRuns: InFlightRunRegistry(),
        )
    }
}
