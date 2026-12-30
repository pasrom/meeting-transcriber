@testable import Audio
import Foundation
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import WhisperKit
import XCTest

/// A WhisperKit failure reaches the caller as an error, not as an empty
/// transcript, and a cancelled decode as `CancellationError`.
@MainActor
final class WhisperKitTranscriptionFailureTests: XCTestCase {
    private let audioPath = URL(fileURLWithPath: "/tmp/whisperkit-failure-test.wav")

    // MARK: - Result-to-segments mapping (pure)

    func testFailureIsThrownWithTheDecodersMessage() {
        let result: Result<[TranscriptionResult], any Error> =
            .failure(WhisperError.decodingFailed("logits were NaN"))

        XCTAssertThrowsError(try WhisperKitEngine.segments(from: result)) { error in
            XCTAssertFalse(error is CancellationError, "a real failure was reported as a cancellation")
            XCTAssertEqual(
                error.localizedDescription,
                "WhisperKit transcription failed: logits were NaN",
            )
        }
    }

    func testCancellationErrorIsRethrownAsCancellation() {
        let result: Result<[TranscriptionResult], any Error> = .failure(CancellationError())

        XCTAssertThrowsError(try WhisperKitEngine.segments(from: result)) { error in
            XCTAssertTrue(error is CancellationError, "got \(error) instead of CancellationError")
        }
    }

    func testMissingResultIsAFailureNotAnEmptyTranscript() {
        XCTAssertThrowsError(try WhisperKitEngine.segments(from: nil)) { error in
            XCTAssertFalse(error is CancellationError)
            XCTAssertTrue(error.localizedDescription.hasPrefix("WhisperKit transcription failed"))
        }
    }

    func testSuccessWithoutSpeechStaysEmpty() throws {
        XCTAssertTrue(try WhisperKitEngine.segments(from: .success([])).isEmpty)
        XCTAssertTrue(
            try WhisperKitEngine.segments(from: .success([Self.result(segments: [])])).isEmpty,
        )
    }

    func testSuccessMapsSegmentsAndDropsRepeats() throws {
        let result = Self.result(segments: [
            TranscriptionSegment(start: 0, end: 2, text: "<|0.00|> Hello<|2.00|>"),
            TranscriptionSegment(start: 2, end: 4, text: " Hello"),
            TranscriptionSegment(start: 4, end: 6, text: " "),
            TranscriptionSegment(start: 6, end: 8, text: " World"),
        ])

        let segments = try WhisperKitEngine.segments(from: .success([result]))

        XCTAssertEqual(segments.map(\.text), ["Hello", "World"])
        XCTAssertEqual(segments.map(\.start), [0, 6])
        XCTAssertEqual(segments.map(\.end), [2, 8])
    }

    private func timedSegments(_ text: String, _ words: [(String, Float, Float)]) throws -> [TimestampedSegment] {
        let segment = TranscriptionSegment(
            start: words.first?.1 ?? 0, end: words.last?.2 ?? 0, text: text,
            words: words.map { WordTiming(word: $0.0, tokens: [], start: $0.1, end: $0.2, probability: 1) },
        )
        return try WhisperKitEngine.segments(from: .success([Self.result(segments: [segment])]))
    }

    /// The two "Ja." are exactly a second apart, which `Float` makes a little less.
    func testAPauseBetweenWordsEndsASegment() throws {
        let segments = try timedSegments("<|0.00|> Ja. Ja. Gibt es<|15.50|>", [
            (" Ja", 0.5, 1.08), (".", 1.08, 2.08), (" Ja", 2.08, 2.5), (".", 2.5, 3),
            (" Gibt", 15, 15.25), (" es", 15.25, 15.5),
        ])

        XCTAssertEqual(segments.map(\.text), ["Ja.", "Ja.", "Gibt es"])
        XCTAssertEqual(segments.map(\.start), [0.5, 2.08, 15].map { TimeInterval(Float($0)) })
        XCTAssertEqual(segments.map(\.end), [1.08, 2.5, 15.5].map { TimeInterval(Float($0)) })
    }

