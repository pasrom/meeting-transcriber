@testable import Core
import Foundation
@testable import MeetingTranscriber
@testable import SpeechProcessing
import WhisperKit
import XCTest

// swiftlint:disable discouraged_optional_collection

@MainActor
final class WhisperKitVocabularyFlowTests: XCTestCase {
    func testDisabledVocabularyPromptSkipsFileAccessForBothWhisperKitFlows() async throws {
        let vocabularyFile = try makeVocabularyFile(contents: "Northstar\n")
        defer { try? FileManager.default.removeItem(at: vocabularyFile) }

        let loader = VocabularyTermsLoaderSpy()
        let client = CapturingWhisperDecodingClient()
        let engine = WhisperKitEngine()
        engine.customVocabularyPath = vocabularyFile.path
        engine.installVocabularyTermsLoaderForTesting { _, _ in
            loader.loadCount += 1
            return .loaded(["Northstar"])
        }
        engine.installDecodingClientForTesting(client)

        _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/empty.wav"))
        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(loader.loadCount, 0)
        XCTAssertEqual(client.filePrompts, [.noPrompt])
        XCTAssertEqual(client.samplePrompts, [.noPrompt])
    }

    func testEnabledVocabularyPromptTokensReachBothWhisperKitFlows() async throws {
        let vocabularyFile = try makeVocabularyFile(contents: "Northstar\n")
        defer { try? FileManager.default.removeItem(at: vocabularyFile) }

        let client = CapturingWhisperDecodingClient()
        let engine = WhisperKitEngine()
        engine.customVocabularyPath = vocabularyFile.path
        engine.vocabularyPromptEnabled = true
        engine.installDecodingClientForTesting(client)

        _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/empty.wav"))
        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(client.filePrompts, [.tokens([101, 102])])
        XCTAssertEqual(client.samplePrompts, [.tokens([101, 102])])
    }

    /// The option makes WhisperKit drop segments and skip audio
    /// (`WordTimedSegmentSeeker`), so neither path may set it.
    func testDecodingDoesNotAskWhisperKitForWordTimes() async throws {
        let client = CapturingWhisperDecodingClient()
        let engine = WhisperKitEngine()
        engine.installDecodingClientForTesting(client)

        let missing = try makeTempDirectory(prefix: "whisperkit_word_times").appendingPathComponent("missing.wav")
        _ = try await engine.transcribeSegments(audioPath: missing)
        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(client.fileWordTimestamps, [false])
        XCTAssertEqual(client.sampleWordTimestamps, [false])
    }

    /// A caption is one line without times, and aligning each costs time.
    func testOnlyTheWordsOfAFileAreTimed() async throws {
        let client = CapturingWhisperDecodingClient()
        let engine = WhisperKitEngine()
        engine.installDecodingClientForTesting(client)

        let missing = try makeTempDirectory(prefix: "whisperkit_word_times").appendingPathComponent("missing.wav")
        _ = try await engine.transcribeSegments(audioPath: missing)
        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(client.fileTimesOff, [false])
        XCTAssertEqual(client.sampleTimesOff, [true])
    }

    func testSamePathEditAndDeletionDoNotReuseStaleVocabularyTokens() async throws {
        let vocabularyFile = try makeVocabularyFile(contents: "Northstar\n")
        defer { try? FileManager.default.removeItem(at: vocabularyFile) }

        let client = CapturingWhisperDecodingClient()
        let engine = WhisperKitEngine()
        engine.customVocabularyPath = vocabularyFile.path
        engine.vocabularyPromptEnabled = true
        engine.installDecodingClientForTesting(client)

        _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/empty.wav"))
        try "Mikael\n".write(to: vocabularyFile, atomically: true, encoding: .utf8)
        _ = try await engine.transcribeSamples(.shortestForWhisperKit)
        try FileManager.default.removeItem(at: vocabularyFile)
        _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/empty.wav"))

        XCTAssertEqual(client.filePrompts, [.tokens([101, 102]), .noPrompt])
        XCTAssertEqual(client.samplePrompts, [.tokens([103])])
    }

