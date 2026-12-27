@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// What a re-run from the naming dialog does to the saved transcript, through
/// the queue: the first pass stores the transcript segments, the re-run
/// renders them again.
@MainActor
final class LateRerunTranscriptTests: XCTestCase {
    // MARK: - "Your name" changed while the job waited

    /// A dual-source job waits for names, the user changes "Your name" and
    /// restarts. The stored segments carry the old name, the new queue knows
    /// the microphone by the new one, and the re-run keeps its lines anyway.
    func testARerunAfterANameChangeKeepsTheMicrophoneLines() async throws {
        let dir = try makeTempDirectory(prefix: "late_rerun_transcript")
        let first = makeQueue(in: dir, micLabel: "Speaker A")
        let job = try makeDualSourceJob(in: dir)
        first.enqueue(job)
        await first.awaitProcessing()
        XCTAssertEqual(first.jobs.first?.state, .speakerNamingPending, "test premise")
        await first.awaitSnapshotFlush()

        let restored = makeQueue(in: dir, micLabel: "Speaker B")
        restored.loadSnapshot()
        XCTAssertEqual(restored.jobs.first?.state, .speakerNamingPending, "test premise")
        try await rerun(job.id, in: restored)

        let transcript = try transcript(of: restored)
        XCTAssertTrue(transcript.contains("far end line"), transcript)
        XCTAssertTrue(transcript.contains("microphone line"), "the microphone's line should still be there: \(transcript)")
    }

    /// The same without the restart: the queue lives on while the job waits,
    /// and reads the name anew for each run.
    func testARerunInTheSameQueueAfterANameChangeKeepsTheMicrophoneLines() async throws {
        let dir = try makeTempDirectory(prefix: "late_rerun_transcript")
        var name = "Speaker A"
        let diarizer = Self.diarizer([Self.oneSpeaker])
        diarizer.throwOnPathSuffix = "mic_16k.wav" // the microphone's lines keep the plain name
        let queue = makeQueue(in: dir, liveMicLabel: { name }, diarizer: diarizer)
        let job = try makeDualSourceJob(in: dir)
        queue.enqueue(job)
        await queue.awaitProcessing()
        let before = try transcript(of: queue)
        XCTAssertTrue(before.contains("Speaker A: microphone line"), before)

        name = "Speaker B"
        try await rerun(job.id, in: queue)

        let after = try transcript(of: queue)
        XCTAssertTrue(after.contains("far end line"), after)
        XCTAssertTrue(after.contains("Speaker B: microphone line"), after)
    }

    /// A name changed while the job runs is for the next one.
    func testAJobKeepsTheNameItStartedWith() async throws {
        let dir = try makeTempDirectory(prefix: "late_rerun_transcript")
        var name = "Speaker A"
        let diarizer = Self.diarizer([Self.oneSpeaker])
        diarizer.throwOnPathSuffix = "mic_16k.wav"
        // After the tracks are transcribed, before the transcript is rendered.
        diarizer.onRun = { _ in
            diarizer.resultToReturn = Self.oneSpeaker
            name = "Speaker B"
        }
        let queue = makeQueue(in: dir, liveMicLabel: { name }, diarizer: diarizer)
        try queue.enqueue(makeDualSourceJob(in: dir))
        await queue.awaitProcessing()

        let written = try transcript(of: queue)
        XCTAssertEqual(name, "Speaker B", "test premise: changed during the run")
        XCTAssertTrue(written.contains("Speaker A: microphone line"), written)
    }

    // MARK: - A re-run that cannot change the transcript

    /// The names the dialog shows have to be the ones the transcript carries.
    /// A re-run whose transcript could not be rewritten gives back the naming
    /// from before, so confirming renames the lines the user was shown.
    func testARerunWithoutStoredSegmentsKeepsTheNamingFromBefore() async throws {
        let dir = try makeTempDirectory(prefix: "late_rerun_transcript")
        let (queue, jobID) = try await makeJobWithSwappedRerun(in: dir)
        let before = try transcript(of: queue)
        let slug = try XCTUnwrap(queue.jobs.first?.namingSlug)
        try FileManager.default.removeItem(
            at: dir.appendingPathComponent("recordings/\(slug)\(SpeakerNamingStore.segmentsSuffix)"),
        )

        try await rerun(jobID, in: queue)

        XCTAssertEqual(queue.lateRerunFailure(forJobID: jobID), .rerunFailed)
        XCTAssertEqual(try transcript(of: queue), before)
        let warnings = try XCTUnwrap(queue.jobs.first?.warnings)
        XCTAssertTrue(warnings.contains { $0.contains("no saved transcript segments") }, "\(warnings)")
        try await assertTheNamesFromBeforeStillFit(jobID, in: queue, folder: dir)
    }

    /// The same when the segments are there and the transcript cannot be
    /// written, after which the folder is writable again.
    func testARerunThatCannotWriteTheTranscriptKeepsTheNamingFromBefore() async throws {
        let dir = try makeTempDirectory(prefix: "late_rerun_transcript")
        let (queue, jobID) = try await makeJobWithSwappedRerun(in: dir)
        let before = try transcript(of: queue)
        let folder = try XCTUnwrap(queue.jobs.first?.transcriptPath).deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }

