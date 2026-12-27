@testable import Audio
import AVFoundation
@testable import MeetingTranscriber
import XCTest

/// Screen recordings can hold several audio tracks. Every way a file is read
/// takes the first one, which is what the warning on the job says.
final class AudioTrackSelectionTests: XCTestCase {
    private static let firstTone = 440.0
    private static let secondTone = 880.0

    func testEveryNativeReaderTakesTheFirstTrack() async throws {
        let movie = try await makeTwoTrackMovie()

        let direct = try await AudioMixer.loadAudioAsFloat32(url: movie)
        assertFirstTone(direct.samples, rate: direct.sampleRate)
        let rescued = try await AudioMixer.loadAudioFromAVAsset(url: movie)
        assertFirstTone(rescued.samples, rate: rescued.sampleRate)

        let streamed = movie.deletingLastPathComponent().appendingPathComponent("streamed.wav")
        try await AudioMixer.streamResampleFile(from: movie, to: streamed, targetRate: 16000, sourceChannelCount: 1)
        try assertFirstTone(AudioMixer.loadAudioFileAsFloat32(url: streamed), rate: 16000)
    }

    /// Left to itself, ffmpeg takes the track marked as default.
    func testFFmpegTakesTheFirstTrackAlsoWhenAnotherIsTheDefault() async throws {
        try requireFFmpeg()
        let mkv = try await makeTwoTrackMKV()

        let (samples, rate) = try await AudioMixer.loadAudioAsFloat32(url: mkv)

        assertFirstTone(samples, rate: rate)
    }

    func testTheTracksOfAFileAreCounted() async throws {
        let movie = try await makeTwoTrackMovie()
        let fromMovie = await AudioMixer.audioTrackCount(of: movie, ffmpegBinary: nil)
        let fromSingle = await AudioMixer.audioTrackCount(of: fixtureURL("two_speakers_de.mp4"), ffmpegBinary: nil)
        XCTAssertEqual(fromMovie, 2)
        XCTAssertEqual(fromSingle, 1)

        try requireFFmpeg()
        let fromMKV = try await AudioMixer.audioTrackCount(of: makeTwoTrackMKV())
        let fromSingleMKV = await AudioMixer.audioTrackCount(of: fixtureURL("two_speakers_de.mkv"))
        XCTAssertEqual(fromMKV, 2)
        XCTAssertEqual(fromSingleMKV, 1)
    }

    func testOnlyAudioStreamsOfTheInputAreCounted() {
        let list = """
        Input #0, matroska,webm, from 'Audio: call.mkv':
          Stream #0:0(eng): Video: h264 (High), yuv420p, 1920x1080
          Stream #0:1(eng): Audio: aac (LC), 48000 Hz, stereo, fltp (default)
              title           : Audio: desktop
          Stream #0:2[0x3](deu): Audio: aac (LC), 48000 Hz, mono, fltp
        At least one output file must be specified
        """
        XCTAssertEqual(FFmpegHelper.audioTrackCount(inStreamList: list), 2)
        XCTAssertNil(FFmpegHelper.audioTrackCount(inStreamList: "call.mkv: Invalid data found"))
    }

    // MARK: - Helpers

    private func assertFirstTone(_ samples: [Float], rate: Int, line: UInt = #line) {
        let crossings = zip(samples, samples.dropFirst()).count { ($0 < 0) != ($1 < 0) }
        let tone = Double(crossings) / 2 / (Double(samples.count) / Double(rate))
        XCTAssertEqual(tone, Self.firstTone, accuracy: 20, line: line)
    }

    private func makeTwoTrackMovie() async throws -> URL {
        try await makeMultiTrackMovie(
            tones: [Self.firstTone, Self.secondTone], in: makeTempDirectory(prefix: "audio-tracks"),
        )
    }

    /// The movie's tracks copied into an MKV whose second track is the default.
    private func makeTwoTrackMKV() async throws -> URL {
        let movie = try await makeTwoTrackMovie()
        let mkv = movie.deletingPathExtension().appendingPathExtension("mkv")
        let ffmpeg = Process()
        ffmpeg.executableURL = try URL(fileURLWithPath: XCTUnwrap(FFmpegHelper.ffmpegPath))
        ffmpeg.arguments = [
            "-loglevel", "error", "-i", movie.path, "-map", "0:a", "-c:a", "pcm_s16le",
            "-disposition:a:0", "0", "-disposition:a:1", "default", mkv.path,
        ]
        ffmpeg.standardInput = FileHandle.nullDevice
        try ffmpeg.run()
        ffmpeg.waitUntilExit()
        XCTAssertEqual(ffmpeg.terminationStatus, 0)
        return mkv
    }
}
