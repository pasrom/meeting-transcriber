import AudioTapLib
@testable import SpeechProcessing
@testable import WhisperKit
import XCTest

/// Where the segments of a window begin and end, timed by their words.
@MainActor
final class WordTimedSegmentSeekerTests: XCTestCase, ScriptedWindow {
    func testASegmentRunsFromItsFirstToItsLastWord() async throws {
        let result = try await decoded(lateTurn())
        let (_, segments) = seek(WordTimedSegmentSeeker(), result)

        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(try XCTUnwrap(segments.first).start, 12, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(segments.first).end, 13.2, accuracy: 0.5)
    }

    func testTimesAreOnTheRecordingsClockInALaterWindow() async throws {
        let result = try await decoded(lateTurn())
        let (_, segments) = seek(WordTimedSegmentSeeker(), result, from: 2 * Self.window)

        XCTAssertEqual(try XCTUnwrap(segments.first).start, 72, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(segments.first).end, 73.2, accuracy: 0.5)
    }

    /// Where the next window begins and what the segments say decide which
    /// words are heard at all, so the times may not touch either.
    func testWordTimesChangeNeitherTheTextNorTheNextWindow() async throws {
        let tokens = [
            mark(0, at: 0), word(" Ja", at: 5), word(".", at: 5), mark(6, at: 5), mark(6, at: 5),
            word(" Das", at: 20), word(" ist", at: 20.4), word(" gut", at: 20.8), mark(24, at: 29.6),
        ]
        let result = try await decoded(tokens)

        let (plainNext, plain) = seek(SegmentSeeker(), result)
        let (next, segments) = seek(WordTimedSegmentSeeker(), result)

        XCTAssertEqual(next, plainNext)
        XCTAssertEqual(segments.map(\.text), plain.map(\.text))
        XCTAssertEqual(segments.map(\.tokens), plain.map(\.tokens))
        XCTAssertEqual(plain.count, 2)
    }

    /// WhisperKit's own merge of two marks after a word takes the first word
    /// of the next segment for them.
    func testTwoMarksInARowLeaveTheNextSegmentItsTime() async throws {
        let tokens = [
            mark(0, at: 0), word(" Ja", at: 2), word("?", at: 2.4), word("!", at: 2.5), mark(3, at: 2.6), mark(3, at: 2.7),
            word(" Das", at: 12), word(" ist", at: 12.4), word(" gut", at: 12.8), word(".", at: 13.2), mark(28, at: 13.6),
        ]

        let result = try await decoded(tokens)
        let (_, segments) = seek(WordTimedSegmentSeeker(), result)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(try XCTUnwrap(segments.first).start, 2, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(segments.last).start, 12, accuracy: 0.5)
    }

    func testWithoutAlignmentTheSegmentKeepsItsTimes() async throws {
        let result = try await decoded(lateTurn(), aligned: false)
        let (_, segments) = seek(WordTimedSegmentSeeker(), result)

        XCTAssertEqual(segments.map(\.start), [0])
        XCTAssertTrue(segments.allSatisfy { $0.words == nil })
        XCTAssertEqual(try XCTUnwrap(segments.first).end, 28.8, accuracy: 0.5)
        XCTAssertNil(segments.first?.words)
    }

    /// Whatever the alignment comes back with, it is only a time.
    func testUnusableWordTimesChangeNothingAtAll() async throws {
        let tokens = [
            mark(0, at: 0), word(" Ja", at: 5), mark(6, at: 6), mark(6, at: 6), word(" Nein", at: 8), mark(9, at: 9),
            mark(9, at: 9), word(" Das", at: 12), mark(24, at: 24),
        ]
        let result = try await decoded(tokens)
        let (plainNext, plain) = seek(SegmentSeeker(), result)
        XCTAssertEqual(plain.count, 3)

        for (name, times) in [
            ("no length", [(5, 5), (8, 8), (12, 12)]), ("backwards", [(6, 5), (9, 8), (24, 12)]),
            ("past the window", [(31, 32), (33, 34), (35, 36)]), ("before the window", [(-3, -2), (-2, -1), (-1, 0)]),
        ] as [(String, [(Float, Float)])] {
            let (next, segments) = seek(WordTimedSegmentSeeker(seeker: ScriptedAlignment(times: times)), result)

            XCTAssertEqual(next, plainNext, name)
            XCTAssertEqual(segments, plain, name)
        }
    }

