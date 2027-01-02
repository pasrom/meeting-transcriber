@testable import Audio
import AudioTapLib
import Foundation
import os
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// A meeting of two people with a radio on in the background, in folders of
/// its own, and the queues that work on it one after the other.
@MainActor
final class LeaveVoiceOutFixture {
    static let radio = "SPEAKER_2"
    /// Said by the radio and by nobody else.
    static let radioWords = "traffic jam"

    let root: URL
    let generator = MockProtocolGen()
    let engine = MockEngine()
    let diarization = MockDiarization()
    /// "Save transcript separately".
    var savesTranscript = true
    var usesAITitle = false

    init(root: URL) throws {
        self.root = root
        for folder in [output, log] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        engine.segmentsToReturn = [
            TimestampedSegment(start: 0, end: 4, text: "Hello all"),
            TimestampedSegment(start: 5, end: 9, text: "A traffic jam on the ring road"),
            TimestampedSegment(start: 10, end: 14, text: "Let us start"),
            TimestampedSegment(start: 15, end: 19, text: "Fine with me"),
        ]
        diarization.resultToReturn = DiarizationResult(
            segments: [
                .init(start: 0, end: 4, speaker: "SPEAKER_0"), .init(start: 5, end: 9, speaker: Self.radio),
                .init(start: 10, end: 14, speaker: "SPEAKER_0"), .init(start: 15, end: 19, speaker: "SPEAKER_1"),
            ],
            speakingTimes: ["SPEAKER_0": 8, "SPEAKER_1": 4, Self.radio: 4], autoNames: [:],
            embeddings: ["SPEAKER_0": [1, 0, 0], "SPEAKER_1": [0, 1, 0], Self.radio: [0, 0, 1]],
        )
    }

    var output: URL {
        root.appendingPathComponent("output")
    }

    var log: URL {
        root.appendingPathComponent("log")
    }

    var speakers: SpeakerMatcher {
        SpeakerMatcher(dbPath: root.appendingPathComponent("speakers.json"))
    }

    var recognitionLog: RecognitionStatsLog {
        RecognitionStatsLog(path: root.appendingPathComponent("recognition.jsonl"))
    }

    func makeQueue(
        protocolGenerator: (any ProtocolGenerating)? = nil,
        snapshotWriter: @escaping @Sendable ([PipelineJob], URL) throws -> Void = PipelineSnapshot.save,
        moveArtifact: @escaping (URL, URL) throws -> Void = PipelineQueue.liveMoveArtifact,
        notion: (@MainActor () async -> NotionExportResolution)? = nil,
    ) -> PipelineQueue {
        let speakersDB = root.appendingPathComponent("speakers.json")
        let writer = protocolGenerator ?? generator
        let (savesTranscript, usesAITitle) = (savesTranscript, usesAITitle)
        return PipelineQueue(
            engine: engine, diarizationFactory: { [diarization] in diarization },
            protocolGeneratorFactory: { writer },
            outputDir: output, logDir: log, stagingDir: root.appendingPathComponent("staging"),
            diarizeEnabled: true,
            transcriptOutputOptionsProvider: {
                TranscriptOutputOptions(
                    includeFullTranscriptInProtocol: true, saveRawTranscriptSeparately: savesTranscript,
                    useAITitleForFilenames: usesAITitle, addFrontmatterToNotes: true,
                )
            },
            speakerMatcherFactory: { SpeakerMatcher(dbPath: speakersDB) },
            snapshotWriter: snapshotWriter,
            recognitionStatsLog: recognitionLog, notionExportConfigurationProvider: notion, inFlightRuns: InFlightRunRegistry(), moveArtifact: moveArtifact,
        )
    }

    /// Runs the meeting until it waits for its names.
    func waitingJob(
        in queue: PipelineQueue, dualSource: Bool = false, micMuted: [MicMuteInterval] = [],
    ) async throws -> PipelineJob {
        let mix = try createTestAudioFile(in: root)
        try queue.enqueue(PipelineJob(
            meetingTitle: "Sync", appName: "Teams", mixPath: mix,
            appPath: dualSource ? createTestAudioFile(in: root) : nil,
            micPath: dualSource ? microphoneTrack() : nil,
            micDelay: 0, micMuteIntervals: micMuted,
        ))
        await queue.awaitProcessing()
        let job = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(job.state, .speakerNamingPending, "test premise: it asks for the names")
        return job
    }

    /// Not silent, which a microphone muted for a while must not be either.
    private func microphoneTrack() throws -> URL {
        let url = root.appendingPathComponent("mic.wav")
        let tone = (0 ..< 40 * 16000).map { (index: Int) -> Float in sin(Float(index) * 0.1) * 0.3 }
        try AudioMixer.saveWAV(samples: tone, sampleRate: 16000, url: url)
        return url
    }

    func answer(
        leavingOut voices: Set<String>, of job: PipelineJob, in queue: PipelineQueue, names: [String: String] = [:],
    ) throws -> PipelineQueue.SpeakerNamingResult {
        let data = try XCTUnwrap(queue.naming.speakerNamingDataByJob[job.id])
        return try .leavingOut(XCTUnwrap(LeaveOutAnswer(leavingOut: voices, names: names, of: data)))
    }

    func transcript(of job: PipelineJob) throws -> String {
        try String(contentsOf: XCTUnwrap(job.transcriptPath), encoding: .utf8)
    }

    /// Every text file below the output folder that holds the radio's words.
    func filesWithRadio() -> [String] {
        let files = FileManager.default.enumerator(at: output, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return files.filter { url in
            (try? String(contentsOf: url, encoding: .utf8))?.contains(Self.radioWords) ?? false
        }.map(\.lastPathComponent)
    }
}

/// Turned on by the test, read on the thread that writes the job list.
final class Flag: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    var isSet: Bool {
        state.withLock(\.self)
    }

    func set() {
        state.withLock { $0 = true }
    }
}
