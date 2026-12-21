@testable import Audio
@testable import Core
import enum FluidAudio.ModelHub
import enum FluidAudio.ModelNames
import Foundation
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Cohere Transcribe against the real models: speech in German and English,
/// and the silence cases that must produce no text (digital silence, a low
/// noise floor, a muted microphone track) and a long pause that must not make
/// the decoder loop.
///
/// Gated twice: like every model test (`skipIfCIWithoutE2EOptIn`), and on
/// `MEETINGTRANSCRIBER_COHERE_MODELS_DIR`, a folder holding
/// `cohere-transcribe-2.0-nano/q8` and/or `cohere-transcribe-2.0/f16` with the
/// corrected exports. The test never downloads: the full model alone is 4 GB.
/// A variant without every required file is skipped, and FluidAudio's offline
/// mode is on throughout, so a fetch the engine would still start (a bundle
/// without its weights, a partial download) fails the test instead.
@MainActor
final class CohereModelTests: XCTestCase {
    private var wasOffline = false

    override func setUp() async throws {
        try await super.setUp()
        wasOffline = ModelHub.offlineMode
        ModelHub.offlineMode = true
    }

    override func tearDown() async throws {
        ModelHub.offlineMode = wasOffline
        try await super.tearDown()
    }

    private func engine(_ variant: CohereModelVariant) async throws -> CohereEngine {
        try skipIfCIWithoutE2EOptIn("requires the Cohere Transcribe models")
        guard let root = ProcessInfo.processInfo.environment["MEETINGTRANSCRIBER_COHERE_MODELS_DIR"] else {
            throw XCTSkip("set MEETINGTRANSCRIBER_COHERE_MODELS_DIR to run the Cohere model tests")
        }
        let engine = CohereEngine(modelsRoot: URL(fileURLWithPath: root))
        engine.applyVariant(variant)
        let dir = engine.modelDirectory(variant)
        let missing = ModelNames.CohereTranscribe.requiredModelsWithWordTimestamps.filter { name in
            !FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
        }
        try XCTSkipUnless(missing.isEmpty, "no complete \(variant) model under \(root): missing \(missing.sorted())")
        await engine.loadModel()
        XCTAssertEqual(engine.modelState, .loaded, engine.loadFailureReason ?? "")
        return engine
    }

    // MARK: - Speech

    func testGermanTwoSpeakersNano() async throws {
        try await assertGerman(.nano)
    }

    func testGermanTwoSpeakersFull() async throws {
        try await assertGerman(.full)
    }

    func testEnglishAMINano() async throws {
        try await assertEnglish(.nano)
    }

    func testEnglishAMIFull() async throws {
        try await assertEnglish(.full)
    }

    private func assertGerman(_ variant: CohereModelVariant) async throws {
        let engine = try await engine(variant)
        engine.language = "de"

        let segments = try await engine.transcribeSegments(audioPath: fixtureURL())

        report(variant, "two_speakers_de", segments)
        assertWellFormed(segments)
        let text = segments.map(\.text).joined(separator: " ").lowercased()
        let keywords = ["willkommen", "projekt", "status", "entwicklung", "zeitplan"]
        let found = keywords.filter { text.contains($0) }
        XCTAssertGreaterThanOrEqual(found.count, 3, "found \(found) in: \(text)")
    }

    private func assertEnglish(_ variant: CohereModelVariant) async throws {
        let engine = try await engine(variant)
        engine.language = "en"
        let truth = try GroundTruth.load(named: "four_speakers_en_ami")

        let segments = try await engine.transcribeSegments(audioPath: truth.audioURL)

        report(variant, "four_speakers_en_ami", segments)
        assertWellFormed(segments)
        let wer = WERCalculator.wer(reference: truth.text, hypothesis: segments.map(\.text).joined(separator: " "))
        print("COHERE \(variant) four_speakers_en_ami WER \(String(format: "%.3f", wer))")
        // Spontaneous four-speaker speech with crosstalk; the ceiling catches a
        // broken decode, not a quality regression.
        XCTAssertLessThan(wer, 0.5)
    }

