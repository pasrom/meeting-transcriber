import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Pure tests for turning Cohere's transcript text plus its word times into
/// `TimestampedSegment`s. The text is the source of truth: every test checks
/// that the joined segment texts give back the transcript, whatever the times.
final class CohereWordGroupingTests: XCTestCase {
    // MARK: - Fully timed

    func testEmptyTextGivesNoSegments() {
        let result = CohereWordGrouping.segments(text: "  ", words: [], audioDuration: 10)
        XCTAssertTrue(result.segments.isEmpty)
        XCTAssertFalse(result.estimated)
    }

    func testSplitsAtSentenceEndAndKeepsWordTimes() {
        let text = "Good morning, everyone. Welcome back."
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([
                ("Good", 0.5, 0.7),
                ("morning,", 0.7, 1.1),
                ("everyone.", 1.1, 1.6),
                ("Welcome", 1.9, 2.3),
                ("back.", 2.3, 2.6),
            ]),
            audioDuration: 3,
        )

        XCTAssertEqual(result.segments.map(\.text), ["Good morning, everyone.", "Welcome back."])
        XCTAssertEqual(result.segments[0].start, 0.5)
        XCTAssertEqual(result.segments[0].end, 1.6)
        XCTAssertEqual(result.segments[1].start, 1.9)
        XCTAssertEqual(result.segments[1].end, 2.6)
        XCTAssertEqual(result.untimedWords, 0)
        XCTAssertFalse(result.estimated)
    }

    /// `tokenTimings` spell each word with SentencePiece's `▁`. Splitting such
    /// a list on whitespace, as `ParakeetTokenGrouping` does, would keep the
    /// marker in the text; it must not reach the transcript.
    func testSentencePieceMarkerIsNotPartOfTheMatch() {
        let result = CohereWordGrouping.segments(
            text: "Hallo zusammen.",
            words: words([("\u{2581}Hallo", 0, 0.4), ("\u{2581}zusammen.", 0.4, 1.0)]),
            audioDuration: 1,
        )

        XCTAssertEqual(result.segments.map(\.text), ["Hallo zusammen."])
        XCTAssertEqual(result.segments[0].start, 0)
        XCTAssertEqual(result.segments[0].end, 1.0)
        XCTAssertEqual(result.untimedWords, 0)
    }

    /// Punctuation-only words get no time from Cohere. They stay in the text,
    /// with their spacing, and are not counted as words left untimed.
    func testPunctuationOnlyWordsStayInTheTextWithoutCountingAsUntimed() {
        let result = CohereWordGrouping.segments(
            text: "Quoi ? Oui - bien.",
            words: words([("Quoi", 0, 0.3), ("Oui", 0.5, 0.7), ("bien.", 0.8, 1.0)]),
            audioDuration: 1,
        )

        XCTAssertEqual(result.segments.map(\.text), ["Quoi ?", "Oui - bien."])
        XCTAssertEqual(result.untimedWords, 0)
    }

    func testSplitsAtALongPauseWithoutPunctuation() {
        let result = CohereWordGrouping.segments(
            text: "ja genau und dann",
            words: words([("ja", 0, 0.2), ("genau", 0.2, 0.5), ("und", 2.0, 2.2), ("dann", 2.2, 2.4)]),
            audioDuration: 3,
        )

        XCTAssertEqual(result.segments.map(\.text), ["ja genau", "und dann"])
        XCTAssertEqual(result.segments[1].start, 2.0)
    }

    func testAShortPauseDoesNotSplit() {
        let result = CohereWordGrouping.segments(
            text: "ja genau und dann",
            words: words([("ja", 0, 0.2), ("genau", 0.2, 0.5), ("und", 1.2, 1.4), ("dann", 1.4, 1.6)]),
            audioDuration: 3,
        )

        XCTAssertEqual(result.segments.map(\.text), ["ja genau und dann"])
    }

    func testSplitsAfterTheWordCapWithoutPunctuation() {
        let count = CohereWordGrouping.maxWordsPerSegment + 5
        let tokens = (0 ..< count).map { "w\($0)" }
        let timed = tokens.enumerated().map { ($0.element, Double($0.offset) * 0.3, Double($0.offset) * 0.3 + 0.2) }
        let result = CohereWordGrouping.segments(
            text: tokens.joined(separator: " "), words: words(timed), audioDuration: 10,
        )

        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(
            result.segments[0].text,
            tokens.prefix(CohereWordGrouping.maxWordsPerSegment).joined(separator: " "),
        )
        XCTAssertEqual(result.segments[1].text, tokens.suffix(5).joined(separator: " "))
    }

    /// "a" occurs inside "was". The match has to start at a word, or the next
    /// word would be bound to the wrong place in the text.
    func testAShortWordIsNotMatchedInsideAnUntimedLongerOne() {
        let result = CohereWordGrouping.segments(
            text: "it was a test.",
            words: words([("it", 0, 0.2), ("a", 0.6, 0.7), ("test.", 0.7, 1.0)]),
            audioDuration: 1,
        )

        XCTAssertEqual(result.segments.map(\.text), ["it was a test."])
        XCTAssertEqual(result.untimedWords, 1, "only \"was\" lacks a time")
    }

    // MARK: - Spaceless scripts

    /// Japanese and Chinese come back with one timing per decoder piece and no
    /// spaces. The pieces must be joined as the text has them, not with spaces.
    func testSpacelessPiecesKeepTheTextAsWritten() {
        let text = "今日は良い天気です。明日も晴れ。"
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([
                ("今日", 0, 0.3),
                ("は", 0.3, 0.4),
                ("良い", 0.4, 0.7),
                ("天気", 0.7, 1.0),
                ("です。", 1.0, 1.3),
                ("明日", 1.6, 1.9),
                ("も", 1.9, 2.0),
                ("晴れ。", 2.0, 2.4),
            ]),
            audioDuration: 3,
        )

        XCTAssertEqual(result.segments.map(\.text), ["今日は良い天気です。", "明日も晴れ。"])
        XCTAssertEqual(result.segments[1].start, 1.6)
        XCTAssertEqual(result.untimedWords, 0)
    }

    // MARK: - Incomplete alignment

    /// A window with too few frames leaves words untimed. Their text is kept
    /// where it was, and the word before them is stretched to the next timed
    /// word, the stretch in which they were spoken.
    func testUntimedWordsKeepTheirTextAndStretchThePreviousWord() {
        let result = CohereWordGrouping.segments(
            text: "eins zwei drei vier",
            words: words([("eins", 0, 0.3), ("zwei", 0.3, 0.6), ("vier", 0.9, 1.2)]),
            audioDuration: 2,
        )

        XCTAssertEqual(result.segments.map(\.text), ["eins zwei drei vier"])
        XCTAssertEqual(result.segments[0].start, 0)
        XCTAssertEqual(result.segments[0].end, 1.2)
        XCTAssertEqual(result.untimedWords, 1)
        XCTAssertFalse(result.estimated)
    }

    /// The stretch also stops a pause split from cutting between an untimed
    /// word and the word that carries it.
    func testUntimedWordsBridgeWhatWouldOtherwiseBeAPause() {
        let result = CohereWordGrouping.segments(
            text: "eins zwei drei vier",
            words: words([("eins", 0, 0.3), ("zwei", 0.3, 0.6), ("vier", 3.0, 3.3)]),
            audioDuration: 4,
        )

        XCTAssertEqual(result.segments.map(\.text), ["eins zwei drei vier"])
        XCTAssertEqual(result.segments[0].end, 3.3)
    }

    func testUntimedWordsAtTheEdgesRideWithTheNearestTimedWord() {
        let result = CohereWordGrouping.segments(
            text: "so also gut dann tschüss",
            words: words([("also", 1.0, 1.3), ("gut", 1.3, 1.6)]),
            audioDuration: 3,
        )

        XCTAssertEqual(result.segments.map(\.text), ["so also gut dann tschüss"])
        XCTAssertEqual(result.segments[0].start, 1.0)
        XCTAssertEqual(result.segments[0].end, 1.6)
        XCTAssertEqual(result.untimedWords, 3)
    }

    func testATimingThatIsNotInTheTextIsSkipped() {
        let result = CohereWordGrouping.segments(
            text: "eins zwei",
            words: words([("eins", 0, 0.3), ("fremd", 0.3, 0.5), ("zwei", 0.5, 0.8)]),
            audioDuration: 1,
        )

        XCTAssertEqual(result.segments.map(\.text), ["eins zwei"])
        XCTAssertEqual(result.segments[0].end, 0.8)
        XCTAssertEqual(result.untimedWords, 0)
    }

    /// Times never run backwards and a segment never ends before it starts,
    /// even when a stitched window hands back an earlier time.
    func testTimesStayMonotonic() {
        let result = CohereWordGrouping.segments(
            text: "eins. zwei. drei.",
            words: words([("eins.", 1.0, 1.4), ("zwei.", 0.8, 0.9), ("drei.", 2.0, 2.2)]),
            audioDuration: 3,
        )

        XCTAssertEqual(result.segments.count, 3)
        for (earlier, later) in zip(result.segments, result.segments.dropFirst()) {
            XCTAssertLessThanOrEqual(earlier.start, later.start)
        }
        for segment in result.segments {
            XCTAssertGreaterThanOrEqual(segment.end, segment.start)
        }
    }

    // MARK: - No alignment at all

    /// Without any usable word time the text is still kept: one segment per
    /// sentence, spread over the recording by length, flagged as an estimate.
    func testWithoutTimingsSentencesAreSpreadOverTheDurationByLength() {
        let text = "Kurz. Das ist ein viel längerer Satz."
        let result = CohereWordGrouping.segments(text: text, words: [], audioDuration: 10)

        XCTAssertTrue(result.estimated)
        XCTAssertEqual(result.segments.map(\.text), ["Kurz.", "Das ist ein viel längerer Satz."])
        XCTAssertEqual(result.segments[0].start, 0)
        XCTAssertEqual(result.segments[1].end, 10, accuracy: 1e-9)
        XCTAssertEqual(result.segments[0].end, result.segments[1].start, accuracy: 1e-9)
        XCTAssertLessThan(result.segments[0].end, 2, "the short sentence gets the shorter share")
    }

    func testTimingsThatMatchNothingFallBackToTheEstimate() {
        let result = CohereWordGrouping.segments(
            text: "eins zwei.",
            words: words([("fremd", 0, 0.5)]),
            audioDuration: 4,
        )

        XCTAssertTrue(result.estimated)
        XCTAssertEqual(result.segments.map(\.text), ["eins zwei."])
        XCTAssertEqual(result.segments[0].end, 4)
    }

    // MARK: - Helpers

    /// An aligner word that does not match at the cursor is looked for only a
    /// few words ahead. Jumping to a far later occurrence would hand every word
    /// in between the time of the word before.
    func testAnUnmatchedWordDoesNotJumpFarAhead() {
        let filler = (1 ... 30).map { "w\($0)" }.joined(separator: " ")
        let text = "so th' plan is good \(filler) and the end"
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([("so", 0, 0.2), ("the", 0.3, 0.4), ("plan", 0.5, 0.8), ("is", 0.9, 1.0), ("good", 3.0, 3.4)]),
            audioDuration: 20,
        )

        // The filler follows "good" (3 s, after a pause that splits), not "so" (0 s),
        // and the far "the" got no time: it stays in the untimed run after "good".
        let filler15 = result.segments.first { $0.text.contains("w15 ") }
        XCTAssertEqual(filler15?.text.hasSuffix("and the end"), true, filler15?.text ?? "no segment")
        XCTAssertGreaterThanOrEqual(filler15?.start ?? 0, 3.0, filler15?.text ?? "no segment")
        XCTAssertEqual(filler15?.timesEstimated, true)
    }

    /// A window whose alignment failed leaves a long run of text with no
    /// times between two timed windows. The words of the third window lie
    /// far past the last match; once several of them agree on one place in
    /// the text the anchor moves there, so they keep their own times instead
    /// of all riding with the last word of the first window.
    func testTimedWindowsAfterAnUntimedWindowKeepTheirTimes() {
        let first = ["eins", "zwei", "drei", "vier", "fünf."]
        // Ends on a sentence end, so the segment break falls before the third window.
        let untimed = (1 ... 29).map { "u\($0)" } + ["u30."]
        let third = ["sechs", "sieben", "acht", "neun", "zehn."]
        let text = (first + untimed + third).joined(separator: " ")
        let firstTimes = first.enumerated().map { ($0.element, Double($0.offset) * 0.3, Double($0.offset) * 0.3 + 0.2) }
        let thirdTimes = third.enumerated().map { ($0.element, 70 + Double($0.offset) * 0.3, 70 + Double($0.offset) * 0.3 + 0.2) }

        let result = CohereWordGrouping.segments(text: text, words: words(firstTimes + thirdTimes), audioDuration: 80)

        XCTAssertEqual(result.segments.map(\.text).joined(separator: " "), text)
        let last = result.segments.last { $0.text.contains("sechs") }
        XCTAssertEqual(last?.start, 70, last?.text ?? "no segment")
        XCTAssertEqual(last?.text, third.joined(separator: " "))
        XCTAssertEqual(result.untimedWords, 30)
    }

    /// A single far match is still not enough to move the anchor: "the" alone
    /// recurs too often, so the run that moves it must be several words long.
    func testASingleFarMatchDoesNotMoveTheAnchor() {
        let filler = (1 ... 30).map { "w\($0)" }.joined(separator: " ")
        let text = "so th' plan \(filler) the plan"
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([("so", 0, 0.2), ("the", 0.3, 0.4), ("plan", 0.5, 0.8)]),
            audioDuration: 20,
        )

        XCTAssertEqual(result.segments.first?.text, "so th' plan", result.segments.map(\.text).description)
        XCTAssertEqual(result.segments.first?.start, 0)
        // The far "the plan" got no time of its own: it ends the untimed run.
        let far = result.segments.last
        XCTAssertEqual(far?.text.hasSuffix("w30 the plan"), true, far?.text ?? "no segment")
        XCTAssertEqual(far?.timesEstimated, true)
        XCTAssertGreaterThanOrEqual(far?.start ?? 0, 0.8, "not at the far match's 0.3 s")
    }

    // MARK: - Spaceless scripts with digits and Latin

    /// Japanese and Chinese come back one decoder piece at a time, and a number
    /// or a Latin word is split into pieces too. "2026年" as "20", "26", "年"
    /// must keep all three times.
    func testDigitAndLatinPiecesInsideSpacelessTextKeepTheirTimes() {
        let text = "2026年にAIを使う。"
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([
                ("20", 0.0, 0.2), ("26", 0.2, 0.4), ("年", 0.4, 0.6), ("に", 0.6, 0.7),
                ("A", 0.7, 0.8), ("I", 0.8, 0.9), ("を", 0.9, 1.0), ("使う。", 1.0, 1.4),
            ]),
            audioDuration: 2,
        )

        XCTAssertEqual(result.segments.map(\.text), [text])
        XCTAssertEqual(result.untimedWords, 0)
        XCTAssertEqual(result.segments[0].start, 0)
        XCTAssertEqual(result.segments[0].end, 1.4)
    }

    /// The spaceless rule must not reach spaced text: there "a" inside "was"
    /// stays unmatched, as before.
    func testSpacedTextKeepsItsWordBoundaries() {
        let result = CohereWordGrouping.segments(
            text: "it was 20 26.",
            words: words([("it", 0, 0.2), ("20", 0.6, 0.7), ("26.", 0.7, 1.0)]),
            audioDuration: 1,
        )

        XCTAssertEqual(result.untimedWords, 1, "only \"was\" lacks a time")
    }

    // MARK: - Estimate keeps numbers and ellipses whole

    func testTheEstimateDoesNotSplitADecimalNumber() {
        let result = CohereWordGrouping.segments(text: "The price is 3.14 euros. Fine.", words: [], audioDuration: 10)

        XCTAssertEqual(result.segments.map(\.text), ["The price is 3.14 euros.", "Fine."])
    }

    func testTheEstimateKeepsAnEllipsisWithItsSentence() {
        let result = CohereWordGrouping.segments(text: "Wait... what? Yes.", words: [], audioDuration: 10)

        XCTAssertEqual(result.segments.map(\.text), ["Wait...", "what?", "Yes."])
    }

    /// Estimated segments say so, so the mute filter and the echo handling
    /// do not judge text by a time that was never measured.
    func testEstimatedSegmentsAreMarkedAndTimedOnesAreNot() {
        let estimated = CohereWordGrouping.segments(text: "Eins. Zwei.", words: [], audioDuration: 10)
        let timed = CohereWordGrouping.segments(text: "Eins.", words: words([("Eins.", 0, 0.5)]), audioDuration: 1)

        XCTAssertEqual(estimated.segments.map(\.timesEstimated), [true, true])
        XCTAssertEqual(timed.segments.map(\.timesEstimated), [false])
    }

    private func words(_ list: [(String, Double, Double)]) -> [WordTiming] {
        list.map { WordTiming(word: $0.0, startTime: $0.1, endTime: $0.2) }
    }
}