    func testMissingVocabularyFilePassesNoPromptToBothWhisperKitFlows() async throws {
        let missingFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-vocabulary-\(UUID().uuidString).txt")
        let client = CapturingWhisperDecodingClient()
        let engine = WhisperKitEngine()
        engine.customVocabularyPath = missingFile.path
        engine.vocabularyPromptEnabled = true
        engine.installDecodingClientForTesting(client)

        _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/empty.wav"))
        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(client.filePrompts, [.noPrompt])
        XCTAssertEqual(client.samplePrompts, [.noPrompt])
    }

    func testSecurityScopedBookmarkSuppliesVocabularyAfterPathChanges() async throws {
        let vocabularyFile = try makeVocabularyFile(contents: "Northstar\n")
        defer { try? FileManager.default.removeItem(at: vocabularyFile) }

        let client = CapturingWhisperDecodingClient()
        let engine = WhisperKitEngine()
        engine.customVocabularyPath = "/missing/legacy-path.txt"
        engine.customVocabularyBookmark = try vocabularyFile.bookmarkData(options: .withSecurityScope)
        engine.vocabularyPromptEnabled = true
        engine.installDecodingClientForTesting(client)

        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(client.samplePrompts, [.tokens([101, 102])])
    }

    func testUnchangedVocabularyRevisionUsesCachedTokensWithoutReloadingFile() async throws {
        let vocabularyFile = try makeVocabularyFile(contents: "Northstar\n")
        defer { try? FileManager.default.removeItem(at: vocabularyFile) }

        let loader = VocabularyTermsLoaderSpy()
        let client = CapturingWhisperDecodingClient()
        let engine = WhisperKitEngine()
        engine.customVocabularyPath = vocabularyFile.path
        engine.vocabularyPromptEnabled = true
        engine.installVocabularyTermsLoaderForTesting { _, _ in
            loader.loadCount += 1
            return .loaded(["Northstar"])
        }
        engine.installDecodingClientForTesting(client)

        _ = try await engine.transcribeSamples(.shortestForWhisperKit)
        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(loader.loadCount, 1)
        XCTAssertEqual(client.samplePrompts, [.tokens([101, 102]), .tokens([101, 102])])
    }

    func testOversizedVocabularyFilePassesNoPromptAndDoesNotCallLoader() async throws {
        let oversizedContents = String(
            repeating: "x",
            count: WhisperVocabularyPrompt.maximumFileBytes + 1,
        )
        let vocabularyFile = try makeVocabularyFile(contents: oversizedContents)
        defer { try? FileManager.default.removeItem(at: vocabularyFile) }

        let loader = VocabularyTermsLoaderSpy()
        let client = CapturingWhisperDecodingClient()
        let engine = WhisperKitEngine()
        engine.customVocabularyPath = vocabularyFile.path
        engine.vocabularyPromptEnabled = true
        engine.installVocabularyTermsLoaderForTesting { _, _ in
            loader.loadCount += 1
            return .loaded(["Northstar"])
        }
        engine.installDecodingClientForTesting(client)

        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(loader.loadCount, 0)
        XCTAssertEqual(client.samplePrompts, [.noPrompt])
    }

    func testUnavailableRevisionIsCachedWithoutReloadingTerms() async throws {
        let vocabularyFile = try makeVocabularyFile(contents: "Northstar\n")
        defer { try? FileManager.default.removeItem(at: vocabularyFile) }

        let loader = VocabularyTermsLoaderSpy()
        let client = CapturingWhisperDecodingClient()
        let engine = WhisperKitEngine()
        engine.customVocabularyPath = vocabularyFile.path
        engine.vocabularyPromptEnabled = true
        engine.installVocabularyTermsLoaderForTesting { _, _ in
            loader.loadCount += 1
            return .unavailable
        }
        engine.installDecodingClientForTesting(client)

        _ = try await engine.transcribeSamples(.shortestForWhisperKit)
        _ = try await engine.transcribeSamples(.shortestForWhisperKit)

        XCTAssertEqual(loader.loadCount, 1)
        XCTAssertEqual(client.samplePrompts, [.noPrompt, .noPrompt])
    }