    // MARK: - Silence

    func testDigitalSilenceGivesNoText() async throws {
        for variant in CohereModelVariant.allCases {
            let segments = try await transcribe(variant, samples: [Float](repeating: 0, count: 16000 * 30), rate: 16000)
            report(variant, "digital silence 30 s", segments)
            XCTAssertTrue(segments.isEmpty, "\(variant)")
        }
    }

    /// A noise floor at -60 dBFS, about what a quiet room through a laptop
    /// microphone gives.
    func testLowNoiseGivesNoText() async throws {
        for variant in CohereModelVariant.allCases {
            let segments = try await transcribe(variant, samples: Self.noise(seconds: 30, rate: 16000, dbfs: -60), rate: 16000)
            report(variant, "noise -60 dBFS 30 s", segments)
            XCTAssertTrue(segments.isEmpty, "\(variant)")
        }
    }

    /// A muted microphone track as the recorder writes it: 48 kHz, dither-level
    /// noise far under any speech.
    func testAMutedMicTrackGivesNoText() async throws {
        for variant in CohereModelVariant.allCases {
            let segments = try await transcribe(variant, samples: Self.noise(seconds: 30, rate: 48000, dbfs: -90), rate: 48000)
            report(variant, "muted mic 48 kHz 30 s", segments)
            XCTAssertTrue(segments.isEmpty, "\(variant)")
        }
    }

    /// Speech, 90 s of silence, speech: the pause produces no segment, no
    /// segment reaches across it, the text does not repeat itself, and the
    /// text of both stretches is there, judged against each stretch
    /// transcribed alone.
    func testALongPauseDoesNotLoop() async throws {
        // The fixture is 16 kHz mono.
        let speech = try AudioMixer.loadAudioFileAsFloat32(url: fixtureURL())
        let rate = 16000
        let first = Array(speech.prefix(rate * 10))
        let second = Array(speech.dropFirst(rate * 10).prefix(rate * 10))
        let pause = [Float](repeating: 0, count: rate * 90)
        for variant in CohereModelVariant.allCases {
            let alone = try await (
                first: transcribe(variant, samples: first, rate: rate, language: "de"),
                second: transcribe(variant, samples: second, rate: rate, language: "de"),
            )
            let segments = try await transcribe(variant, samples: first + pause + second, rate: rate, language: "de")
            report(variant, "10 s speech + 90 s silence + 10 s speech", segments)
            let firstAlone = alone.first.map(\.text).joined(separator: " ")
            let secondAlone = alone.second.map(\.text).joined(separator: " ")
            XCTAssertEqual(Self.pauseProblems(segments, alone: (firstAlone, secondAlone)), [], "\(variant)")
        }
    }

    /// The check of `testALongPauseDoesNotLoop`, without a model: what it
    /// lets through decides what that test can catch.
    func testThePauseCheckCatchesALostSectionAndASegmentAcrossThePause() {
        let firstSection = TimestampedSegment(start: 0.5, end: 9.5, text: "Willkommen zum Projekt.")
        let secondSection = TimestampedSegment(start: 100.5, end: 109.5, text: "Der Zeitplan steht.")

        let alone = ("Willkommen zum Projekt.", "Der Zeitplan steht.")

        XCTAssertEqual(Self.pauseProblems([firstSection, secondSection], alone: alone), [])
        XCTAssertNotEqual(Self.pauseProblems([firstSection], alone: alone), [], "the second section is gone")
        XCTAssertNotEqual(
            Self.pauseProblems(
                [TimestampedSegment(start: 0.5, end: 109.5, text: "Willkommen zum Projekt. Der Zeitplan steht.")], alone: alone,
            ),
            [], "one segment spans the pause",
        )
        XCTAssertNotEqual(
            Self.pauseProblems([firstSection, TimestampedSegment(start: 40, end: 60, text: "erfunden"), secondSection], alone: alone),
            [], "a segment inside the pause",
        )
        XCTAssertNotEqual(
            Self.pauseProblems([firstSection, TimestampedSegment(start: 100.5, end: 109.5, text: "Untertitel")], alone: alone),
            [], "the second section holds other text than the stretch alone",
        )
    }