    func testOnlyTheSegmentOutOfOrderKeepsItsTimes() async throws {
        let tokens = [
            mark(0, at: 0), word(" Ja", at: 5), mark(6, at: 6), mark(6, at: 6), word(" Nein", at: 8), mark(9, at: 9),
        ]
        let result = try await decoded(tokens)
        let (plainNext, plain) = seek(SegmentSeeker(), result)

        let (next, segments) = seek(WordTimedSegmentSeeker(seeker: ScriptedAlignment(times: [(5, 5.3), (4, 4.5)])), result)

        XCTAssertEqual(next, plainNext)
        XCTAssertEqual(segments.map(\.text), plain.map(\.text))
        XCTAssertEqual(segments.map(\.tokens), plain.map(\.tokens))
        XCTAssertEqual(segments.map(\.start), [5, plain[1].start])
        XCTAssertEqual(segments.map(\.end), [5.3, plain[1].end])
    }

    /// The decoder stops before it writes where it listened for the end token,
    /// so that row holds what an earlier window left. A mute after the turn
    /// would take the turn with it.
    func testAnUnmarkedLastWordDoesNotRunIntoTheSilence() async throws {
        let words = [word(" Das", at: 12), word(" ist", at: 12.4), word(" gut", at: 12.8, until: 13.2)]
        for (name, tokens) in [("no stamp", words), ("stamped too early", words + [mark(12.6, at: 29)])] {
            for earlier in [Float?.none, 5, 18, 29.9] {
                let result = try await decoded([mark(0, at: 0)] + tokens, earlier: earlier)
                let (_, segments) = seek(WordTimedSegmentSeeker(), result)

                let segment = try XCTUnwrap(segments.first)
                XCTAssertEqual(segment.start, 12, accuracy: 0.1, "\(name), \(earlier ?? -1)")
                XCTAssertEqual(segment.end, 13.3, accuracy: 0.15, "\(name), \(earlier ?? -1)")
                XCTAssertEqual(transcript(segments).removingMuted([MicMuteInterval(start: 13.7, end: 30)]).count, 1)
            }
        }
    }

    /// WhisperKit takes the pause at the comma for a long second word and moves the first one to its end.
    func testAPauseAtACommaLeavesTheWordBeforeItWhereItIs() async throws {
        let result = try await decoded([
            mark(0, at: 0), word(" Ja", at: 4), word(",", at: 4.3), word(" weiter", at: 12), word(" ist", at: 12.4),
            word(" gut", at: 12.8), word(".", at: 13.2), mark(28, at: 13.6),
        ])

        let pieces = transcript(seek(WordTimedSegmentSeeker(), result).1)

        XCTAssertEqual(pieces.map(\.text), ["Ja,", "weiter ist gut."])
        XCTAssertEqual(pieces.map(\.start), [4, 12], accuracy: 0.1)
        XCTAssertEqual(pieces.map(\.end), [4.3, 13.2], accuracy: 0.1)
        XCTAssertEqual(pieces.removingMuted([MicMuteInterval(start: 5, end: 11.9)]).count, 2)
    }

    /// The alignment has to give a silence to one of the words around it: what
    /// comes before a segment to its first word, a pause in it to the word before.
    func testASilenceIsNotPartOfAWord() async throws {
        let result = try await decoded([
            mark(0, at: 0), word(" Ja", at: 4), word(" Das", at: 12.4), word(" weiter", at: 20), word(" ist", at: 20.4),
            mark(28, at: 20.8),
        ])

        let pieces = transcript(seek(WordTimedSegmentSeeker(), result).1)

        XCTAssertEqual(pieces.map(\.text), ["Ja Das", "weiter ist"])
        XCTAssertEqual(pieces.map(\.start), [12, 20], accuracy: 0.1)
        XCTAssertEqual(pieces.map(\.end), [12.9, 20.8], accuracy: 0.1)
    }

