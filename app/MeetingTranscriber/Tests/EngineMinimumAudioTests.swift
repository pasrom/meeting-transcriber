@testable import Audio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import WhisperKit
import XCTest

/// The shortest input an engine will accept, which the pipeline asks for before
/// handing a track over.
///
/// It lives on the engine rather than in the pipeline because it is not one
/// number. FluidAudio refuses anything under 300 ms and says so; WhisperKit
/// takes any length but invents text for short silence. A pipeline-wide
/// number would drop a track one engine transcribes well, or hand another
/// engine one it cannot.
@MainActor
final class EngineMinimumAudioTests: XCTestCase {
    /// A stand-in for any backend that has published no floor of its own.
    private final class FloorlessEngine: TranscribingEngine {
        var modelState: EngineModelState = .loaded
        var downloadProgress: Double = 1
        var transcriptionProgress: Double = 1
        func loadModel() {}
        func transcribeSegments(audioPath _: URL, choices _: TranscriptionChoices) -> [TimestampedSegment] {
            []
        }
    }

    func testAnEngineWithNoFloorOfItsOwnStillRejectsATrackWithNoFrames() {
        XCTAssertEqual(
            FloorlessEngine().minimumAudioFrames, 1,
            "the only floor true for every backend: no frames means nothing to transcribe",
        )
    }

    func testParakeetPublishesTheFloorItActuallyEnforces() {
        XCTAssertEqual(
            ParakeetEngine().minimumAudioFrames, 4800,
            "300 ms at 16 kHz, the threshold FluidAudio throws below",
        )
    }

    /// The app's choice, not a limit of WhisperKit, which decodes shorter audio
    /// since 1.2.0. Short speech comes out right, but half a second of silence
    /// comes back as "Vielen Dank.", and the engine cannot tell which it got.
    func testWhisperKitPublishesItsOneSecondFloor() {
        XCTAssertEqual(WhisperKitEngine().minimumAudioFrames, 16001)
    }

    /// Live captions send the first partial after about half a second. Below the
    /// floor nothing may reach the decoder, which would guess at a word, or
    /// invent one for silence, and the overlay would show it.
    func testWhisperKitDecodesNoLiveSamplesBelowItsFloor() async throws {
        let (engine, decoder) = makeWhisperKitEngine()

        let short = try await engine.transcribeSamples([Float](repeating: 0, count: engine.minimumAudioFrames - 1))
        XCTAssertEqual(short, "")
        XCTAssertEqual(decoder.decodedSamples, 0)

        let long = try await engine.transcribeSamples(.shortestForWhisperKit)
        XCTAssertEqual(long, "Vielen Dank.")
        XCTAssertEqual(decoder.decodedSamples, 1)
    }

    /// The same floor for a file. The pipeline asks for it for the two tracks
    /// of a recording, not for a single file such as an import.
    func testWhisperKitDecodesNoFileBelowItsFloor() async throws {
        let (engine, decoder) = makeWhisperKitEngine()
        let folder = try makeTempDirectory(prefix: "wk-floor")
        let short = folder.appendingPathComponent("short.wav")
        let long = folder.appendingPathComponent("long.wav")
        try AudioMixer.saveWAV(samples: [Float](repeating: 0, count: engine.minimumAudioFrames - 1), sampleRate: 16000, url: short)
        try AudioMixer.saveWAV(samples: .shortestForWhisperKit, sampleRate: 16000, url: long)

        let none = try await engine.transcribeSegments(audioPath: short)
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(decoder.decodedFiles, 0)

        let some = try await engine.transcribeSegments(audioPath: long)
        XCTAssertEqual(some.map(\.text), ["Vielen Dank."])
        XCTAssertEqual(decoder.decodedFiles, 1)
    }

    private func makeWhisperKitEngine() -> (WhisperKitEngine, InventingDecoder) {
        let engine = WhisperKitEngine()
        let decoder = InventingDecoder()
        engine.installDecodingClientForTesting(decoder)
        return (engine, decoder)
    }

    /// The point of the whole arrangement: the same recording is judged by the
    /// engine that will transcribe it, not by a constant the pipeline picked.
    func testAShortButRealTrackSurvivesUnderAnEngineWithNoFloor() {
        let shortTrack = 4000 // a quarter second at 16 kHz
        XCTAssertEqual(
            DualTrackViability.resolve(
                appFrames: 160_000, micFrames: shortTrack,
                minimumFrames: FloorlessEngine().minimumAudioFrames,
            ),
            .both,
        )
        XCTAssertEqual(
            DualTrackViability.resolve(
                appFrames: 160_000, micFrames: shortTrack,
                minimumFrames: ParakeetEngine().minimumAudioFrames,
            ),
            .appOnly,
        )
    }
}

@MainActor
extension [Float] {
    /// The shortest buffer `WhisperKitEngine` hands to its decoder.
    static var shortestForWhisperKit: [Float] {
        [Float](repeating: 0, count: WhisperKitEngine().minimumAudioFrames)
    }
}

/// Answers every input the way WhisperKit 1.2.0 answers half a second of silence.
private final class InventingDecoder: WhisperDecodingClient {
    private(set) var decodedFiles = 0
    private(set) var decodedSamples = 0
    let tokenizer: (any WhisperTokenizer)? = nil
    let isMultilingual = true

    private let results = [TranscriptionResult(
        text: "Vielen Dank.", segments: [TranscriptionSegment(end: 30, text: "Vielen Dank.")], language: "de", timings: TranscriptionTimings(),
    )]

    func transcribeFile(
        audioPaths _: [String], decodeOptions _: DecodingOptions, callback _: TranscriptionCallback,
    ) -> [Result<[TranscriptionResult], any Error>] {
        decodedFiles += 1
        return [.success(results)]
    }

    func transcribeSamples(_: [Float], decodeOptions _: DecodingOptions) -> [TranscriptionResult] {
        decodedSamples += 1
        return results
    }

    func languageLogProbabilities(samples _: [Float]) -> [String: Float] {
        [:]
    }
}
