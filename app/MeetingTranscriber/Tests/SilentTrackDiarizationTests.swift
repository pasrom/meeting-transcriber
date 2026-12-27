@testable import Audio
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// Someone who only listens records a full-length, near-silent microphone
/// track. The diarizer finds no speech in it, which is no failure to report.
@MainActor
final class SilentTrackDiarizationTests: XCTestCase {
    private var tmpDir: URL! // swiftlint:disable:this implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "silent_track")
    }

    override func tearDown() async throws {
        tmpDir = nil
        try await super.tearDown()
    }

    func testAMicrophoneTrackWithoutSpeechGivesNoWarning() async throws {
        let job = try await processed(errors: ["mic_16k.wav": DiarizationError.noSpeech])

        XCTAssertEqual(diarizationWarnings(job), [])
        // Words the engine heard on it keep the track's label.
        let transcript = try transcript(of: job)
        XCTAssertTrue(transcript.contains("] Me:"), transcript)
        XCTAssertTrue(transcript.contains("SPEAKER_0:"), transcript)
    }

    func testAnAppTrackWithoutSpeechGivesNoWarning() async throws {
        let job = try await processed(errors: ["app_16k.wav": DiarizationError.noSpeech])

        XCTAssertEqual(diarizationWarnings(job), [])
        let transcript = try transcript(of: job)
        XCTAssertTrue(transcript.contains("] Remote:"), transcript)
        XCTAssertTrue(transcript.contains("SPEAKER_0:"), transcript)
    }

    func testAnyOtherErrorKeepsItsWarning() async throws {
        let mic = try await processed(errors: ["mic_16k.wav": DiarizationError.notPrepared])
        let app = try await processed(errors: ["app_16k.wav": CocoaError(.fileReadCorruptFile)])

        XCTAssertEqual(
            diarizationWarnings(mic), ["Mic track diarization failed — speaker labels reflect remote audio only"],
        )
        XCTAssertEqual(
            diarizationWarnings(app), ["App track diarization failed — speaker labels reflect local mic only"],
        )
    }

    func testNoSpeechOnEitherTrackGivesNoWarningAndKeepsTheTranscript() async throws {
        let job = try await processed(
            errors: ["app_16k.wav": DiarizationError.noSpeech, "mic_16k.wav": DiarizationError.noSpeech],
        )

        XCTAssertEqual(diarizationWarnings(job), [])
        XCTAssertTrue(try transcript(of: job).contains("Hello"))
    }

    /// Whichever track the real failure is on, it is the one reported.
    func testAFailureNextToATrackWithoutSpeechIsReported() async throws {
        for (silent, failing) in [("app_16k.wav", "mic_16k.wav"), ("mic_16k.wav", "app_16k.wav")] {
            let job = try await processed(
                errors: [silent: DiarizationError.noSpeech, failing: DiarizationError.notPrepared],
            )

            XCTAssertEqual(diarizationWarnings(job), ["Diarization failed — speakers not identified"], failing)
        }
    }

    /// The premise, with the real model: noise at the level of an open
    /// microphone in a quiet room is reported as no speech.
    func testTheOfflineModelFindsNoSpeechInANearSilentTrack() async throws {
        try skipIfCIWithoutE2EOptIn("requires the diarization models")
        let track = tmpDir.appendingPathComponent("quiet.wav")
        let peak = Float(pow(10, -76.0 / 20) * 3.0.squareRoot())
        var state: UInt32 = 1
        let noise = (0 ..< 20 * 16000).map { _ in
            // A fixed linear congruential sequence, so every run gets the same noise.
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state >> 8) / Float(1 << 23) - 1) * peak
        }
        try AudioMixer.saveWAV(samples: noise, sampleRate: 16000, url: track)

        do {
            let result = try await FluidDiarizer().run(audioPath: track, speakers: .auto, meetingTitle: "Quiet")
            XCTFail("found \(result.segments.count) segments in noise")
        } catch {
            XCTAssertTrue(DiarizationError.isNoSpeech(error), "unexpected error: \(error)")
        }
    }

    // MARK: - Helpers

    /// A two-track job whose diarizer throws the given error per track file.
    private func processed(errors: [String: any Error]) async throws -> PipelineJob {
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 0.4, text: "Hello")]
        let queue = PipelineQueue(
            engine: engine,
            diarizationFactory: { PerTrackDiarization(errors: errors) },
            protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: tmpDir.appendingPathComponent("out-\(UUID().uuidString)"),
            logDir: tmpDir,
            diarizeEnabled: true,
        )
        let job = try PipelineJob(
            meetingTitle: "Listening", appName: "Teams", mixPath: nil,
            appPath: createTestAudioFile(in: tmpDir), micPath: createTestAudioFile(in: tmpDir), micDelay: 0,
        )
        queue.enqueue(job)
        await queue.processNext()
        return try XCTUnwrap(queue.jobs.first { $0.id == job.id })
    }

    private func diarizationWarnings(_ job: PipelineJob) -> [String] {
        job.warnings.filter { $0.localizedCaseInsensitiveContains("diarization") }
    }

    private func transcript(of job: PipelineJob) throws -> String {
        try String(contentsOf: XCTUnwrap(job.transcriptPath), encoding: .utf8)
    }
}

private struct PerTrackDiarization: DiarizationProvider, @unchecked Sendable {
    let errors: [String: any Error]
    let isAvailable = true
    let mode = DiarizerMode.offline

    func run(audioPath: URL, speakers _: SpeakerCountRange, meetingTitle _: String) throws -> DiarizationResult {
        if let error = errors[audioPath.lastPathComponent] { throw error }
        return DiarizationResult(
            segments: [.init(start: 0, end: 0.4, speaker: "SPEAKER_0")],
            speakingTimes: ["SPEAKER_0": 0.4], autoNames: [:], embeddings: nil,
        )
    }
}
