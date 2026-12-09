import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

@MainActor
final class ParakeetRescoredTokensTests: XCTestCase {
    // MARK: - Engine

    func testVocabularyReplacementReachesTheSegments() async throws {
        let timings = [
            Self.timing(" We", 0.0, 0.2),
            Self.timing(" use", 0.2, 0.4),
            Self.timing(" Zan", 0.4, 0.6),
            Self.timing("tri", 0.6, 0.8),
            Self.timing("vox.", 0.8, 1.0),
            Self.timing(" It", 1.5, 1.7),
            Self.timing(" works.", 1.7, 2.0),
        ]
        let engine = ParakeetEngine()
        engine.installTranscriptionForTesting(
            file: { _ in
                ASRResult(
                    text: "We use Zantrivox. It works.", confidence: 1, duration: 2,
                    processingTime: 0.01, tokenTimings: timings,
                )
            },
            samples: { _ in ASRResult(text: "", confidence: 1, duration: 0, processingTime: 0) },
        )
        var rescoredTimings: [TokenTiming] = []
        engine.installVocabularyRescoringForTesting { _, timings in
            rescoredTimings = timings
            return ParakeetRescoredTokens.Pass(
                text: "We use Zentrivox. It works.",
                detectedTerms: ["Zentrivox"],
                appliedTerms: ["Zentrivox"],
                replacements: [.init(tokenRange: 2 ..< 5, term: "Zentrivox")],
            )
        }

        let segments = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/input.wav"))

        XCTAssertEqual(rescoredTimings.map(\.token), timings.map(\.token))
        XCTAssertEqual(segments.map(\.text), ["We use Zentrivox.", "It works."])
        XCTAssertEqual(segments.map(\.start), [0.0, 1.5])
        XCTAssertEqual(segments.map(\.end), [1.0, 2.0])
    }

    // MARK: - Token timings

    func testReplacementKeepsTheSpanTimesAndTheOtherTokens() {
        let timings = [
            Self.timing(" Tell", 1.0, 1.2, confidence: 0.9),
            Self.timing("US", 1.2, 1.5, confidence: 0.4),
            Self.timing(" said", 1.5, 1.8),
        ]

        let patched = ParakeetRescoredTokens.applying([.init(tokenRange: 0 ..< 2, term: "Telewest")], to: timings)

        XCTAssertEqual(patched.map(\.token), [" Telewest", " said"])
        XCTAssertEqual(patched[0].startTime, 1.0)
        XCTAssertEqual(patched[0].endTime, 1.5)
        XCTAssertEqual(patched[0].confidence, 0.4)
        XCTAssertEqual(patched[1].startTime, 1.5)
    }

    func testSeveralReplacementsUseIndicesFromTheOriginalTimings() {
        let timings = [" a", " Zan", "vox", " b", " Tell", "US", " c"].enumerated().map { index, token in
            Self.timing(token, Double(index), Double(index + 1))
        }

        let patched = ParakeetRescoredTokens.applying(
            [.init(tokenRange: 1 ..< 3, term: "Zentrivox"), .init(tokenRange: 4 ..< 6, term: "Telewest")],
            to: timings,
        )

        XCTAssertEqual(patched.map(\.token), [" a", " Zentrivox", " b", " Telewest", " c"])
    }

    func testInvalidOrOverlappingRangesAreSkipped() {
        let timings = [" a", " b", " c"].map { Self.timing($0, 0, 1) }

        let patched = ParakeetRescoredTokens.applying(
            [
                .init(tokenRange: 1 ..< 3, term: "X"),
                .init(tokenRange: 0 ..< 2, term: "Overlap"),
                .init(tokenRange: 2 ..< 4, term: "OutOfBounds"),
                .init(tokenRange: 1 ..< 1, term: "Empty"),
            ],
            to: timings,
        )

        XCTAssertEqual(patched.map(\.token), [" a", " X"])
    }

    func testRenderedTokenKeepsSeparatorAndBoundaryPunctuation() {
        XCTAssertEqual(ParakeetRescoredTokens.renderedToken(term: "Zentrivox", replacing: " (Zantrivox),"), " (Zentrivox),")
        XCTAssertEqual(ParakeetRescoredTokens.renderedToken(term: "Zentrivox", replacing: "Zantrivox."), "Zentrivox.")
        XCTAssertEqual(ParakeetRescoredTokens.renderedToken(term: "Acme Inc.", replacing: " acme ink."), " Acme Inc.")
        XCTAssertEqual(ParakeetRescoredTokens.renderedToken(term: "Speakmac", replacing: " Speak Mac?"), " Speakmac?")
        XCTAssertEqual(ParakeetRescoredTokens.renderedToken(term: "Zentrivox", replacing: " ..."), " Zentrivox")
    }

    private static func timing(
        _ token: String, _ start: Double, _ end: Double, confidence: Float = 1,
    ) -> TokenTiming {
        TokenTiming(token: token, tokenId: 0, startTime: start, endTime: end, confidence: confidence)
    }
}
