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
        let engine = Self.engine(decoding: "We use Zantrivox. It works.", timings)
        var rescoredTimings: [TokenTiming] = []
        engine.installVocabularyRescoringForTesting { _, timings in
            rescoredTimings = timings
            return try ("We use Zentrivox. It works.", [
                Self.rescoringResult("Zantrivox.", "Zentrivox", wordRange: 2 ..< 3, tokenRange: 2 ..< 5),
            ])
        }

        let segments = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/input.wav"))

        XCTAssertEqual(rescoredTimings.map(\.token), timings.map(\.token))
        XCTAssertEqual(segments.map(\.text), ["We use Zentrivox.", "It works."])
        XCTAssertEqual(segments.map(\.start), [0.0, 1.5])
        XCTAssertEqual(segments.map(\.end), [1.0, 2.0])
    }

    /// The space before "Ö" is a token of its own.
    func testReplacementKeepsTheSpaceOfAStandaloneSpaceToken() async throws {
        let engine = Self.engine(decoding: "Wir nutzen Ölix.", [
            Self.timing(" Wir", 0.0, 0.2),
            Self.timing(" nutzen", 0.2, 0.4),
            Self.timing(" ", 0.4, 0.5),
            Self.timing("Ö", 0.5, 0.6),
            Self.timing("lix.", 0.6, 1.0),
        ])
        engine.installVocabularyRescoringForTesting { _, _ in
            try ("Wir nutzen Oelix.", [
                Self.rescoringResult("Ölix.", "Oelix", wordRange: 2 ..< 3, tokenRange: 2 ..< 4),
            ])
        }

        let segments = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/input.wav"))

        XCTAssertEqual(segments.map(\.text), ["Wir nutzen Oelix."])
    }

    /// The space before "365" is a token of its own. Handed over like that, it
    /// lies between the two words' tokens and FluidAudio gives them no range.
    func testReplacementAcrossAStandaloneSpaceTokenReachesTheSegments() async throws {
        let engine = Self.engine(decoding: "Wir nutzen Office 36.", [
            Self.timing(" Wir", 0.0, 0.2),
            Self.timing(" nutzen", 0.2, 0.4),
            Self.timing(" Office", 0.4, 0.6),
            Self.timing(" ", 0.6, 0.7),
            Self.timing("3", 0.7, 0.8, confidence: 0.5),
            Self.timing("6", 0.8, 0.9),
            Self.timing(".", 0.9, 1.0),
        ])
        var rescoredTimings: [TokenTiming] = []
        engine.installVocabularyRescoringForTesting { _, timings in
            rescoredTimings = timings
            return try ("Wir nutzen Office36.", [
                Self.rescoringResult("Office 36.", "Office36", wordRange: 2 ..< 4, tokenRange: 2 ..< 6),
            ])
        }

        let segments = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/input.wav"))

        XCTAssertEqual(rescoredTimings.map(\.token), [" Wir", " nutzen", " Office", " 3", "6", "."])
        // The word keeps its own start and confidence.
        XCTAssertEqual(rescoredTimings[3].startTime, 0.7)
        XCTAssertEqual(rescoredTimings[3].confidence, 0.5)
        XCTAssertEqual(segments.map(\.text), ["Wir nutzen Office36."])
        XCTAssertEqual(segments.map(\.end), [1.0])
    }

    /// FluidAudio ends a token it has no duration for where the next one
    /// starts, which hides the silence between them. A long replaced span is
    /// no such token.
    func testATokenPaddedToTheNextOneDoesNotHideThePause() async throws {
        let engine = Self.engine(decoding: "so I use Speak Mac daily", [
            Self.timing(" so", 1.7, 2.0),
            Self.timing(" I", 2.0, 40.0),
            Self.timing(" use", 40.0, 40.3),
            Self.timing(" Speak", 40.3, 40.6),
            Self.timing(" Mac", 41.5, 41.8),
            Self.timing(" daily", 41.8, 42.0),
        ])
        engine.installVocabularyRescoringForTesting { _, _ in
            try ("so I use Speakmac daily", [
                Self.rescoringResult("Speak Mac", "Speakmac", wordRange: 3 ..< 5, tokenRange: 3 ..< 5),
            ])
        }

        let segments = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/input.wav"))

        XCTAssertEqual(segments.map(\.text), ["so I", "use Speakmac daily"])
        XCTAssertEqual(try XCTUnwrap(segments.first).end, 2.32, accuracy: 0.001)
    }

    /// The replaced span can close with punctuation the model timed after a
    /// silence. The term was not spoken until then.
    func testAReplacedTermBeforeAPauseDoesNotReachOverIt() async throws {
        for mark in [",", "."] {
            let engine = Self.engine(decoding: "Speak Mac\(mark) and", [
                Self.timing(" Speak", 1.0, 1.3),
                Self.timing(" Mac", 1.3, 1.6),
                Self.timing(mark, 9.0, 9.1),
                Self.timing(" and", 9.1, 9.3),
            ])
            engine.installVocabularyRescoringForTesting { _, _ in
                try ("Speakmac\(mark) and", [
                    Self.rescoringResult("Speak Mac\(mark)", "Speakmac", wordRange: 0 ..< 2, tokenRange: 0 ..< 3),
                ])
            }

            let segments = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/input.wav"))

            XCTAssertEqual(segments.map(\.text), ["Speakmac\(mark)", "and"])
            XCTAssertEqual(segments.map(\.end), [1.6, 9.3])
        }
    }

    /// The same when the vocabulary pass changes nothing.
    func testAPaddedTokenDoesNotHideThePauseWithoutAReplacement() async throws {
        let engine = Self.engine(decoding: "so I agree", [
            Self.timing(" so", 1.7, 2.0), Self.timing(" I", 2.0, 40.0), Self.timing(" agree", 40.0, 40.3),
        ])
        engine.installVocabularyRescoringForTesting { _, _ in nil }

        let segments = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/input.wav"))

        XCTAssertEqual(segments.map(\.text), ["so I", "agree"])
    }

    func testReplacementOfTwoWordsReachesTheSegments() async throws {
        let engine = Self.engine(decoding: "Record with Speak Mac. It works.", [
            Self.timing(" Re", 0.0, 0.2),
            Self.timing("cord", 0.2, 0.4),
            Self.timing(" with", 0.4, 0.6),
            Self.timing(" Speak", 0.6, 0.8),
            Self.timing(" Mac", 0.8, 1.0),
            Self.timing(".", 1.0, 1.1),
            Self.timing(" It", 1.5, 1.7),
            Self.timing(" works", 1.7, 2.0),
            Self.timing(".", 2.0, 2.1),
        ])
        engine.installVocabularyRescoringForTesting { _, _ in
            // FluidAudio counts a separate "." token to the word before it.
            try ("Record with Speakmac. It works.", [
                Self.rescoringResult("Speak Mac.", "Speakmac", wordRange: 2 ..< 4, tokenRange: 3 ..< 6),
            ])
        }

        let segments = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/tmp/input.wav"))

        XCTAssertEqual(segments.map(\.text), ["Record with Speakmac.", "It works."])
        XCTAssertEqual(segments.map(\.start), [0.0, 1.5])
        XCTAssertEqual(segments.map(\.end), [1.1, 2.1])
    }

    // MARK: - FluidAudio results

    func testPassTakesTheTermAndTokenRangeOfEachAppliedResult() throws {
        let pass = try ParakeetRescoredTokens.Pass((
            text: "Zentrivox and Telewest met Speakmac",
            results: [
                Self.rescoringResult("Zantrivox", "Zentrivox", wordRange: 0 ..< 1, tokenRange: 0 ..< 3),
                Self.rescoringResult("tell us", "Telewest", wordRange: 2 ..< 4, tokenRange: nil),
                Self.rescoringResult("met", "Metz", wordRange: 4 ..< 5, tokenRange: 6 ..< 7, shouldReplace: false),
                Self.rescoringResult("speak Mac", "Speakmac", wordRange: 5 ..< 7, tokenRange: 7 ..< 10),
            ],
        ))

        XCTAssertEqual(pass.text, "Zentrivox and Telewest met Speakmac")
        XCTAssertEqual(pass.replacements, [
            .init(tokenRange: 0 ..< 3, term: "Zentrivox"),
            .init(tokenRange: 7 ..< 10, term: "Speakmac"),
        ])
        XCTAssertEqual(pass.appliedTerms, ["Zentrivox", "Telewest", "Speakmac"])
        XCTAssertEqual(pass.detectedTerms, ["Zentrivox", "Telewest", "Metz", "Speakmac"])
    }

    func testLogSummaryCountsWhatReachesTheSegments() throws {
        let pass = try ParakeetRescoredTokens.Pass((
            text: "Zentrivox and Telewest met Speakmac",
            results: [
                Self.rescoringResult("Zantrivox", "Zentrivox", wordRange: 0 ..< 1, tokenRange: 0 ..< 3),
                Self.rescoringResult("tell us", "Telewest", wordRange: 2 ..< 4, tokenRange: nil),
                Self.rescoringResult("speak Mac", "Speakmac", wordRange: 5 ..< 7, tokenRange: 7 ..< 10),
            ],
        ))

        XCTAssertEqual(pass.logSummary, "applied 2 replacement(s), 1 without a token range left as decoded")
    }

    // MARK: - Token timings

    func testSpaceTokensGoIntoTheNextTokenOnce() {
        let timings = [" a", " ", " ", "1", " ", " b", " "].map { Self.timing($0, 0, 1) }

        XCTAssertEqual(ParakeetRescoredTokens.joiningSpaceTokens(timings).map(\.token), [" a", " 1", " b"])
    }

    /// FluidAudio skips an empty token, so it must not take the space with it.
    func testAnEmptyTokenDoesNotSwallowTheSpaceBeforeIt() {
        let timings = [" um", " ", "", "3", "", "0"].map { Self.timing($0, 0, 1) }

        XCTAssertEqual(ParakeetRescoredTokens.joiningSpaceTokens(timings).map(\.token), [" um", " 3", "0"])
    }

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

    private static func engine(decoding text: String, _ timings: [TokenTiming]) -> ParakeetEngine {
        let engine = ParakeetEngine()
        engine.installTranscriptionForTesting(
            file: { _, _ in
                ASRResult(text: text, confidence: 1, duration: 2, processingTime: 0.01, tokenTimings: timings)
            },
            samples: { _ in ASRResult(text: "", confidence: 1, duration: 0, processingTime: 0) },
        )
        return engine
    }

    /// A result as FluidAudio encodes it; the type has no public initialiser.
    private static func rescoringResult(
        _ original: String,
        _ replacement: String,
        wordRange: Range<Int>,
        tokenRange: Range<Int>?,
        shouldReplace: Bool = true,
    ) throws -> VocabularyRescorer.RescoringResult {
        var fields: [String: Any] = [
            "originalWord": original,
            "originalScore": -5,
            "replacementWord": replacement,
            "replacementScore": -1,
            "shouldReplace": shouldReplace,
            "reason": "test",
            "wordRange": [wordRange.lowerBound, wordRange.upperBound],
        ]
        if let tokenRange { fields["tokenRange"] = [tokenRange.lowerBound, tokenRange.upperBound] }
        return try JSONDecoder().decode(
            VocabularyRescorer.RescoringResult.self, from: JSONSerialization.data(withJSONObject: fields),
        )
    }

    private static func timing(
        _ token: String, _ start: Double, _ end: Double, confidence: Float = 1,
    ) -> TokenTiming {
        TokenTiming(token: token, tokenId: 0, startTime: start, endTime: end, confidence: confidence)
    }
}