        try await rerun(jobID, in: queue)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)

        XCTAssertEqual(queue.lateRerunFailure(forJobID: jobID), .rerunFailed)
        XCTAssertEqual(try transcript(of: queue), before)
        try await assertTheNamesFromBeforeStillFit(jobID, in: queue, folder: dir)
    }

    /// The naming dialog starts over when its data changes or goes away. A
    /// re-run that worked brings new data; one that failed brings back the same,
    /// so the dialog must have had none in between.
    func testTheDialogHasNoDataWhileARerunRuns() async throws {
        for fails in [false, true] {
            let dir = try makeTempDirectory(prefix: "late_rerun_transcript")
            let (queue, jobID) = try await makeJobWithSwappedRerun(in: dir)
            let before = try XCTUnwrap(queue.speakerNamingData(forJobID: jobID)).revision
            if fails {
                let slug = try XCTUnwrap(queue.jobs.first?.namingSlug)
                try FileManager.default.removeItem(
                    at: dir.appendingPathComponent("recordings/\(slug)\(SpeakerNamingStore.segmentsSuffix)"),
                )
            }

            try await rerun(jobID, in: queue) {
                XCTAssertNil(queue.speakerNamingData(forJobID: jobID), "failing: \(fails)")
            }

            XCTAssertEqual(queue.lateRerunFailure(forJobID: jobID), fails ? .rerunFailed : nil)
            let after = try XCTUnwrap(queue.speakerNamingData(forJobID: jobID)).revision
            XCTAssertEqual(after == before, fails)
        }
    }

    // MARK: - A re-run on tracks without speech

    /// Nothing failed, there is only nobody to name: the dialog says that,
    /// and shows the speakers and the transcript from before.
    func testARerunWithoutSpeechOnEitherTrackKeepsEverythingFromBefore() async throws {
        let dir = try makeTempDirectory(prefix: "late_rerun_transcript")
        let diarizer = QuietDiarizer()
        let queue = makeQueue(in: dir, diarizer: diarizer)
        let job = try makeDualSourceJob(in: dir)
        queue.enqueue(job)
        await queue.awaitProcessing()
        let before = try transcript(of: queue)
        let naming = try XCTUnwrap(queue.speakerNamingDataByJob[job.id])

        diarizer.quietSuffixes = ["_app_16k.wav", "_mic_16k.wav"]
        try await rerun(job.id, in: queue)

        XCTAssertEqual(queue.lateRerunFailure(forJobID: job.id), .rerunFoundNoVoices)
        XCTAssertEqual(try transcript(of: queue), before)
        XCTAssertEqual(queue.speakerNamingDataByJob[job.id]?.mapping, naming.mapping)
        XCTAssertEqual(queue.speakerNamingDataByJob[job.id]?.segments.map(\.speaker), naming.segments.map(\.speaker))
    }

    /// One track without speech is a result like any other: the re-run counts,
    /// the other track gets its speakers, and the quiet one keeps its lines.
    func testARerunWithoutSpeechOnTheMicrophoneKeepsItsLines() async throws {
        let dir = try makeTempDirectory(prefix: "late_rerun_transcript")
        let diarizer = QuietDiarizer()
        let queue = makeQueue(in: dir, diarizer: diarizer)
        let job = try makeDualSourceJob(in: dir)
        queue.enqueue(job)
        await queue.awaitProcessing()

        diarizer.quietSuffixes = ["_mic_16k.wav"]
        try await rerun(job.id, in: queue)

        XCTAssertNil(queue.lateRerunFailure(forJobID: job.id))
        let after = try transcript(of: queue)
        XCTAssertTrue(after.contains("SPEAKER_0: far end line"), after)
        XCTAssertTrue(after.contains("Me: microphone line"), after)
        let warnings = try XCTUnwrap(queue.jobs.first?.warnings)
        XCTAssertFalse(warnings.contains { $0.contains("diarization failed") }, "\(warnings)")
    }

    /// Finds one speaker, except on the tracks it is told are quiet.
    private final class QuietDiarizer: DiarizationProvider, @unchecked Sendable {
        var quietSuffixes: [String] = []
        let isAvailable = true
        let mode = DiarizerMode.offline

        func run(audioPath: URL, speakers _: SpeakerCountRange, meetingTitle _: String) throws -> DiarizationResult {
            if quietSuffixes.contains(where: audioPath.lastPathComponent.hasSuffix) { throw DiarizationError.noSpeech }
            return LateRerunTranscriptTests.oneSpeaker
        }
    }

    /// A single-source job waiting for names, whose re-run gives the two
    /// speakers each other's label. Naming one by the re-run's labels then
    /// renames the other one's line in a transcript that still has the old.
    private func makeJobWithSwappedRerun(in dir: URL) async throws -> (PipelineQueue, UUID) {
        func turns(_ first: String, _ second: String) -> DiarizationResult {
            DiarizationResult(
                segments: [.init(start: 0, end: 5, speaker: first), .init(start: 5, end: 10, speaker: second)],
                speakingTimes: [first: 5, second: 5], autoNames: [:],
                embeddings: [first: [1, 0, 0], second: [0, 1, 0]],
            )
        }
        let queue = makeQueue(
            in: dir, diarizer: Self.diarizer([turns("SPEAKER_0", "SPEAKER_1"), turns("SPEAKER_1", "SPEAKER_0")]),
        )
        let job = try PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: createTestAudioFile(in: dir),
            appPath: nil, micPath: nil, micDelay: 0,
        )
        queue.enqueue(job)
        await queue.awaitProcessing()
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise")
        return (queue, job.id)
    }

    /// The dialog's data says who speaks first, in memory and on disk, and
    /// naming that speaker names the first line.
    private func assertTheNamesFromBeforeStillFit(
        _ jobID: UUID, in queue: PipelineQueue, folder dir: URL,
    ) async throws {
        func firstSpeaker(_ data: PipelineQueue.SpeakerNamingData?) -> String? {
            data?.segments.min { $0.start < $1.start }?.speaker
        }
        let slug = try XCTUnwrap(queue.jobs.first?.namingSlug)
        let first = try XCTUnwrap(firstSpeaker(queue.speakerNamingDataByJob[jobID]))
        XCTAssertEqual(first, "SPEAKER_0", "the dialog should show the speakers from before")
        XCTAssertEqual(
            try firstSpeaker(SpeakerNamingStore(outputDir: dir).load(slug: slug)), "SPEAKER_0",
            "the stored naming should be the one from before",
        )

        XCTAssertNil(queue.completeSpeakerNaming(jobID: jobID, result: .confirmed([first: "Speaker A"])))
        await waitFor(queue.jobs.first?.state == .done, timeout: regressionCeiling)
        let named = try transcript(of: queue)
        XCTAssertTrue(named.contains("Speaker A: first line"), named)
        XCTAssertTrue(named.contains("SPEAKER_1: second line"), named)
    }

    // MARK: - Helpers

    nonisolated private static let oneSpeaker = DiarizationResult(
        segments: [.init(start: 0, end: 10, speaker: "SPEAKER_0")],
        speakingTimes: ["SPEAKER_0": 10], autoNames: [:],
        embeddings: ["SPEAKER_0": [1, 0, 0]],
    )

    /// Hands out `results` in order, one per diarized track, the last one for
    /// every call after that.
    private static func diarizer(_ results: [DiarizationResult]) -> MockDiarization {
        let mock = MockDiarization()
        mock.onRun = { call in
            mock.resultToReturn = results[min(call, results.count) - 1]
        }
        return mock
    }

    /// `liveMicLabel` is read for each run, as the app reads "Your name".
    private func makeQueue(
        in dir: URL, micLabel: String = "Me", liveMicLabel: (() -> String)? = nil,
        diarizer: any DiarizationProvider = LateRerunTranscriptTests.diarizer([oneSpeaker]),
    ) -> PipelineQueue {
        let engine = MockEngine()
        engine.segmentsToReturn = [
            TimestampedSegment(start: 0, end: 5, text: "first line"),
            TimestampedSegment(start: 5, end: 10, text: "second line"),
        ]
        engine.segmentsByPathSuffix = [
            "app_16k.wav": [TimestampedSegment(start: 0, end: 5, text: "far end line")],
            "mic_16k.wav": [TimestampedSegment(start: 5, end: 10, text: "microphone line")],
        ]
        return PipelineQueue(
            engine: engine, diarizationFactory: { diarizer }, protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: dir, logDir: dir, stagingDir: dir.appendingPathComponent("staging"),
            diarizeEnabled: true, micLabel: micLabel,
            processingSettings: liveMicLabel.map { label in
                { JobProcessingSettings(engine: engine, diarizeEnabled: true, speakerRange: .auto, vadConfig: nil, micLabel: label()) }
            },
            inFlightRuns: InFlightRunRegistry(),
        )
    }

    private func makeDualSourceJob(in dir: URL) throws -> PipelineJob {
        try PipelineJob(
            meetingTitle: "Standup", appName: "Teams", mixPath: createTestAudioFile(in: dir),
            appPath: createTestAudioFile(in: dir), micPath: createTestAudioFile(in: dir), micDelay: 0,
        )
    }

    private func rerun(
        _ jobID: UUID, in queue: PipelineQueue, whileRunning check: () -> Void = {},
    ) async throws {
        XCTAssertNil(queue.completeSpeakerNaming(jobID: jobID, result: .rerun(.exactly(2))), "test premise: the re-run started")
        check()
        let tasks = try XCTUnwrap(queue.naming.lateWork[jobID]?.values)
        for task in tasks {
            await task.value
        }
        XCTAssertEqual(queue.jobs.first?.state, .speakerNamingPending, "test premise: the re-run ended")
    }

    private func transcript(of queue: PipelineQueue) throws -> String {
        try String(contentsOf: XCTUnwrap(queue.jobs.first?.transcriptPath), encoding: .utf8)
    }
}