    /// One word without a stamp after it: the rest of the window is what follows.
    func testALoneWordAtTheEndOfTheWindowStaysWhereItBegins() async throws {
        let result = try await decoded([mark(0, at: 0), word(" Ja", at: 12, until: 12.3)])

        let segments = transcript(seek(WordTimedSegmentSeeker(), result).1)

        XCTAssertEqual(segments.map(\.start), [12], accuracy: 0.1)
        XCTAssertEqual(segments.map(\.end), [12.4], accuracy: 0.1)
        XCTAssertEqual(segments.map(\.timesEstimated), [false], "there is no stamp that says otherwise")
    }

    /// A word alone in its segment, with a silence taken off: nothing says on
    /// which side that was but Whisper's closing stamp. Where the two disagree the
    /// echo check may not judge the word by its time.
    func testALoneWordFarFromTheClosingStampIsAGuess() async throws {
        for (stamp, isGuess) in [(12.5, false), (20, true)] as [(Float, Bool)] {
            let result = try await decoded([mark(0, at: 0), word(" Ja", at: 2, until: 12.4), mark(stamp, at: 12.4)])

            let segments = transcript(seek(WordTimedSegmentSeeker(), result).1)

            XCTAssertEqual(segments.map(\.end), [12.4], accuracy: 0.1)
            XCTAssertEqual(segments.map(\.timesEstimated), [isGuess], "stamp at \(stamp)")
        }
        let twoWords = try await decoded([mark(0, at: 0), word(" Ja", at: 2, until: 12.4), word(" gut", at: 12.4), mark(20, at: 12.8)])
        XCTAssertEqual(transcript(seek(WordTimedSegmentSeeker(), twoWords).1).map(\.timesEstimated), [false])
        let short = try await decoded([mark(0, at: 12), word(" Ja", at: 12.1), mark(20, at: 12.4)])
        XCTAssertEqual(transcript(seek(WordTimedSegmentSeeker(), short).1).map(\.timesEstimated), [false])
    }

    /// WhisperKit moves a long word after a full stop to its end, here to the end
    /// of the window.
    func testALastWordAfterAFullStopStaysWhereItBegins() async throws {
        let result = try await decoded([mark(0, at: 0), word(" Ja", at: 12), word(".", at: 12.4), word(" Nein", at: 12.6)])

        let segments = transcript(seek(WordTimedSegmentSeeker(), result).1)

        XCTAssertEqual(segments.map(\.text), ["Ja. Nein"])
        XCTAssertEqual(segments.map(\.start), [12], accuracy: 0.1)
        XCTAssertEqual(segments.map(\.end), [13.1], accuracy: 0.2)
    }

    /// "Nein" has the 8 s before it, which a mute can fill, and stands alone after the cut.
    func testALoneWordCutOffAtAPauseIsAGuess() async throws {
        let result = try await decoded([
            mark(0, at: 0), word(" Das", at: 3.6), word(" gut", at: 3.8), word(".", at: 4), word(" Nein", at: 4.2), mark(12.8, at: 12.8),
        ])

        let pieces = transcript(seek(WordTimedSegmentSeeker(), result).1)

        XCTAssertEqual(pieces.map(\.text), ["Das gut.", "Nein"])
        XCTAssertEqual(pieces.map(\.start), [3.6, 12.2], accuracy: 0.1)
        XCTAssertEqual(pieces.map(\.timesEstimated), [false, true])

        let first = try await decoded([
            mark(0, at: 0), word(" Ja", at: 0.1), word(".", at: 8), word(" Das", at: 12), word(" gut", at: 12.2), word(".", at: 12.4),
            mark(12.6, at: 12.6),
        ])
        let others = transcript(seek(WordTimedSegmentSeeker(), first).1)

        XCTAssertEqual(others.map(\.text), ["Ja.", "Das gut."])
        XCTAssertEqual(others.map(\.timesEstimated), [true, false])
    }

