import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// `CohereWordGrouping` with text the alignment left partly untimed: a few
/// missed words, whole windows without times, repeated words around them,
/// and where such a run starts in text without spaces. As in
/// `CohereWordGroupingTests`, the text is the source of truth.
final class CohereUntimedRunTests: XCTestCase {
    // MARK: - Untimed windows inside a timed recording

    /// A window in the middle whose alignment failed is not carried by the
    /// word before it: that would make one measured-looking segment from
    /// 2.4 s to 65 s, which a mute over part of it drops whole and which the
    /// merge sorts at 2.4 s. The run becomes its own estimated segment in the
    /// gap, and the timed sentences keep their own times, unmarked.
    func testAnUntimedMiddleWindowGetsItsOwnEstimatedSegment() throws {
        let untimed = untimedRun(34)
        let text = "Good morning, everyone. \(untimed) Thanks. See you."
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([
                ("Good", 2.4, 2.8), ("morning,", 2.8, 3.3), ("everyone.", 3.3, 3.9),
                ("Thanks.", 65.0, 65.5), ("See", 66.0, 66.2), ("you.", 66.2, 66.6),
            ]),
            audioDuration: 70,
        )

        XCTAssertEqual(result.segments.map(\.text).joined(separator: " "), text)
        XCTAssertEqual(result.segments.map(\.text), ["Good morning, everyone.", untimed, "Thanks.", "See you."])
        XCTAssertEqual(result.segments.map(\.timesEstimated), [false, true, false, false])
        XCTAssertEqual(result.segments.first?.start, 2.4)
        XCTAssertEqual(result.segments.first?.end, 3.9)
        try assertInside(segment(result, 1), from: 3.9, to: 65)
        XCTAssertEqual(try segment(result, 2).start, 65)
        XCTAssertEqual(result.untimedWords, 34)
        XCTAssertFalse(result.estimated)
    }

    /// A last window whose alignment failed is spread from the last timed
    /// word to the end of the audio, not packed onto that word's 1.5 s.
    func testAnUntimedTrailingWindowGetsItsOwnEstimatedSegment() throws {
        let untimed = untimedRun(34)
        let text = "Good morning, everyone. \(untimed)"
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([("Good", 2.4, 2.8), ("morning,", 2.8, 3.3), ("everyone.", 3.3, 3.9)]),
            audioDuration: 40,
        )

        XCTAssertEqual(result.segments.map(\.text), ["Good morning, everyone.", untimed])
        XCTAssertEqual(result.segments.map(\.timesEstimated), [false, true])
        XCTAssertEqual(try segment(result, 0).end, 3.9)
        try assertInside(segment(result, 1), from: 3.9, to: 40)
        XCTAssertEqual(try segment(result, 1).end, 40, accuracy: 1e-9)
    }

    /// The same for a first window: its run sits between the start of the
    /// audio and the first timed word.
    func testAnUntimedLeadingWindowGetsItsOwnEstimatedSegment() throws {
        let untimed = untimedRun(34)
        let text = "\(untimed) Thanks. See you."
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([("Thanks.", 35.0, 35.5), ("See", 36.0, 36.2), ("you.", 36.2, 36.6)]),
            audioDuration: 40,
        )

        XCTAssertEqual(result.segments.map(\.text), [untimed, "Thanks.", "See you."])
        XCTAssertEqual(result.segments.map(\.timesEstimated), [true, false, false])
        try assertInside(segment(result, 0), from: 0, to: 35)
        XCTAssertEqual(try segment(result, 1).start, 35)
    }

    /// Japanese has no spaces, so a whole untimed window is one "word"; the
    /// run is measured in characters there, and is split off all the same.
    func testAnUntimedSpacelessWindowGetsItsOwnEstimatedSegment() throws {
        let untimed = "明日は雨が降るかもしれないので傘を持って行きます。"
        let text = "今日は良い天気です。\(untimed)晴れ。"
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([
                ("今日", 0, 0.3), ("は", 0.3, 0.4), ("良い", 0.4, 0.7), ("天気", 0.7, 1.0), ("です。", 1.0, 1.3),
                ("晴れ。", 30.0, 30.4),
            ]),
            audioDuration: 31,
            language: .japanese,
        )

        XCTAssertEqual(result.segments.map(\.text), ["今日は良い天気です。", untimed, "晴れ。"])
        XCTAssertEqual(result.segments.map(\.timesEstimated), [false, true, false])
        try assertInside(segment(result, 1), from: 1.3, to: 30)
    }

    // MARK: - Repeated words around an untimed window

    /// The middle sentence's alignment failed. The aligner's "We" (65 s)
    /// belongs to the second "We", but the plain lookup finds the first one
    /// right after "Done.", and "can go now." re-anchors further on. That left
    /// the whole sentence with no time at all (a zero-length estimate at
    /// 65.2 s) and the first "We" looking measured. The anchor that leaves
    /// the run after it no time moves to the occurrence right before the
    /// next timed word, and the run gets the gap it was spoken in.
    func testARepeatedWordBeforeAnUntimedWindowTakesTheLaterOccurrence() throws {
        let text = "Done. We need to check the contract before we send it. We can go now."
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([("Done.", 0, 0.5), ("We", 65, 65.2), ("can", 65.2, 65.4), ("go", 65.4, 65.6), ("now.", 65.6, 66)]),
            audioDuration: 70,
        )

        XCTAssertEqual(
            result.segments.map(\.text), ["Done.", "We need to check the contract before we send it.", "We can go now."],
        )
        XCTAssertEqual(result.segments.map(\.timesEstimated), [false, true, false])
        XCTAssertEqual(try segment(result, 0).end, 0.5)
        try assertInside(segment(result, 1), from: 0.5, to: 65)
        XCTAssertEqual(try segment(result, 2).start, 65)
        XCTAssertEqual(try segment(result, 2).end, 66)
    }

    /// Two misplaced words in a row ("We can") move together: moving only
    /// "can" would leave "We" at 65 s right after "Done." and the run again
    /// with no time.
    func testSeveralRepeatedWordsBeforeAnUntimedWindowMoveTogether() throws {
        let text = "Done. We can check the contract before we send it. We can go now please."
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([
                ("Done.", 0, 0.5), ("We", 65, 65.2), ("can", 65.2, 65.4), ("go", 65.4, 65.6), ("now", 65.6, 65.8),
                ("please.", 65.8, 66.2),
            ]),
            audioDuration: 70,
        )

        XCTAssertEqual(
            result.segments.map(\.text), ["Done.", "We can check the contract before we send it.", "We can go now please."],
        )
        XCTAssertEqual(result.segments.map(\.timesEstimated), [false, true, false])
        try assertInside(segment(result, 1), from: 0.5, to: 65)
        XCTAssertEqual(try segment(result, 2).start, 65)
    }

    /// The other direction: a repeated word whose early time fits its early
    /// place stays there. The first "We" at 30 s leaves the failed window 35 s
    /// before "can"; the second would fit too, but only a run with no time
    /// moves an anchor, so the plain match stands.
    func testARepeatedWordWhoseTimeFitsItsPlaceStaysThere() throws {
        let text = "Done. We need to check the contract before we send it. We can go now."
        let result = CohereWordGrouping.segments(
            text: text,
            words: words([("Done.", 0, 0.5), ("We", 30, 30.2), ("can", 65.2, 65.4), ("go", 65.4, 65.6), ("now.", 65.6, 66)]),
            audioDuration: 70,
        )

        let first = try segment(result, 1)
        XCTAssertEqual(first.text, "We")
        XCTAssertEqual(first.start, 30)
        XCTAssertFalse(first.timesEstimated)
        XCTAssertEqual(result.segments.last?.text, "can go now.")
        XCTAssertEqual(result.segments.last?.start, 65.2)
    }

    /// A move must leave the run time of its own before the moved words. Here
    /// "We" at 0.6 s fits neither place, so it stays, and the run rides on it.
    func testAMoveThatLeavesTheRunNoTimeEitherIsNotMade() {
        let run = "alpha bravo charlie delta echo foxtrot golf hotel india juliet."
        let result = CohereWordGrouping.segments(
            text: "Done. We \(run) We go now please.",
            words: words([
                ("Done.", 0, 0.5), ("We", 0.6, 0.8), ("go", 0.9, 1.0), ("now", 1.0, 1.1), ("please.", 1.1, 1.3),
            ]),
            audioDuration: 2,
        )

        XCTAssertEqual(result.segments.map(\.text), ["Done.", "We \(run) We go now please."])
        XCTAssertEqual(result.segments.map(\.timesEstimated), [false, true])
    }

    /// Repeated words in fully timed text each keep their own time.
    func testRepeatedWordsInFullyTimedTextKeepTheirOwnTimes() {
        let result = CohereWordGrouping.segments(
            text: "We said we can. We can go now.",
            words: words([
                ("We", 0, 0.2), ("said", 0.2, 0.5), ("we", 0.5, 0.6), ("can.", 0.6, 0.9),
                ("We", 1.2, 1.4), ("can", 1.4, 1.6), ("go", 1.6, 1.8), ("now.", 1.8, 2.1),
            ]),
            audioDuration: 3,
        )

        XCTAssertEqual(result.segments.map(\.text), ["We said we can.", "We can go now."])
        XCTAssertEqual(result.segments.map(\.start), [0, 1.2])
        XCTAssertEqual(result.segments.map(\.end), [0.9, 2.1])
        XCTAssertEqual(result.segments.map(\.timesEstimated), [false, false])
    }

    /// A long untimed run that the timed words around it leave no time for,
    /// and that no repeated word explains, rides on the word before it, as a
    /// short run does, instead of becoming a zero-length estimate.
    func testAnUntimedRunWithNoTimeBetweenItsNeighboursRidesOnTheWordBefore() {
        let run = "Alpha bravo charlie delta echo foxtrot golf hotel india juliet."
        let result = CohereWordGrouping.segments(
            text: "Done. \(run) Then we go.",
            words: words([("Done.", 0, 0.5), ("Then", 0.5, 0.7), ("we", 0.7, 0.9), ("go.", 0.9, 1.1)]),
            audioDuration: 2,
        )

        XCTAssertEqual(result.segments.map(\.text), ["Done. \(run)", "Then we go."])
        XCTAssertEqual(result.segments.map(\.timesEstimated), [true, false])
        for segment in result.segments {
            XCTAssertLessThan(segment.start, segment.end, segment.text)
        }
    }

    /// The same at the edges: a leading run when the first timed word starts
    /// at 0, a trailing one when the last ends with the audio.
    func testAnUntimedRunAtTheEdgesWithNoTimeLeftRidesOnTheNearestWord() {
        let run = "Alpha bravo charlie delta echo foxtrot golf hotel india juliet."
        let leading = CohereWordGrouping.segments(
            text: "\(run) Then we go.",
            words: words([("Then", 0, 0.2), ("we", 0.2, 0.4), ("go.", 0.4, 0.6)]),
            audioDuration: 2,
        )
        let trailing = CohereWordGrouping.segments(
            text: "Done. \(run)", words: words([("Done.", 0, 5)]), audioDuration: 5,
        )

        XCTAssertEqual(leading.segments.map(\.text), ["\(run) Then we go."])
        XCTAssertEqual(trailing.segments.map(\.text), ["Done. \(run)"])
        for segment in leading.segments + trailing.segments {
            XCTAssertTrue(segment.timesEstimated, segment.text)
            XCTAssertLessThan(segment.start, segment.end, segment.text)
        }
    }

    /// A gap of exactly 0.1 s per letter is enough time for the run, even
    /// though 60.90 - 60.00 comes out a hair below 0.9 in floating point.
    func testAGapExactlyAtTheMinimumRateIsEnoughForTheRun() {
        let result = CohereWordGrouping.segments(
            text: "了解。明日は雨が降ります。はい。",
            words: words([("了解", 59.5, 60.0), ("はい", 60.9, 61.2)]),
            audioDuration: 62, language: .japanese,
        )

        XCTAssertEqual(result.segments.map(\.text), ["了解。", "明日は雨が降ります。", "はい。"])
        XCTAssertEqual(result.segments.map(\.timesEstimated), [false, true, false])
    }

    // MARK: - Where a long spaceless run starts

    /// A sign, an opening quote or a currency symbol in front of the run's
    /// first word belongs to the run. Left with the word before, "−10度"
    /// reads as "10度" once that word's segment is dropped as echo.
    func testAMarkOpeningTheRunGoesWithTheRun() {
        for opener in ["\u{2212}", "-", "\u{300C}", "\u{00A5}", "$"] {
            let run = "\(opener)10度まで気温が下がります。"
            let result = CohereWordGrouping.segments(
                text: "了解。\(run)", words: words([("了解", 0, 0.5)]), audioDuration: 10, language: .japanese,
            )

            XCTAssertEqual(result.segments.map(\.text), ["了解。", run], opener)
        }
    }

    /// Marks that close the word before stay with it, and an opening mark
    /// in front of a timed word after a long run goes with that word.
    func testClosingMarksStayWithTheWordAndAnOpeningMarkGoesWithTheNext() {
        let closing = CohereWordGrouping.segments(
            text: "「了解」。明日は気温が十度まで下がります。",
            words: words([("了解", 0, 0.5)]), audioDuration: 10, language: .japanese,
        )
        let opening = CohereWordGrouping.segments(
            text: "今日はとても寒くなりそうです。「はい」",
            words: words([("はい", 5.0, 5.3)]), audioDuration: 6, language: .japanese,
        )

        XCTAssertEqual(closing.segments.map(\.text), ["「了解」。", "明日は気温が十度まで下がります。"])
        XCTAssertEqual(opening.segments.map(\.text), ["今日はとても寒くなりそうです。", "「はい」"])
    }

    /// A straight quote looks the same opening and closing, so it counts as
    /// opening only where an even number of the same mark precedes it: the
    /// one closing "了解" stays with it, also right after a letter or a `。`,
    /// and one opening the run goes with the run, also right after a letter.
    func testAStraightQuoteGoesWithTheRunOnlyWhereItOpens() {
        let run = "と答えた人がいました。"
        for closingText in ["\"了解\"\(run)", "\"了解。\"\(run)"] {
            let closing = CohereWordGrouping.segments(
                text: closingText, words: words([("了解", 0, 0.5)]), audioDuration: 10, language: .japanese,
            )

            XCTAssertEqual(closing.segments.map(\.text), [String(closingText.dropLast(run.count)), run])
        }
        let quoted = "\"10度まで気温が下がります\"。"
        for carrier in ["了解。", "了解"] {
            let opening = CohereWordGrouping.segments(
                text: carrier + quoted, words: words([("了解", 0, 0.5)]), audioDuration: 10, language: .japanese,
            )

            XCTAssertEqual(opening.segments.map(\.text), [carrier, quoted])
        }
    }

    /// A few words the aligner missed inside a sentence still ride with the
    /// word before them, but the segment now says its times are partly
    /// estimated, so neither filter judges those words by a time they never had.
    func testAShortUntimedRunMarksTheSegmentThatCarriesIt() {
        let result = CohereWordGrouping.segments(
            text: "eins zwei drei vier. fünf sechs.",
            words: words([
                ("eins", 0, 0.3), ("zwei", 0.3, 0.6), ("vier.", 0.9, 1.2), ("fünf", 1.5, 1.8), ("sechs.", 1.8, 2.0),
            ]),
            audioDuration: 2,
        )

        XCTAssertEqual(result.segments.map(\.text), ["eins zwei drei vier.", "fünf sechs."])
        XCTAssertEqual(result.segments.map(\.timesEstimated), [true, false])
    }

    /// Fully timed segments stay unmarked, also when punctuation-only words
    /// (which Cohere never times) sit between the timed ones.
    func testFullyTimedSegmentsStayUnmarked() {
        let spaced = CohereWordGrouping.segments(
            text: "Quoi ? Oui - bien. Merci.",
            words: words([("Quoi", 0, 0.3), ("Oui", 0.5, 0.7), ("bien.", 0.8, 1.0), ("Merci.", 1.2, 1.5)]),
            audioDuration: 2,
        )
        let spaceless = CohereWordGrouping.segments(
            text: "今日は良い天気です。明日も晴れ。",
            words: words([
                ("今日", 0, 0.3), ("は", 0.3, 0.4), ("良い", 0.4, 0.7), ("天気", 0.7, 1.0), ("です。", 1.0, 1.3),
                ("明日", 1.6, 1.9), ("も", 1.9, 2.0), ("晴れ。", 2.0, 2.4),
            ]),
            audioDuration: 3,
        )

        XCTAssertEqual(spaced.segments.map(\.timesEstimated), [false, false, false])
        XCTAssertEqual(spaceless.segments.map(\.timesEstimated), [false, false])
    }

    private func untimedRun(_ count: Int) -> String {
        ((1 ..< count).map { "u\($0)" } + ["u\(count)."]).joined(separator: " ")
    }

    /// The segment at `index`, or a recorded failure instead of a crash when
    /// a regression leaves fewer segments.
    private func segment(
        _ result: CohereWordGrouping.Result, _ index: Int, file: StaticString = #filePath, line: UInt = #line,
    ) throws -> SpeechProcessing.TimestampedSegment {
        try XCTUnwrap(
            result.segments.indices.contains(index) ? result.segments[index] : nil,
            "no segment \(index) among \(result.segments.count)", file: file, line: line,
        )
    }

    private func assertInside(
        _ segment: SpeechProcessing.TimestampedSegment, from: Double, to: Double, file: StaticString = #filePath, line: UInt = #line,
    ) {
        XCTAssertGreaterThanOrEqual(segment.start, from, segment.text, file: file, line: line)
        XCTAssertLessThanOrEqual(segment.end, to + 1e-9, segment.text, file: file, line: line)
        XCTAssertLessThan(segment.start, segment.end, segment.text, file: file, line: line)
    }

    private func words(_ list: [(String, Double, Double)]) -> [WordTiming] {
        list.map { WordTiming(word: $0.0, startTime: $0.1, endTime: $0.2) }
    }
}