    private func makeVocabularyFile(contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocabulary-\(UUID().uuidString).txt")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

@MainActor
final class CapturingWhisperDecodingClient: WhisperDecodingClient {
    let tokenizer: (any WhisperTokenizer)? = VocabularyTestTokenizer()
    private(set) var filePrompts: [PromptObservation] = []
    private(set) var fileLanguages: [String?] = []
    private(set) var samplePrompts: [PromptObservation] = []
    private(set) var sampleLanguages: [String?] = []
    private(set) var fileWordTimestamps: [Bool] = []
    private(set) var sampleWordTimestamps: [Bool] = []
    private(set) var fileTimesOff: [Bool] = []
    private(set) var sampleTimesOff: [Bool] = []
    /// Runs after a file was handed over, as a change in Settings during its decode.
    var onFile: () -> Void = {}

    func transcribeFile(
        audioPaths _: [String],
        decodeOptions: DecodingOptions,
        callback _: TranscriptionCallback,
    ) -> [Result<[TranscriptionResult], any Error>] {
        filePrompts.append(PromptObservation(decodeOptions.promptTokens))
        fileLanguages.append(decodeOptions.language)
        fileWordTimestamps.append(decodeOptions.wordTimestamps)
        fileTimesOff.append(WordTimedSegmentSeeker.isOff)
        onFile()
        return [.success([])]
    }

    func transcribeSamples(
        _: [Float],
        decodeOptions: DecodingOptions,
    ) -> [TranscriptionResult] {
        samplePrompts.append(PromptObservation(decodeOptions.promptTokens))
        sampleLanguages.append(decodeOptions.language)
        sampleWordTimestamps.append(decodeOptions.wordTimestamps)
        sampleTimesOff.append(WordTimedSegmentSeeker.isOff)
        return []
    }

    let isMultilingual = true

    func languageLogProbabilities(samples _: [Float]) -> [String: Float] {
        [:]
    }
}

enum PromptObservation: Equatable {
    case noPrompt
    case tokens([Int])

    init(_ tokens: [Int]?) {
        self = tokens.map(Self.tokens) ?? .noPrompt
    }
}

@MainActor
private final class VocabularyTermsLoaderSpy {
    var loadCount = 0
}

private final class VocabularyTestTokenizer: WhisperTokenizer {
    let specialTokens = SpecialTokens(
        endToken: 500,
        englishToken: 501,
        noSpeechToken: 502,
        noTimestampsToken: 503,
        specialTokenBegin: 500,
        startOfPreviousToken: 504,
        startOfTranscriptToken: 505,
        timeTokenBegin: 506,
        transcribeToken: 507,
        translateToken: 508,
        whitespaceToken: 509,
    )
    let allLanguageTokens: Set<Int> = []
    /// The languages of the model; the engine leaves any other to its detection.
    private let languageTokens = ["<|de|>": 510, "<|en|>": 511]

    func encode(text: String) -> [Int] {
        switch text {
        case " Northstar": [101, 102]
        case " Mikael": [103]
        default: []
        }
    }

    func decode(tokens _: [Int]) -> String {
        ""
    }

    func convertTokenToId(_ token: String) -> Int? {
        languageTokens[token]
    }

    func convertIdToToken(_ id: Int) -> String? {
        languageTokens.first { $0.value == id }?.key
    }

    func splitToWordTokens(tokenIds _: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        ([], [])
    }
}

// swiftlint:enable discouraged_optional_collection