    /// After a long silence the first word or two are heard too early, somewhere
    /// in it, and the echo check may not judge them there. A finished sentence or a
    /// longer piece is not taken for one of these.
    func testAWordOrTwoBeforeAPauseInMidSentenceAreAGuess() throws {
        let stray = try timedSegments(" I will do that", [
            (" I", 25.2, 25.5), (" will", 25.5, 26.1), (" do", 29, 29.2), (" that", 29.2, 29.5),
        ])
        let finished = try timedSegments(" Ja, gut", [(" Ja", 2, 2.4), (",", 2.4, 9), (" gut", 9, 9.4)])
        let longer = try timedSegments(" We will do that", [
            (" We", 2, 2.2), (" will", 2.2, 2.4), (" do", 2.4, 2.6), (" that", 9, 9.4),
        ])

        XCTAssertEqual(stray.map(\.text), ["I will", "do that"])
        XCTAssertEqual(stray.map(\.timesEstimated), [true, false])
        XCTAssertEqual(finished.map(\.timesEstimated), [false, false])
        XCTAssertEqual(longer.map(\.timesEstimated), [false, false])
    }

    func testAShorterPauseEndsNoSegment() throws {
        let segments = try timedSegments(" Ja. Ja.", [
            (" Ja", 0.5, 1.08), (".", 1.08, 2.07), (" Ja", 2.07, 2.5), (".", 2.5, 3),
        ])

        XCTAssertEqual(segments.map(\.text), ["Ja. Ja."])
    }

    func testAnOpeningQuoteGoesWithItsWord() throws {
        let segments = try timedSegments(" Ja. \"Gut\"", [
            (" Ja", 0.5, 1), (".", 1, 1.5), (" \"", 1.5, 5), ("Gut", 5, 5.5), ("\"", 5.5, 6),
        ])

        XCTAssertEqual(segments.map(\.text), ["Ja.", "\"Gut\""])
        XCTAssertEqual(segments.map(\.start), [0.5, 5])
    }

    /// Two pieces of one speaker up to `mergeGapThreshold` apart are joined again
    /// with a space, which Chinese and Japanese are written without.
    func testTextWithoutSpacesIsCutOnlyWhereItStaysApart() throws {
        let short = try timedSegments("你好。谢谢", [("你好", 1, 1.5), ("。", 1.5, 3), ("谢谢", 3, 3.5)])
        let long = try timedSegments("你好。谢谢", [("你好", 1, 1.5), ("。", 1.5, 6), ("谢谢", 6, 6.5)])

        XCTAssertEqual(short.map(\.text), ["你好。谢谢"])
        XCTAssertEqual(long.map(\.text), ["你好。", "谢谢"])
    }

    func testAnOpeningMarkWithoutASpaceGoesWithItsWord() throws {
        let segments = try timedSegments("你好「谢谢」", [
            ("你好", 1, 1.5), ("「", 1.5, 6), ("谢谢", 6, 6.5), ("」", 6.5, 7),
        ])

        XCTAssertEqual(segments.map(\.text), ["你好", "「谢谢」"])
    }

    func testAWordWithoutALengthMakesAPieceWithOne() throws {
        let segments = try timedSegments(" Ja. Gut", [(" Ja", 1, 1), (".", 1, 6), (" Gut", 6, 6)])

        XCTAssertEqual(segments.map(\.text), ["Ja.", "Gut"])
        for segment in segments {
            XCTAssertGreaterThan(segment.end, segment.start)
        }
    }

    /// An empty list of words says that the segment was only put in order.
    func testAGuessedPlaceIsAnEstimate() throws {
        let segments = try WhisperKitEngine.segments(from: .success([Self.result(segments: [
            TranscriptionSegment(start: 1, end: 2, text: " Ja", words: []), TranscriptionSegment(start: 2, end: 3, text: " Gut"),
        ])]))

        XCTAssertEqual(segments.map(\.timesEstimated), [true, false])
    }

    func testASegmentWhoseWordsMissSomeOfItsTextStaysWhole() throws {
        let segments = try timedSegments(" Ja - gut", [(" Ja", 2, 2.5), (" gut", 15, 16)])

        XCTAssertEqual(segments.map(\.text), ["Ja - gut"])
        XCTAssertEqual(segments.map(\.start), [2])
        XCTAssertEqual(segments.map(\.end), [16])
    }