    /// Whisper stamps the end at 5 s and has heard what is said at 12 s. The next
    /// window begins at 5 s and may hear it again.
    func testSpeechBehindTheLastStampIsWhereItWasSpoken() async throws {
        let late = [word(" Das", at: 12), word(" ist", at: 12.4), word(" gut", at: 12.8), word(".", at: 13.2)]
        let first = try await decoded([mark(0, at: 0), word(" Ja", at: 2), mark(3, at: 2.3), mark(3, at: 2.5)] + late + [mark(5, at: 13.3)])
        let again = try await decoded([mark(0, at: 0)] + late.map { word(tokenizer.words[$0.id], at: $0.listensAt - 5) } + [
            word(" Nein", at: 8.4), mark(9, at: 9),
        ])

        let (next, heard) = seek(WordTimedSegmentSeeker(), first)
        let (_, second) = seek(WordTimedSegmentSeeker(), again, from: next)

        XCTAssertEqual(next, 5 * Self.sampleRate)
        XCTAssertEqual(transcript(heard).map(\.start), [2, 12], accuracy: 0.1)
        XCTAssertEqual(transcript(heard).map(\.end), [2.3, 13.2], accuracy: 0.1)
        let both = transcript(heard + second)
        XCTAssertEqual(both.map(\.text), ["Ja", "Das ist gut.", "Das ist gut. Nein"])
        XCTAssertEqual(both.map(\.start), [2, 12, 12], accuracy: 0.1)
        XCTAssertLessThanOrEqual(both[1].end, both[2].start)
        XCTAssertGreaterThan(both[1].end, both[1].start)
        XCTAssertEqual(both.map(\.timesEstimated), [false, true, false], "moved, so its time is a guess")
    }

    /// Heard twice, the second time a moment later: what is left of the first is
    /// no place to judge it by. One that loses only its last bit keeps its time.
    func testASegmentCutToASliverIsAGuess() {
        func segment(_ start: Float, _ end: Float, _ text: String) -> TranscriptionSegment {
            TranscriptionSegment(start: start, end: end, text: text)
        }

        let cut = transcript([segment(54.8, 60, " Ja."), segment(55, 60.5, " Ja, gut.")])
        let trimmed = transcript([segment(50, 55.2, " Ja."), segment(55, 60.5, " Ja, gut.")])

        XCTAssertEqual(cut.map(\.end), [55, 60.5], accuracy: 0.01)
        XCTAssertEqual(cut.map(\.timesEstimated), [true, false])
        XCTAssertEqual(trimmed.map(\.timesEstimated), [false, false])

        // Not cut at its end but pushed at its start, by those before it.
        let pushed = transcript([segment(10, 10.5, " Ja."), segment(10.5, 11, " Gut."), segment(10, 10.06, " Nein.")])
        XCTAssertEqual(pushed.map(\.timesEstimated), [true, true, true])
    }

    /// The tokens of a vocabulary prompt stand before the window's own and have
    /// no alignment. A row off, and each word has the time of its neighbour.
    func testAVocabularyPromptMovesNoTime() async throws {
        let (without, with) = try await (decoded(lateTurn()), decoded(lateTurn(), prompt: [0, 7, 5]))
        let plain = seek(WordTimedSegmentSeeker(), without).1
        let prompted = seek(WordTimedSegmentSeeker(), with).1

        XCTAssertEqual(prompted.first?.words?.map(\.start), plain.first?.words?.map(\.start))
        XCTAssertEqual(try XCTUnwrap(prompted.first?.words?.first(where: \.isSpoken)).start, 12, accuracy: 0.1)
    }

    func testNothingIsTimedWhereNobodyReadsTheTimes() async throws {
        let result = try await decoded(lateTurn())

        let segments = WordTimedSegmentSeeker.$isOff.withValue(true) { seek(WordTimedSegmentSeeker(), result).1 }

        XCTAssertEqual(segments, seek(SegmentSeeker(), result).1)
    }

    // MARK: - Which word times count

    private func timed(_ words: [[(String, Float, Float)]], own: [(Float, Float)] = []) -> [TranscriptionSegment] {
        let words = words.map { $0.map { WordTiming(word: $0.0, tokens: [1], start: $0.1, end: $0.2, probability: 1) } }
        let segments = words.indices.map { index in
            let (start, end) = own.isEmpty ? (60, 89) : own[index]
            return TranscriptionSegment(start: start, end: end, tokens: [600] + words[index].flatMap(\.tokens) + [700])
        }
        return WordTimedSegmentSeeker.timed(segments, by: words, window: 60 ... 90, specialToken: 500)
    }

    /// A mark has the silence before the next word in its time.
    func testAMarkDoesNotStretchTheSegment() {
        let segments = timed([[(" \"", 60, 70), ("Ja", 70, 70.5), (".", 70.5, 88)]])

        XCTAssertEqual(segments.map(\.start), [70])
        XCTAssertEqual(segments.map(\.end), [70.5])
    }

