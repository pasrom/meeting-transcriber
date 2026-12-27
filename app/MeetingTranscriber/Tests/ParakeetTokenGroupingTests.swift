import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

final class ParakeetTokenGroupingTests: XCTestCase {
    // MARK: - groupIntoSegments

    func testGroupIntoSegmentsEmptyInputReturnsNoSegments() {
        XCTAssertTrue(ParakeetTokenGrouping.groupIntoSegments([]).isEmpty)
    }

    func testGroupIntoSegmentsSingleTokenWithoutPunctEmitsOneSegment() {
        // No terminating punctuation and below the 20-token cap → the
        // trailing-flush at the end of the loop emits the single segment.
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing("Hello", start: 0, end: 1),
        ])
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].text, "Hello")
        XCTAssertEqual(segments[0].start, 0)
        XCTAssertEqual(segments[0].end, 1)
    }

    func testGroupIntoSegmentsSplitsOnPeriod() {
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing("Hello", start: 0, end: 1),
            timing(" world.", start: 1, end: 2),
            timing(" Next", start: 2, end: 3),
            timing(" sentence.", start: 3, end: 4),
        ])
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].text, "Hello world.")
        XCTAssertEqual(segments[1].text, "Next sentence.")
    }

    func testGroupIntoSegmentsSplitsOnExclamationAndQuestion() {
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing("Wow", start: 0, end: 1),
            timing("!", start: 1, end: 2),
            timing("Really", start: 2, end: 3),
            timing("?", start: 3, end: 4),
        ])
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].text, "Wow!")
        XCTAssertEqual(segments[1].text, "Really?")
    }

    /// Without a period, "Yes, so I" and what follows 40 s later would be one
    /// segment, sorted before the speech of the other side in between.
    func testAPauseOfASecondEndsASegment() {
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing(" so", start: 1, end: 1.2), timing(" I", start: 2.1, end: 2.3),
            timing(" exactly", start: 3.3, end: 3.6), timing(" that.", start: 3.6, end: 4),
        ])
        XCTAssertEqual(segments.map(\.text), ["so I", "exactly that."])
        XCTAssertEqual(segments.map(\.start), [1, 3.3])
        XCTAssertEqual(segments.map(\.end), [2.3, 4])
    }

    /// The pause runs to the next word, not to the space token before it.
    func testAPauseAroundASpaceTokenEndsASegment() {
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing(" at", start: 1, end: 1.2), timing(" ", start: 1.8, end: 1.9), timing("3", start: 2.4, end: 2.5),
        ])
        XCTAssertEqual(segments.map(\.text), ["at", "3"])
    }

    /// After a silence the model can time the punctuation of the last words
    /// right before the next ones.
    func testPunctuationTimedAfterAPauseDoesNotStretchTheSegment() {
        for mark in [".", ","] {
            let segments = ParakeetTokenGrouping.groupIntoSegments([
                timing(" one", start: 1, end: 1.3), timing(mark, start: 9, end: 9.1), timing(" two", start: 9.1, end: 9.4),
            ])
            XCTAssertEqual(segments.map(\.text), ["one" + mark, "two"])
            XCTAssertEqual(segments.map(\.end), [1.3, 9.4])
        }
    }

    func testAPauseInsideAWordDoesNotSplitIt() {
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing(" norm", start: 1, end: 1.2), timing("ally", start: 4, end: 4.2), timing(" yes", start: 4.2, end: 4.4),
        ])
        XCTAssertEqual(segments.map(\.text), ["normally yes"])
    }

    func testGroupIntoSegmentsForcesSplitAt20TokenCap() {
        // 25 complete-word tokens with no punctuation — should split at the
        // 20-token target because every token ends at a safe word boundary.
        let timings = (0 ..< 25).map { i in
            timing("w\(i) ", start: Double(i), end: Double(i) + 1)
        }
        let segments = ParakeetTokenGrouping.groupIntoSegments(timings)
        XCTAssertEqual(segments.count, 2, "First segment caps at 20; remaining 5 flush at end")
        // First segment: w0..w19
        XCTAssertTrue(segments[0].text.hasPrefix("w0"))
        XCTAssertTrue(segments[0].text.contains("w19"))
        XCTAssertFalse(segments[0].text.contains("w20"))
        // Second segment: w20..w24
        XCTAssertTrue(segments[1].text.contains("w24"))
    }

    func testGroupIntoSegmentsDoesNotSplitInsideWordAtTokenCap() {
        var timings = (0 ..< 19).map { i in
            timing("w\(i) ", start: Double(i), end: Double(i) + 1)
        }
        timings.append(timing("norm", start: 19, end: 20))
        timings.append(timing("ally", start: 20, end: 21))
        timings.append(timing(" next", start: 21, end: 22))

        let segments = ParakeetTokenGrouping.groupIntoSegments(timings)

        XCTAssertEqual(segments.count, 2)
        XCTAssertTrue(segments[0].text.contains("normally"))
        XCTAssertFalse(segments[0].text.contains("norm ally"))
        XCTAssertEqual(segments[1].text, "next")
    }

    func testGroupIntoSegmentsTreatsStandaloneWhitespaceTokenAsWordBoundaryAtCap() {
        var timings = (0 ..< 19).map { i in
            timing("w\(i) ", start: Double(i), end: Double(i) + 1)
        }
        timings.append(timing("word", start: 19, end: 20))
        timings.append(timing(" ", start: 20, end: 20.1))
        timings.append(timing("next", start: 20.1, end: 21))

        let segments = ParakeetTokenGrouping.groupIntoSegments(timings)

        XCTAssertEqual(segments.count, 2)
        XCTAssertTrue(segments[0].text.contains("word"))
        XCTAssertEqual(segments[1].text, "next")
    }

    func testGroupIntoSegmentsSoftCapKeepsUnbrokenRunInOneSegment() {
        // 25 non-blank tokens, no whitespace between them, no terminal
        // punctuation. There is no safe split point, so the soft cap keeps
        // them in a single segment even though it exceeds maxTokensPerSegment.
        // Documents that the cap is a target, not a hard invariant — the old
        // hard cap would have split this into two segments at the 20th token.
        let timings = (0 ..< 25).map { i in
            timing("x", start: Double(i), end: Double(i) + 1)
        }

        let segments = ParakeetTokenGrouping.groupIntoSegments(timings)

        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].text, String(repeating: "x", count: 25))
    }

    func testGroupIntoSegmentsCollapsesWhitespaceRuns() {
        // A whitespace-only token next to another one, or to a token with its
        // own leading space, still separates the words with a single space.
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing("Hello", start: 0, end: 1),
            timing("   ", start: 1, end: 1.1),
            timing("\t", start: 1.1, end: 1.2),
            timing(" world.", start: 1.2, end: 2),
        ])
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].text, "Hello world.")
    }

    /// The v3 vocabulary has no token " 1" or " Ö", so the model emits the space
    /// before a number or a capital umlaut as a token of its own.
    func testGroupIntoSegmentsKeepsTheSpaceOfAStandaloneSpaceToken() {
        let tokens = [" Wir", " treffen", " uns", " um", " ", "1", "0", " Uhr", " in", " ", "Ö", "sterreich", "."]
        let segments = ParakeetTokenGrouping.groupIntoSegments(tokens.enumerated().map { index, token in
            timing(token, start: Double(index) / 10, end: Double(index + 1) / 10)
        })
        XCTAssertEqual(segments.map(\.text), ["Wir treffen uns um 10 Uhr in Österreich."])
    }

    func testStandaloneSpaceTokensDoNotCountTowardTheCap() {
        // 15 words of two tokens each, the first of them a bare space: the cap
        // of 20 is not reached.
        let timings = (0 ..< 15).flatMap { i -> [TokenTiming] in
            let start = Double(i)
            return [timing(" ", start: start, end: start), timing("\(i)", start: start, end: start + 1)]
        }
        let segments = ParakeetTokenGrouping.groupIntoSegments(timings)
        XCTAssertEqual(segments.map(\.text), [(0 ..< 15).map(String.init).joined(separator: " ")])
    }

    func testSpaceTokensAtTheEdgesDoNotMoveTheSegmentTimes() {
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing(" Ja.", start: 0, end: 1),
            timing(" ", start: 1, end: 5),
            timing("1", start: 5, end: 5.5),
            timing("0", start: 5.5, end: 6),
            timing(" ", start: 6, end: 9),
        ])
        XCTAssertEqual(segments.map(\.text), ["Ja.", "10"])
        XCTAssertEqual(segments.map(\.start), [0, 5])
        XCTAssertEqual(segments.map(\.end), [1, 6])
    }

    // MARK: - Periods that end no sentence

    /// Token streams the v3 model writes for spoken German.
    func testAPeriodInsideANumberOrADateDoesNotSplit() {
        XCTAssertEqual(
            sentences([" Um", " ", "1", "4", ".", "3", "0", " Uhr", " am", " ", "2", "4", ".", " De", "zem", "ber", ".", " Der"]),
            ["Um 14.30 Uhr am 24. Dezember.", "Der"],
        )
        XCTAssertEqual(
            sentences([" Am", " ", "2", "4", ".", "1", "2", ".", ",", " also", " bald", "."]), ["Am 24.12., also bald."],
        )
        XCTAssertEqual(sentences([" Version", " ", "3", ".", "5", " am", " ", "3", ".", " um", " acht", "."]), ["Version 3.5 am 3. um acht."])
        XCTAssertEqual(sentences([" Auf", " example", ".", "com", ".", " Gut", "."]), ["Auf example.com.", "Gut."])
    }

    func testAPeriodAfterAnAbbreviationDoesNotSplit() {
        XCTAssertEqual(
            sentences([" D", "r", ".", " M", "ül", "ler", " kom", "mt", " ca", ".", " ", "9", " Uhr", "."]), ["Dr. Müller kommt ca. 9 Uhr."],
        )
        XCTAssertEqual(sentences([" Obst", ",", " z", ".", " B", ".", " Äpfel", "."]), ["Obst, z. B. Äpfel."])
        XCTAssertEqual(sentences([" Obst", ",", " z", ".", "B", ".", " Äpfel", "."]), ["Obst, z.B. Äpfel."])
        XCTAssertEqual(sentences([" J", ".", " R", ".", " Smith", " kommt", "."]), ["J. R. Smith kommt."])
    }

    func testASentenceEndAfterANumberOrALetterStillSplits() {
        XCTAssertEqual(sentences([" Es", " waren", " ", "3", "0", ".", " Dann", " Ruhe", "."]), ["Es waren 30.", "Dann Ruhe."])
        XCTAssertEqual(sentences([" Seit", " ", "2", "0", "2", "4", ".", " Januar", " war", " gut", "."]), ["Seit 2024.", "Januar war gut."])
        XCTAssertEqual(sentences([" Am", " ", "2", "4", ".", "1", "2", ".", " Passt", " das", "?"]), ["Am 24.12.", "Passt das?"])
        XCTAssertEqual(sentences([" Plan", " B", ".", " Dann", " weiter", "."]), ["Plan B.", "Dann weiter."])
        XCTAssertEqual(sentences([" Variante", " a", ".", " Dann", " weiter", "."]), ["Variante a.", "Dann weiter."])
        XCTAssertEqual(sentences([" In", " ", "3", "0", " ms", ".", " Dann", " Ruhe", "."]), ["In 30 ms.", "Dann Ruhe."])
        XCTAssertEqual(sentences([" Ja", ".", " und", " dann"]), ["Ja.", "und dann"])
        XCTAssertEqual(sentences([" Es", " sind", " ", "3", "0", "."]), ["Es sind 30."])
    }

    func testGroupIntoSegmentsPreservesFirstAndLastTimestamps() {
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing("A", start: 1.5, end: 2.0),
            timing(" B", start: 2.0, end: 2.4),
            timing(" C.", start: 2.4, end: 3.1),
        ])
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].start, 1.5, "Start = first token's startTime")
        XCTAssertEqual(segments[0].end, 3.1, "End = last token's endTime")
    }

    func testGroupIntoSegmentsTrailingPartialGroupFlushed() {
        // After the punct-terminated first sentence, two more tokens have
        // no terminator — the trailing-flush at the end of groupIntoSegments
        // must still emit them as a second segment.
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing("First.", start: 0, end: 1),
            timing(" then", start: 1, end: 2),
            timing(" more", start: 2, end: 3),
        ])
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].text, "First.")
        XCTAssertEqual(segments[1].text, "then more")
    }

    func testGroupIntoSegmentsAllBlankTokensProducesNoSegments() {
        let segments = ParakeetTokenGrouping.groupIntoSegments([
            timing("   ", start: 0, end: 1),
            timing("\t", start: 1, end: 2),
        ])
        XCTAssertTrue(segments.isEmpty)
    }

    // MARK: - makeSegment

    func testMakeSegmentEmptyTimingsReturnsNil() {
        XCTAssertNil(ParakeetTokenGrouping.makeSegment(from: []))
    }

    func testMakeSegmentAllWhitespaceTokensReturnsNil() {
        // After trimming the joined text is empty — should be rejected so
        // callers don't get a zero-content segment in the output.
        let result = ParakeetTokenGrouping.makeSegment(from: [
            timing("   ", start: 0, end: 1),
        ])
        XCTAssertNil(result)
    }

    func testMakeSegmentAddsNoSpacesOfItsOwn() {
        // Token boundaries are NOT decorated with whitespace by the helper —
        // the caller's tokens carry their own leading/trailing spaces (the
        // ASR tokenizer emits them). The helper just joins.
        let result = ParakeetTokenGrouping.makeSegment(from: [
            timing("Hello", start: 0, end: 1),
            timing(",", start: 1, end: 1.2),
            timing(" world", start: 1.2, end: 2),
        ])
        XCTAssertEqual(result?.text, "Hello, world")
    }

    // MARK: - Helpers

    private func sentences(_ tokens: [String]) -> [String] {
        ParakeetTokenGrouping.groupIntoSegments(tokens.enumerated().map { index, token in
            timing(token, start: Double(index) / 10, end: Double(index + 1) / 10)
        }).map(\.text)
    }

    private func timing(_ token: String, start: TimeInterval, end: TimeInterval) -> TokenTiming {
        TokenTiming(token: token, tokenId: 0, startTime: start, endTime: end, confidence: 1.0)
    }
}