    // MARK: - Through the engine, at the decoder seam

    func testEngineThrowsCancellationForACancelledDecode() async {
        let engine = WhisperKitEngine()
        engine.installDecodingClientForTesting(ScriptedWhisperDecodingClient(fileResult: .failure(CancellationError())))

        do {
            _ = try await engine.transcribeSegments(audioPath: audioPath)
            XCTFail("a cancelled decode returned a transcript")
        } catch {
            XCTAssertTrue(error is CancellationError, "got \(error) instead of CancellationError")
        }
    }

    /// Live captions run the same hallucination filter and join what is left.
    func testLiveSamplesAreFilteredAndJoined() async throws {
        let engine = WhisperKitEngine()
        engine.installDecodingClientForTesting(ScriptedWhisperDecodingClient(sampleResults: [
            Self.result(segments: [
                TranscriptionSegment(text: "<|0.00|> Hello"),
                TranscriptionSegment(text: " Hello"),
            ]),
            Self.result(segments: [
                TranscriptionSegment(text: " "),
                TranscriptionSegment(text: " World<|1.00|>"),
            ]),
        ]))

        let text = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(text, "Hello World")
    }

    func testDetectionConvertsTopLogProbabilityToConfidence() throws {
        let result = try XCTUnwrap(WhisperKitEngine.languageDetection(logProbabilities: [
            "en": log(0.9), "de": log(0.1),
        ]))
        XCTAssertEqual(result.language, "en")
        XCTAssertEqual(result.probability, 0.9, accuracy: 0.0001)
        XCTAssertNil(WhisperKitEngine.languageDetection(logProbabilities: [:]))
    }

    func testDetectionLoadsAnUnloadedModelBeforeProbing() async {
        let engine = WhisperKitEngine()
        var downloadAttempts = 0
        engine.installModelSourceForTesting(WhisperKitModelSource(
            locateLocal: { _ in nil },
            download: { _, _ in
                downloadAttempts += 1
                throw URLError(.networkConnectionLost)
            },
            makePipe: { _, _ in throw WhisperError.modelsUnavailable() },
        ))

        do {
            _ = try await engine.detectLanguage(samples: [0])
            XCTFail("A failed model load must prevent detection")
        } catch {
            XCTAssertEqual(engine.modelState, .unloaded)
        }
        XCTAssertEqual(downloadAttempts, 1, "Detection must try to load on first recording")
    }

    func testDetectionReadsTheDecoderLanguageProbabilities() async throws {
        let engine = WhisperKitEngine()
        let client = ScriptedWhisperDecodingClient(languageLogProbabilities: ["en": log(0.2), "id": log(0.8)])
        engine.installDecodingClientForTesting(client)

        let result = try await engine.detectLanguage(samples: [0.5])

        XCTAssertEqual(result?.language, "id")
        XCTAssertEqual(result?.probability ?? 0, 0.8, accuracy: 0.0001)
        XCTAssertEqual(client.detectedSamples, [[0.5]])
        XCTAssertTrue(engine.supportsCaptionLanguageDetection)
    }

    func testEnglishOnlyModelReportsNoDetection() async throws {
        let engine = WhisperKitEngine()
        let client = ScriptedWhisperDecodingClient(isMultilingual: false, languageLogProbabilities: ["en": 0])
        engine.installDecodingClientForTesting(client)

        XCTAssertFalse(engine.supportsCaptionLanguageDetection)
        let result = try await engine.detectLanguage(samples: [0.5])
        XCTAssertNil(result)
        XCTAssertTrue(client.detectedSamples.isEmpty, "WhisperKit throws for an English-only model")
    }

    func testReleasedEnglishOnlyModelStillReportsNoDetection() {
        let engine = WhisperKitEngine()
        engine.installDecodingClientForTesting(ScriptedWhisperDecodingClient(isMultilingual: false, languageLogProbabilities: [:]))
        engine.releaseModel()
        engine.installDecodingClientForTesting(nil)
        XCTAssertFalse(engine.supportsCaptionLanguageDetection, "an idle unload must not flip the footnote")
        engine.applyModelVariant("openai_whisper-small")
        XCTAssertTrue(engine.supportsCaptionLanguageDetection, "another model is not known yet")
    }

