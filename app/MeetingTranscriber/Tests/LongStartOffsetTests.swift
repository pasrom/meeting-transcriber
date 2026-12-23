@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// Two tracks that started far apart. The app tap delivers its first buffer
/// only once the app plays something, so a recording started before the call
/// connects has an app track that begins as late as the first sound does.
/// `AudioCaptureResult.micDelay` is microphone minus app: negative there, and
/// positive when the microphone is the late one.
final class LongStartOffsetTests: XCTestCase {
    private let rate = AudioConstants.targetSampleRate
    private let stem = "20260311_140000"

    // MARK: - The recorder

    func testAnAppTrackThatStartsLateIsAlignedWhateverTheGap() throws {
        // A sound at 47 s: 47 s into the microphone track, 2 s into the app's.
        let built = try build(
            app: impulse(at: 2, seconds: 5, level: 1), mic: impulse(at: 47, seconds: 50, level: 0.3), micDelay: -45,
        )

        XCTAssertEqual(built.result.micDelay, 0)
        XCTAssertEqual(peakSecond(built.app), 47, accuracy: 0.001)
        XCTAssertEqual(peakSecond(built.mix), 47, accuracy: 0.001)
        XCTAssertEqual(built.mix.count, 50 * rate)
    }

    func testAMicrophoneTrackThatStartsLateIsAlignedWhateverTheGap() throws {
        // The other way round, and the microphone track is shorter than the
        // gap in front of it.
        let built = try build(
            app: impulse(at: 47, seconds: 50, level: 0.3), mic: impulse(at: 2, seconds: 5, level: 1), micDelay: 45,
        )

        XCTAssertEqual(built.result.micDelay, 45, "the transcript merge shifts the microphone by this")
        XCTAssertEqual(peakSecond(built.app), 47, accuracy: 0.001)
        XCTAssertEqual(peakSecond(built.mix), 47, accuracy: 0.001)
        XCTAssertEqual(built.mix.count, 50 * rate)
    }

    func testAnOffsetTheTracksHaveNoRoomForIsRefused() throws {
        // Issue #99: a first-frame time overwritten in mid-recording. Both
        // tracks span the whole minute, so neither can have started 50 s late,
        // and padding for it would make the mix 110 s long.
        for bogus in [-50.0, 50, -7200, 7200] {
            let built = try build(
                app: impulse(at: 10, seconds: 60, level: 1), mic: impulse(at: 10, seconds: 60, level: 0.3), micDelay: bogus,
            )
            XCTAssertEqual(built.result.micDelay, 0, "\(bogus)")
            XCTAssertEqual(built.app.count, 60 * rate, "\(bogus)")
            XCTAssertEqual(built.mix.count, 60 * rate, "\(bogus)")
        }
    }

    // MARK: - Echo

    /// The microphone hears the far end 100 ms after the app plays it, from
    /// second 0 of `far` on; `appStart` and `micStart` are when the tracks
    /// begin. The segment is one the far end speaks through.
    @MainActor
    private func assertEchoIsFound(appStart: Int, micStart: Int, padApp: Bool, line: UInt = #line) async throws {
        let dir = try makeTempDirectory(prefix: "long_offset_echo")
        let speech = EchoTestAudio.speechLike(seconds: 60, seed: 5)
        let callStart = max(appStart, micStart)
        let lead = [Float](repeating: 0, count: (callStart - appStart) * rate)
        let app = (padApp ? [Float](repeating: 0, count: appStart * rate) : lead) + speech
        // A room is never digitally silent, unlike the padding.
        let mic = (0 ..< (callStart - micStart) * rate).map { $0.isMultiple(of: 2) ? Float(0.001) : -0.001 }
            + EchoTestAudio.bleed(speech, delayMs: 100, gain: 0.3)
        let appURL = dir.appendingPathComponent("app.wav")
        let micURL = dir.appendingPathComponent("mic.wav")
        try AudioMixer.saveWAV(samples: app, sampleRate: rate, url: appURL)
        try AudioMixer.saveWAV(samples: mic, sampleRate: rate, url: micURL)
        let micDelay = TimeInterval(micStart - (padApp ? 0 : appStart))
        let queue = PipelineQueue(logDir: dir, stagingDir: dir)

        let analysis = await queue.measureEchoBleed(jobID: UUID(), appURL: appURL, micURL: micURL, micDelay: micDelay)
        let start = TimeInterval(callStart - micStart)
        let verdicts = await queue.classifyMicEcho(
            remedy: .transcriptDedup, analysis: analysis, tracks: (app: appURL, mic: micURL, micDelay: micDelay),
            micSegments: [TimestampedSegment(start: start + 20, end: start + 23, text: "far end")],
        )

        XCTAssertEqual(analysis.verdict, .affected, line: line)
        XCTAssertGreaterThanOrEqual(analysis.windowScores.count(where: \.isHot), 4, line: line)
        XCTAssertEqual(verdicts, [.echoOnly], line: line)
    }

    /// The usual case: the recorder has put silence in front of the late app
    /// track, more of it than the analysis reads.
    @MainActor
    func testEchoIsFoundBehindTheSilenceInFrontOfALateAppTrack() async throws {
        try await assertEchoIsFound(appStart: 630, micStart: 0, padApp: true)
    }

    /// Tracks as they came, with the offset still to be applied.
    @MainActor
    func testEchoIsFoundBetweenTracksThatStartFarApart() async throws {
        try await assertEchoIsFound(appStart: 0, micStart: 45, padApp: false)
        try await assertEchoIsFound(appStart: 45, micStart: 0, padApp: false)
    }

    // MARK: - Helpers

    private func build(
        app: [Float], mic: [Float], micDelay: TimeInterval,
    ) throws -> (result: RecordingResult, app: [Float], mix: [Float]) {
        let dir = try makeTempDirectory(prefix: "long_offset")
        let appTmp = dir.appendingPathComponent("\(stem)_app_raw.tmp")
        try writeRawFloat32(app, to: appTmp)
        let micWav = dir.appendingPathComponent("\(stem)_mic.wav")
        try AudioMixer.saveWAV(samples: mic, sampleRate: rate, url: micWav)
        let result = try DualSourceRecorder.buildRecording(
            from: AudioCaptureResult(
                appAudioFileURL: appTmp, micAudioFileURL: micWav,
                actualSampleRate: rate, actualChannels: 1, micDelay: micDelay,
            ),
            recordingsDir: dir, timestamp: stem, recordingStartDate: Date(timeIntervalSince1970: 1000),
            format: CaptureFormat(requestedChannels: 2, requestedRate: 48000, targetRate: rate),
        )
        return try (
            result, AudioMixer.loadAudioFileAsFloat32(url: XCTUnwrap(result.appPath)),
            AudioMixer.loadAudioFileAsFloat32(url: result.mixPath),
        )
    }

    private func impulse(at second: Int, seconds: Int, level: Float) -> [Float] {
        var track = [Float](repeating: 0, count: seconds * rate)
        track[second * rate] = level
        return track
    }

    private func peakSecond(_ track: [Float]) -> Double {
        let peak = track.indices.max { abs(track[$0]) < abs(track[$1]) } ?? 0
        return Double(peak) / Double(rate)
    }
}
