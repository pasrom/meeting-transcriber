@testable import Core
import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import WhisperKit
import XCTest

/// A picker code its engine does not know fails silently: WhisperKit decodes
/// with a wrong language token, the others fall back to detection.
@MainActor
final class PickerLanguageCodeTests: XCTestCase {
    func testEveryPickerCodeIsInItsEnginesOwnTable() {
        let tables: [(engine: String, codes: [String], known: Set<String>)] = [
            ("WhisperKit", PickerLanguages.whisperKit.map(\.code), Set(Constants.languages.values)),
            ("Parakeet", PickerLanguages.parakeet.map(\.code), Set(Language.allCases.map(\.rawValue))),
            ("Cohere", PickerLanguages.cohere.map(\.code), Set(CohereAsrConfig.Language.allCases.map(\.rawValue))),
        ]
        XCTAssertEqual(tables.count, TranscriptionEngineSetting.allCases.count, "an engine has no language check")
        for table in tables {
            XCTAssertEqual(Set(table.codes).subtracting(table.known), [""], table.engine)
        }
    }

    // MARK: - Stored choice

    func testAStoredFilipinoChoiceMovesToWhispersCode() throws {
        let suite = "PickerLanguageCodeTests-\(UUID().uuidString)"
        defer { DefaultsSuite.remove(suite) }
        let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
        defaults.set("fil", forKey: "whisperLanguage")

        XCTAssertEqual(AppSettings(defaults: defaults).whisperLanguage, "tl")
    }

    // MARK: - Codes only some models know

    /// The vocabulary of the models before large-v3 has no Cantonese; they
    /// learned it as Chinese.
    func testCantoneseIsChineseForAModelWithoutIt() async throws {
        let large = try await decodedLanguage("yue", vocabulary: ["en", "zh", "yue"])
        let small = try await decodedLanguage("yue", vocabulary: ["en", "zh"])

        XCTAssertEqual(large, .init(language: "yue", detect: false))
        XCTAssertEqual(small, .init(language: "zh", detect: false))
    }

    func testACodeTheModelDoesNotKnowIsLeftToDetection() async throws {
        let options = try await decodedLanguage("xx", vocabulary: ["en", "de"])

        XCTAssertEqual(options, .init(language: nil, detect: true))
    }

    /// Such a model takes no language token and its detection throws.
    func testAnEnglishOnlyModelIsNotSentToDetection() async throws {
        let options = try await decodedLanguage("de", vocabulary: [], isMultilingual: false)

        XCTAssertEqual(options, .init(language: "de", detect: false))
    }

    /// Live captions ask for every short piece they decode.
    func testAMissingCodeIsReportedOncePerModelAndCode() async throws {
        let engine = WhisperKitEngine()
        engine.language = "yue"
        engine.installDecodingClientForTesting(LanguageCapturingClient(vocabulary: ["zh"], isMultilingual: true))
        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertFalse(engine.isNewLanguageGap("yue"), "the decode has reported it")
        XCTAssertTrue(engine.isNewLanguageGap("xx"))
        engine.modelVariant = "openai_whisper-small"
        XCTAssertTrue(engine.isNewLanguageGap("yue"))
    }

    // MARK: - Helpers

    private struct DecodedLanguage: Equatable {
        let language: String?
        let detect: Bool
    }

    /// What both decode paths hand to WhisperKit, which must agree.
    private func decodedLanguage(
        _ language: String, vocabulary: [String], isMultilingual: Bool = true,
    ) async throws -> DecodedLanguage {
        let client = LanguageCapturingClient(vocabulary: vocabulary, isMultilingual: isMultilingual)
        let engine = WhisperKitEngine()
        engine.language = language
        engine.installDecodingClientForTesting(client)
        _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/empty.wav"))
        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(client.options.count, 2)
        let seen = client.options.map { DecodedLanguage(language: $0.language, detect: $0.detectLanguage) }
        XCTAssertEqual(seen.first, seen.last)
        return try XCTUnwrap(seen.first)
    }
}

private final class LanguageCapturingClient: WhisperDecodingClient {
    let tokenizer: (any WhisperTokenizer)?
    let isMultilingual: Bool
    private(set) var options: [DecodingOptions] = []

    init(vocabulary: [String], isMultilingual: Bool) {
        tokenizer = LanguageTokenizer(languages: vocabulary)
        self.isMultilingual = isMultilingual
    }

    func transcribeFile(
        audioPaths _: [String], decodeOptions: DecodingOptions, callback _: TranscriptionCallback,
    ) -> [Result<[TranscriptionResult], any Error>] {
        options.append(decodeOptions)
        return [.success([])]
    }

    func transcribeSamples(_: [Float], decodeOptions: DecodingOptions) -> [TranscriptionResult] {
        options.append(decodeOptions)
        return []
    }

    func languageLogProbabilities(samples _: [Float]) -> [String: Float] {
        [:]
    }
}

/// Like the real tokenizer, an unknown name becomes the unknown token, whose
/// id reads back as another name.
private final class LanguageTokenizer: WhisperTokenizer {
    private static let unknown = "<|endoftext|>"
    private let names: [String]
    let allLanguageTokens: Set<Int> = []
    let specialTokens = SpecialTokens(
        endToken: 0, englishToken: 1, noSpeechToken: 502, noTimestampsToken: 503, specialTokenBegin: 0,
        startOfPreviousToken: 504, startOfTranscriptToken: 505, timeTokenBegin: 506, transcribeToken: 507,
        translateToken: 508, whitespaceToken: 509,
    )

    init(languages: [String]) {
        names = [Self.unknown] + languages.map { "<|\($0)|>" }
    }

    func encode(text _: String) -> [Int] {
        []
    }

    func decode(tokens _: [Int]) -> String {
        ""
    }

    func convertTokenToId(_ token: String) -> Int? {
        names.firstIndex(of: token) ?? 0
    }

    func convertIdToToken(_ id: Int) -> String? {
        names.indices.contains(id) ? names[id] : nil
    }

    func splitToWordTokens(tokenIds _: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        ([], [])
    }
}