    func testOtherEnginesDefaultToUnsupportedDetection() {
        let engine = MockStreamingEngine()
        XCTAssertFalse(engine.supportsCaptionLanguageDetection)
        let result = engine.detectLanguage(samples: [0])
        XCTAssertNil(result)
    }

    func testStringSamplesKeepConfiguredLanguageAndSingleDecode() async throws {
        let engine = WhisperKitEngine()
        engine.language = "de"
        let client = ScriptedWhisperDecodingClient(sampleResults: [
            Self.result(segments: [TranscriptionSegment(text: "<|de|> Hallo")], language: "de"),
        ])
        engine.installDecodingClientForTesting(client)

        let text = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(text, "Hallo")
        XCTAssertEqual(client.sampleCallCount, 1)
        XCTAssertEqual(client.sampleOptions?.language, "de")
        XCTAssertEqual(client.sampleOptions?.detectLanguage, false)
    }

    // MARK: - Through the pipeline

    /// The user-facing point of the change: a job whose transcription failed
    /// says why, instead of claiming the recording was silent.
    func testPipelineJobCarriesTheWhisperKitFailure() async throws {
        let tmpDir = try makeTempDirectory(prefix: "whisperkit_failure_test")
        let engine = WhisperKitEngine()
        engine.installDecodingClientForTesting(
            ScriptedWhisperDecodingClient(fileResult: .failure(WhisperError.modelsUnavailable("encoder missing"))),
        )
        let queue = PipelineQueue(
            engine: engine,
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: tmpDir,
            logDir: tmpDir,
            stagingDir: tmpDir,
            diarizeEnabled: false,
            micLabel: "Me",
        )
        let mix = tmpDir.appendingPathComponent("mix.wav")
        try AudioMixer.saveWAV(samples: .shortestForWhisperKit, sampleRate: 16000, url: mix)
        let job = PipelineJob(
            meetingTitle: "Failing Call", appName: "Teams",
            mixPath: mix, appPath: nil, micPath: nil, micDelay: 0,
        )

        queue.enqueue(job)
        await queue.awaitProcessing()

        let failed = try XCTUnwrap(queue.jobs.first { $0.id == job.id })
        XCTAssertEqual(failed.state, .error)
        XCTAssertEqual(failed.error, "WhisperKit transcription failed: encoder missing")
    }

    private static func result(segments: [TranscriptionSegment], language: String = "en") -> TranscriptionResult {
        TranscriptionResult(
            text: segments.map(\.text).joined(),
            segments: segments,
            language: language,
            timings: TranscriptionTimings(),
        )
    }
}

/// Answers every file decode with one canned result.
@MainActor
private final class ScriptedWhisperDecodingClient: WhisperDecodingClient {
    let tokenizer: (any WhisperTokenizer)? = nil
    private let fileResult: Result<[TranscriptionResult], any Error>
    private let sampleResults: [TranscriptionResult]
    private(set) var sampleCallCount = 0
    private(set) var sampleOptions: DecodingOptions?
    let isMultilingual: Bool
    private let languageLogProbabilities: [String: Float]
    private(set) var detectedSamples: [[Float]] = []

    init(
        fileResult: Result<[TranscriptionResult], any Error> = .success([]),
        sampleResults: [TranscriptionResult] = [],
        isMultilingual: Bool = true,
        languageLogProbabilities: [String: Float] = [:],
    ) {
        self.fileResult = fileResult
        self.sampleResults = sampleResults
        self.isMultilingual = isMultilingual
        self.languageLogProbabilities = languageLogProbabilities
    }

    func languageLogProbabilities(samples: [Float]) -> [String: Float] {
        detectedSamples.append(samples)
        return languageLogProbabilities
    }

    func transcribeFile(
        audioPaths _: [String],
        decodeOptions _: DecodingOptions,
        callback _: TranscriptionCallback,
    ) -> [Result<[TranscriptionResult], any Error>] {
        [fileResult]
    }

    func transcribeSamples(_: [Float], decodeOptions: DecodingOptions) -> [TranscriptionResult] {
        sampleCallCount += 1
        sampleOptions = decodeOptions
        return sampleResults
    }
}