    func testAWordBeforeTheSegmentBeforeItDoesNotCount() {
        let segments = timed([[(" Ja", 70, 75)], [(" Nein", 72, 78)], [(" Gut", 80, 81)]])

        XCTAssertEqual(segments.map(\.start), [70, 75, 80])
        XCTAssertEqual(segments.map(\.end), [75, 80, 81])
        XCTAssertEqual(segments[1].words, [], "its time is a guess, and has to say so")
    }

    /// "Ja." by Whisper's stamps at 3 s, after a sentence it stamped before that
    /// and that was spoken at 12 s.
    func testASegmentWithoutWordTimesFollowsTheOneBeforeIt() {
        let segments = timed([[(" Das", 72, 75)], [(" Ja", 76, 76)]], own: [(60, 63), (63, 63.5)])

        XCTAssertEqual(segments.map(\.start), [72, 75])
        XCTAssertEqual(segments.map(\.end), [75, 75.5])
    }

    func testASegmentWithoutRoomTakesItFromItsNeighbour() {
        let segments = timed([[(" Das", 72, 75)], [(" Ja", 75, 75)], [(" gut", 75, 77)]], own: [(60, 63), (63, 64), (64, 65)])

        XCTAssertEqual(segments.map(\.start), [72, 75, 75.02])
        XCTAssertEqual(segments.map(\.end), [75, 75.02, 77])
    }

    /// The last window of a file is shorter than Whisper's stamps can reach.
    func testNoTimeLiesPastTheAudioWithoutAlignmentEither() async throws {
        let result = try await decoded(lateTurn(), aligned: false)

        let segments = seek(WordTimedSegmentSeeker(), result, from: Self.window, length: 5 * Self.sampleRate).1

        XCTAssertEqual(segments.map(\.start), [30])
        XCTAssertEqual(segments.map(\.end), [35])
    }

    /// Several segments with no room before the next window's first one.
    func testNoSegmentBeginsBeforeTheFile() {
        let segments = transcript([(2, 4, " Ja."), (12, 13, " Gut."), (14, 15, " Nein."), (0.02, 6, " Weiter.")].map { start, end, text in
            TranscriptionSegment(start: start, end: end, text: text)
        })

        XCTAssertEqual(segments.map(\.text), ["Ja.", "Gut.", "Nein.", "Weiter."])
        assertInOrder(segments.map { ($0.start, $0.end) }, in: 0 ... 15, "at the file's start")
    }

    /// Two windows that lie over each other at the end of a file of five seconds.
    func testNoSegmentEndsPastTheLastOne() {
        let segments = transcript([" Ja.", " Gut."].map { TranscriptionSegment(start: 4.98, end: 5, text: $0) })

        XCTAssertEqual(segments.map(\.text), ["Ja.", "Gut."])
        assertInOrder(segments.map { ($0.start, $0.end) }, in: 4.98 ... 5, "at the file's end")
    }

    /// Any words at any times, in windows that overlap: all the text comes out,
    /// in order, each piece with a length and inside what was heard.
    func testWhateverTheTimesNothingIsLostAndEverythingIsInOrder() {
        var random = Seeded(state: 1)
        for round in 0 ..< 5000 {
            let start = Float(Int.random(in: 0 ... 400, using: &random) * (round.isMultiple(of: 2) ? 27 : 0))
            var end = start
            var from = start
            var all: [TranscriptionSegment] = []
            for _ in 0 ..< Int.random(in: 1 ... 4, using: &random) {
                let window = from ... from + .random(in: 1.5 ... 30, using: &random)
                let (segments, words) = anything(in: window, number: all.count * 99, using: &random)
                let timed = WordTimedSegmentSeeker.timed(segments, by: words, window: window, specialToken: .max)

                XCTAssertEqual(timed.map(\.text), segments.map(\.text))
                XCTAssertEqual(timed.map(\.tokens), segments.map(\.tokens))
                assertInOrder(timed.map { (Double($0.start), Double($0.end)) }, in: window, "round \(round)")
                all += timed
                end = max(end, window.upperBound)
                from += Bool.random(using: &random) ? 0.02 : .random(in: 0.02 ... window.upperBound - from, using: &random)
            }

            let pieces = transcript(all)

            XCTAssertEqual(pieces.map(\.text).joined().filter { $0 != " " }, all.map(\.text).joined().filter { $0 != " " })
            assertInOrder(pieces.map { ($0.start, $0.end) }, in: start ... end, "round \(round), all windows")
            // Each by itself, before the others move it.
            let own = all.flatMap { transcript([$0]) }
            let isMoved = zip(own, pieces).map { min($0.end, $1.end) - max($0.start, $1.start) < ($0.end - $0.start) / 2 }
            XCTAssertEqual(pieces.map(\.timesEstimated), zip(own, isMoved).map { $0.timesEstimated || $1 }, "round \(round)")
        }
    }