    /// What is wrong with the segments of 10 s speech, 90 s silence, 10 s
    /// speech, given each stretch transcribed `alone`. Empty when nothing is.
    /// A stretch counts as kept when at least half the words of its transcript
    /// alone come back in segments within its time.
    private static func pauseProblems(_ segments: [TimestampedSegment], alone: (first: String, second: String)) -> [String] {
        var problems: [String] = []
        if segments.isEmpty { problems.append("no segments") }
        for segment in segments where segment.start > 12 && segment.end < 98 {
            problems.append("segment inside the pause: \(segment)")
        }
        for segment in segments where segment.start < 12 && segment.end > 98 {
            problems.append("segment across the pause: \(segment)")
        }
        let stretches = [
            ("first", alone.first, segments.filter { $0.end <= 12 }),
            ("second", alone.second, segments.filter { $0.start >= 98 }),
        ]
        for (name, reference, inStretch) in stretches {
            let expected = words(reference)
            let found = words(inStretch.map(\.text).joined(separator: " "))
            if expected.isEmpty { problems.append("the \(name) stretch alone gave no text") }
            if 2 * expected.intersection(found).count < expected.count {
                problems.append("the \(name) stretch lost its text: expected \(expected.sorted()), found \(found.sorted())")
            }
        }
        let words = segments.map(\.text).joined(separator: " ").split(separator: " ")
        if words.count >= 120 { problems.append("20 s of speech gave \(words.count) words") }
        if maxRepeatsOfAnyTrigram(words.map(String.init)) > 2 { problems.append("a trigram repeats") }
        return problems
    }

    // MARK: - Helpers

    private func transcribe(
        _ variant: CohereModelVariant, samples: [Float], rate: Int, language: String? = nil,
    ) async throws -> [TimestampedSegment] {
        let engine = try await engine(variant)
        engine.language = language
        let url = try makeTempDirectory(prefix: "cohere-model").appendingPathComponent("audio.wav")
        try AudioMixer.saveWAV(samples: samples, sampleRate: rate, url: url)
        return try await engine.transcribeSegments(audioPath: url)
    }

    private func assertWellFormed(_ segments: [TimestampedSegment]) {
        XCTAssertFalse(segments.isEmpty)
        var previousStart = 0.0
        for segment in segments {
            XCTAssertGreaterThanOrEqual(segment.start, previousStart)
            XCTAssertGreaterThanOrEqual(segment.end, segment.start)
            XCTAssertFalse(segment.text.trimmingCharacters(in: .whitespaces).isEmpty)
            previousStart = segment.start
        }
    }

    private func report(_ variant: CohereModelVariant, _ name: String, _ segments: [TimestampedSegment]) {
        print("COHERE \(variant) \(name): \(segments.count) segments")
        for segment in segments {
            print(String(format: "COHERE   [%7.2f-%7.2f] %@", segment.start, segment.end, segment.text))
        }
    }

    private static func noise(seconds: Int, rate: Int, dbfs: Double) -> [Float] {
        let amplitude = Float(pow(10, dbfs / 20))
        var generator = SystemRandomNumberGenerator()
        return (0 ..< seconds * rate).map { _ in Float.random(in: -amplitude ... amplitude, using: &generator) }
    }

    private static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    private static func maxRepeatsOfAnyTrigram(_ words: [String]) -> Int {
        guard words.count >= 3 else { return 0 }
        var counts: [String: Int] = [:]
        for index in 0 ... words.count - 3 {
            counts[words[index ..< index + 3].joined(separator: " ").lowercased(), default: 0] += 1
        }
        return counts.values.max() ?? 0
    }
}
