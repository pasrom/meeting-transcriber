@testable import Audio
import AudioTapLib
import AVFoundation
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// A track whose every sample is exactly zero did not record a quiet room, it
/// recorded nothing: the app audio permission is missing, or a device
/// delivered zeros. The job says so, whatever the later stages make of it.
@MainActor
final class DigitalSilenceWarningTests: XCTestCase {
    private var tmpDir: URL! // swiftlint:disable:this implicitly_unwrapped_optional

    private let appWarning = "The app-audio track holds only digital silence"

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "digital_silence")
    }

    override func tearDown() async throws {
        tmpDir = nil
        try await super.tearDown()
    }

    func testAnAppTrackOfZerosIsNamedOnTheJob() async throws {
        let warnings = try await warnings(app: zeros(), mic: tone())
        XCTAssertEqual(warnings.count, 1, "\(warnings)")
        XCTAssertTrue(warnings.allSatisfy { $0.hasPrefix(appWarning) }, "\(warnings)")
    }

    /// A headset with a noise gate, or its mute button on, can record zeros from
    /// someone who only listens.
    func testAMicrophoneTrackOfZerosGivesNoWarning() async throws {
        let warnings = try await warnings(app: tone(), mic: zeros())
        XCTAssertEqual(warnings, [])
    }

    /// Too short to transcribe, it is dropped, and that is the one warning.
    func testADroppedAppTrackOfZerosIsReportedOnce() async throws {
        let warnings = try await warnings(app: [Float](repeating: 0, count: 100), mic: tone())
        XCTAssertEqual(warnings, [DualTrackViability.micOnly.droppedTrackWarning].compactMap(\.self))
    }

    /// No level decides this: the smallest step a 16-bit file can hold, once
    /// and at the very end, makes it a recording of something.
    func testASingleSmallestSampleIsNotSilence() async throws {
        var samples = zeros()
        samples[samples.count - 1] = 1.0 / 32768
        let warnings = try await warnings(app: samples, mic: samples)
        XCTAssertEqual(warnings, [])
    }

    func testASingleRecordingOfZerosIsNamedOnTheJob() async throws {
        let job = try PipelineJob(
            meetingTitle: "m", appName: "File", mixPath: file(zeros()), appPath: nil, micPath: nil, micDelay: 0,
        )
        let warnings = try await warnings(of: job)
        XCTAssertEqual(warnings, ["This recording holds only digital silence."])
    }

    /// "No microphone": the only track is the app's, so the text names what
    /// keeps an app silent, the permission first of all.
    func testAnAppOnlyRecordingOfZerosNamesThePermission() async throws {
        let job = try PipelineJob(
            meetingTitle: "m", appName: "File", mixPath: file(zeros()), appPath: file(zeros()), micPath: nil, micDelay: 0,
        )
        let warnings = try await warnings(of: job)
        XCTAssertEqual(warnings.count, 1, "\(warnings)")
        XCTAssertTrue(warnings.allSatisfy { $0.hasPrefix(appWarning) }, "\(warnings)")
        XCTAssertTrue(warnings.allSatisfy { $0.contains(SystemSettingsPaths.screenRecording) }, "\(warnings)")
    }

    /// Muting writes zeros on purpose, and the job already says what happened.
    func testAMicrophoneRecordingMutedThroughoutGivesNoWarning() async throws {
        let track = try file(zeros())
        let job = PipelineJob(
            meetingTitle: "m", appName: "Mic", mixPath: track, appPath: nil, micPath: track, micDelay: 0,
            micMuteIntervals: [MicMuteInterval(start: 0, end: 30)],
        )
        let warnings = try await warnings(of: job)
        XCTAssertEqual(warnings, [])
    }

    // MARK: - Reading the file

    func testASignalOnTheSecondChannelIsFound() throws {
        let url = tmpDir.appendingPathComponent("stereo.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0 ..< 4800 {
            channels[0][frame] = 0
            channels[1][frame] = 0.05
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)

        XCTAssertFalse(AudioMixer.isDigitalSilence(at: url))
    }

    func testAnEmptyOrUnreadableFileIsNotCalledSilent() throws {
        let garbage = tmpDir.appendingPathComponent("garbage.wav")
        try Data("not audio".utf8).write(to: garbage)

        XCTAssertFalse(try AudioMixer.isDigitalSilence(at: file([])))
        XCTAssertFalse(AudioMixer.isDigitalSilence(at: garbage))
        XCTAssertFalse(AudioMixer.isDigitalSilence(at: tmpDir.appendingPathComponent("missing.wav")))
    }

    // MARK: - Helpers

    private func zeros() -> [Float] {
        [Float](repeating: 0, count: 30 * AudioConstants.targetSampleRate)
    }

    private func tone() -> [Float] {
        [Float](repeating: 0.05, count: 30 * AudioConstants.targetSampleRate)
    }

    private func file(_ samples: [Float]) throws -> URL {
        let url = tmpDir.appendingPathComponent("\(UUID().uuidString).wav")
        try AudioMixer.saveWAV(samples: samples, sampleRate: AudioConstants.targetSampleRate, url: url)
        return url
    }

    private func warnings(app: [Float], mic: [Float]) async throws -> [String] {
        let job = try PipelineJob(
            meetingTitle: "m", appName: "File", mixPath: nil,
            appPath: file(app), micPath: file(mic), micDelay: 0,
        )
        return try await warnings(of: job)
    }

    private func warnings(of job: PipelineJob) async throws -> [String] {
        let queue = PipelineQueue(
            engine: EngineWithAFloor(), diarizationFactory: { MockDiarization() }, protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: tmpDir, logDir: tmpDir, stagingDir: tmpDir.appendingPathComponent("staging"),
            diarizeEnabled: false, echoDedupEnabled: switchedOff,
        )
        queue.enqueue(job)
        await queue.processNext()
        return try XCTUnwrap(queue.job(withID: job.id)).warnings
    }
}

/// Refuses tracks under 0.3 s, as Parakeet does.
@MainActor
private final class EngineWithAFloor: TranscribingEngine {
    let modelState = EngineModelState.loaded
    let downloadProgress = 1.0
    let transcriptionProgress = 1.0
    let minimumAudioFrames = 4800

    func loadModel() {}

    func transcribeSegments(audioPath _: URL, choices _: TranscriptionChoices) -> [TimestampedSegment] {
        [TimestampedSegment(start: 0, end: 2, text: "Hello")]
    }
}