    private func assertInOrder(_ spans: [(Double, Double)], in window: ClosedRange<Float>, _ name: String, line: UInt = #line) {
        let ends = [Double(window.lowerBound)] + spans.map(\.1)
        let good = zip(spans, ends).allSatisfy { $0.0 >= $1 && $0.1 > $0.0 && $0.1 <= Double(window.upperBound) }
        XCTAssertTrue(good, "\(name), \(window): \(spans)", line: line)
    }

    /// Segments with stamps in order, as Whisper's are, and words in order in two rounds of three.
    private func anything(
        in window: ClosedRange<Float>, number: Int, using random: inout Seeded,
    ) -> ([TranscriptionSegment], [[WordTiming]]) {
        let wild = Int.random(in: 0 ..< 3, using: &random) == 0
        var number = number
        var clock = window.lowerBound
        var stamp = window.lowerBound
        func later(than time: Float, _ random: inout Seeded) -> Float {
            time + Float.random(in: 0 ... 1, using: &random) * .random(in: 0 ... 9, using: &random)
        }
        var segments: [TranscriptionSegment] = []
        var words: [[WordTiming]] = []
        for _ in 0 ..< Int.random(in: 1 ... 5, using: &random) {
            var own: [WordTiming] = []
            for _ in 0 ..< Int.random(in: 1 ... 5, using: &random) {
                number += 1
                var times = [clock, clock].map { Bool.random(using: &random) ? later(than: $0, &random) : $0 }.sorted()
                if wild { times = times.map { _ in .random(in: window.lowerBound - 3 ... window.upperBound + 5, using: &random) } }
                clock = times[1]
                let text = number.isMultiple(of: 3) ? [".", "?", "!"][number / 3 % 3] : " w\(number)"
                own.append(WordTiming(word: text, tokens: [number], start: times[0], end: times[1], probability: 1))
            }
            let start = stamp
            stamp = min(window.upperBound, later(than: stamp, &random))
            segments.append(TranscriptionSegment(
                start: start, end: stamp, text: own.map(\.word).joined(), tokens: own.flatMap(\.tokens),
            ))
            words.append(own)
        }
        return (segments, words)
    }

    func testAWordOutsideTheWindowDoesNotCount() {
        XCTAssertEqual(timed([[(" Ja", 59, 61)]]).map(\.start), [60])
        XCTAssertNil(timed([[(" Ja", 91, 92)]]).first?.words)
    }

    func testAnEndPastTheWindowIsTheWindowsEnd() {
        XCTAssertEqual(timed([[(" Ja", 88, 92)]]).map(\.end), [90])
    }

    func testWordsThatMissSomeOfTheTextDoNotCount() {
        let segment = TranscriptionSegment(start: 60, end: 89, tokens: [600, 1, 2, 700])
        let words = [WordTiming(word: " Ja", tokens: [1], start: 70, end: 71, probability: 1)]

        let timed = WordTimedSegmentSeeker.timed([segment], by: [words], window: 60 ... 90, specialToken: 500)

        XCTAssertEqual(timed.map(\.start), [60])
        XCTAssertNil(timed.first?.words)
    }
}

private func XCTAssertEqual<Number: FloatingPoint>(
    _ first: [Number], _ second: [Number], accuracy: Number, file: StaticString = #filePath, line: UInt = #line,
) {
    XCTAssertTrue(
        first.count == second.count && zip(first, second).allSatisfy { abs($0 - $1) <= accuracy },
        "\(first) is not \(second)", file: file, line: line,
    )
}
