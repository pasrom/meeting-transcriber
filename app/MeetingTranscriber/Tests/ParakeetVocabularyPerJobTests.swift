import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Which vocabulary Parakeet rescores a track with when the choice changes, a
/// file goes missing or captions run in between. The CTC
/// models are replaced by boosters that note the terms they were made from.
@MainActor
final class ParakeetVocabularyPerJobTests: XCTestCase {
    private var prepared: [[String]] = []
    private var rescored: [[String]] = []
    func testTheNextJobIsRescoredWithItsOwnVocabulary() async throws {
        let engine = makeEngine()
        let first = try choices("Northstar")
        let second = try choices("Mikael")

        try await transcribe(engine, first)
        // Settings reach the engine during the first job; its second track must not see them.
        engine.customVocabularyPath = second.customVocabularyPath
        try await transcribe(engine, first)
        try await transcribe(engine, engine.transcriptionChoices)

        XCTAssertEqual(rescored, [["Northstar"], ["Northstar"], ["Mikael"]])
        XCTAssertEqual(prepared, [["Northstar"], ["Mikael"]])
    }

    func testAJobWithoutVocabularyIsNotRescoredWithTheOneBefore() async throws {
        let engine = makeEngine()

        try await transcribe(engine, choices("Northstar"))
        try await transcribe(engine, TranscriptionChoices())

        XCTAssertEqual(rescored, [["Northstar"]])
    }

    func testAnUnreadableFileGivesATranscriptWithoutVocabulary() async throws {
        let engine = makeEngine()
        let missing = try makeTempDirectory(prefix: "vocabulary").appendingPathComponent("terms.txt")

        try await transcribe(engine, choices("Northstar"))
        try await transcribe(engine, TranscriptionChoices(customVocabularyPath: missing.path))
        XCTAssertEqual(rescored, [["Northstar"]])

        try "Mikael\n".write(to: missing, atomically: true, encoding: .utf8)
        try await transcribe(engine, TranscriptionChoices(customVocabularyPath: missing.path))
        XCTAssertEqual(rescored, [["Northstar"], ["Mikael"]])
    }

    func testCaptionsBetweenTwoTracksLeaveTheVocabularyAlone() async throws {
        let engine = makeEngine()
        let choices = try choices("Northstar")
        let other = try self.choices("Mikael")

        try await transcribe(engine, choices)
        engine.customVocabularyPath = other.customVocabularyPath
        _ = try await engine.transcribeSamples([0])
        try await transcribe(engine, choices)

        XCTAssertEqual(rescored, [["Northstar"], ["Northstar"]])
        XCTAssertEqual(prepared, [["Northstar"]])
    }

    func testAReleaseDuringADecodeTakesNoVocabularyFromIt() async throws {
        let engine = makeEngine { $0.releaseModel() }

        try await transcribe(engine, choices("Northstar"))

        XCTAssertEqual(rescored, [["Northstar"]])
    }

    // MARK: - Helpers

    private func makeEngine(duringDecode: @escaping @MainActor (ParakeetEngine) -> Void = { _ in }) -> ParakeetEngine {
        let engine = ParakeetEngine()
        engine.installVocabularyBoosterForTesting { [self] terms in
            prepared.append(terms)
            return ParakeetVocabularyBooster { [self] _, _, _ in
                rescored.append(terms)
                return nil
            }
        }
        engine.installTranscriptionForTesting(
            file: { [weak engine] _, _ in
                if let engine { duringDecode(engine) }
                return ASRResult(
                    text: "text", confidence: 1, duration: 1, processingTime: 0.01,
                    tokenTimings: [TokenTiming(token: " text", tokenId: 0, startTime: 0, endTime: 1, confidence: 1)],
                )
            },
            samples: { _ in ASRResult(text: "", confidence: 1, duration: 1, processingTime: 0.01) },
        )
        return engine
    }

    private func transcribe(_ engine: ParakeetEngine, _ choices: TranscriptionChoices) async throws {
        let segments = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/input.wav"), choices: choices)
        XCTAssertEqual(segments.map(\.text), ["text"])
    }

    private func choices(_ term: String) throws -> TranscriptionChoices {
        let url = try makeTempDirectory(prefix: "vocabulary").appendingPathComponent("terms.txt")
        try "\(term)\n".write(to: url, atomically: true, encoding: .utf8)
        return TranscriptionChoices(customVocabularyPath: url.path)
    }
}
