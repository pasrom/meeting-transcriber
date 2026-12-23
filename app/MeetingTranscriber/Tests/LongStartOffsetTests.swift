@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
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
