import AudioTapLib
@testable import SpeechProcessing
@testable import WhisperKit
import XCTest

/// Which words the mute filter leaves of a window timed by its words.
@MainActor
final class WordTimedMuteTests: XCTestCase, ScriptedWindow {
    /// The word times are 10 to 16 s apart, and nothing says on which side of the
    /// silence each word was. A mute over most of it leaves room for one.
    func testAMuteOverTheSilenceDropsNoWordThatCanLieOutsideIt() async throws {
        let closing = mark(16.3, at: 16.3)
        let cases: [(script: [ScriptedToken], from: TimeInterval, to: TimeInterval)] = [
            ([word(" Ja", at: 10), word(" gut", at: 16), word(".", at: 16.2), closing], 10.5, 15.95),
            ([word(" Ja", at: 9.8), word(" weiter", at: 10), mark(16, at: 16)], 10.2, 15.5),
            ([word(" Nein", at: 10), word(" Ja", at: 16)], 10.5, 15.95),
            ([word(" Ja", at: 2), word(" weiter", at: 10), mark(16, at: 16)], 10.1, 15.5),
            ([word(" weiter", at: 10), word(" Ja", at: 16), mark(17.2, at: 17.2)], 10.5, 15.95),
            ([word(" Ja", at: 10), word(",", at: 15.4), word(" gut", at: 16), word(".", at: 16.2), closing], 10.5, 15.95),
        ]
        for (script, from, to) in cases {
            let segments = try await transcript(seek(WordTimedSegmentSeeker(), decoded([mark(0, at: 0)] + script)).1)

            let kept = segments.removingMuted([MicMuteInterval(start: from, end: to)])
            XCTAssertEqual(kept.map(\.text), segments.map(\.text), "\(segments)")
            XCTAssertEqual(segments.removingMuted([MicMuteInterval(start: 0, end: 30)]).count, 0, "all of it muted")
        }
    }

    /// The next window hears "gut" again, so the segment ends there. Its words can
    /// still lie wherever Whisper's stamps say.
    func testASegmentCutAtTheNextWindowIsJudgedByItsOwnStamps() {
        let gut = WordTiming(word: " gut", tokens: [1], start: 6, end: 6.4, probability: 1)
        let segments = transcript([
            TranscriptionSegment(start: 0, end: 10, text: " Ja gut"),
            TranscriptionSegment(start: 6, end: 6.4, text: " gut", words: [gut]),
        ])

        XCTAssertEqual(segments.first?.end, 6)
        XCTAssertEqual(segments.removingMuted([MicMuteInterval(start: 2, end: 5.9)]).map(\.text), ["Ja gut", "gut"])
        XCTAssertEqual(segments.removingMuted([MicMuteInterval(start: 0, end: 10)]).count, 0)

        let within = WordTiming(word: "", tokens: [], start: 0, end: 10, probability: 0)
        let late = WordTiming(word: " Ja", tokens: [0], start: 5.9, end: 6.3, probability: 1)
        let timed = transcript([
            TranscriptionSegment(start: 5.9, end: 6.3, text: " Ja", words: [within, late]),
            TranscriptionSegment(start: 6, end: 6.4, text: " gut", words: [gut]),
        ])
        XCTAssertEqual(timed.first?.end, 6)
        XCTAssertEqual(timed.removingMuted([MicMuteInterval(start: 5, end: 10)]).map(\.text), ["Ja"], "it can be before the mute")
    }

    /// Whisper's stamps are far off, and the word is aligned much shorter than it
    /// was spoken or without a length, all of that in the mute. The time of the mark
    /// beside it is not. An opening stamp counts only behind another segment, "Nein"
    /// here.
    func testAMarkBesideTheWordKeepsIt() async throws {
        var result = try await decoded(lateTurn())
        let tokenizer = WordTokenizer([" Das", " Ja", ".", " Nein"])
        let cases: [(tokens: [Int], times: [(Float, Float)], muted: MicMuteInterval)] = [
            ([600, 1, 2, 700], [(10, 10.06), (10.06, 10.4)], MicMuteInterval(start: 0, end: 10.07)),
            ([600, 3, 700, 1600, 2, 1, 1800], [(1, 9.9), (9.9, 10.24), (10.24, 10.3)], MicMuteInterval(start: 10.2, end: 40)),
            ([600, 0, 1, 2, 700], [(9, 10), (10, 10), (10, 10.4)], MicMuteInterval(start: 0, end: 10)),
            ([600, 3, 700, 1600, 2, 0, 1, 1800], [(1, 9.8), (9.8, 10), (10, 10), (10, 11)], MicMuteInterval(start: 10, end: 40)),
        ]
        for (tokens, times, muted) in cases {
            result.tokens = tokens + [500]
            result.tokenLogProbs = result.tokens.map { [$0: 0] }
            let segments = transcript(seek(WordTimedSegmentSeeker(seeker: ScriptedAlignment(times: times)), result, tokenizer: tokenizer).1)

            XCTAssertEqual(segments.count, tokens.contains(3) ? 2 : 1)
            XCTAssertEqual(segments.removingMuted([muted]).map(\.text), segments.map(\.text), "\(times)")
        }
    }

    /// The words of a segment cut at a pause can lie on either side of it, so the
    /// second piece stays although the mute covers the time it shows.
    func testThePiecesOfASegmentShareItsSpan() async throws {
        let result = try await decoded([
            mark(0, at: 0), word(" Ja", at: 4), word(",", at: 4.3), word(" weiter", at: 12), word(".", at: 12.6), mark(13, at: 13),
        ])
        let pieces = transcript(seek(WordTimedSegmentSeeker(), result).1)

        XCTAssertEqual(pieces.map(\.text), ["Ja,", "weiter."])
        XCTAssertEqual(pieces.removingMuted([MicMuteInterval(start: 8, end: 20)]).map(\.text), ["Ja,", "weiter."])
        XCTAssertEqual(pieces.removingMuted([MicMuteInterval(start: 0, end: 20)]).count, 0)
    }

    /// What the mute filter may rely on: a word spoken outside every mute stays, if
    /// the alignment gives it a length and has its start or its end right, or if
    /// Whisper's stamps lie around it. Everything but one or two such words is
    /// muted here. And with any mutes that leave some of the window no word is
    /// dropped that Whisper's stamps alone would have kept, unless less than 5 ms
    /// of it is left.
    func testNoWordSpokenOutsideAMuteIsLost() async throws {
        let texts = [" Ja", " Das", " ist", " gut", " Nein", " weiter"]
        let tokenizer = WordTokenizer(texts + [",", "."])
        var result = try await decoded(lateTurn())
        var random = Seeded(state: 2)
        for round in 0 ..< 5000 {
            let isAligned = round.isMultiple(of: 2)
            let (spoken, tokens, times) = turns(of: texts.count, isAligned: isAligned, using: &random)
            result.tokens = tokens + [500]
            result.tokenLogProbs = result.tokens.map { [$0: 0] }
            let heard = Set((0 ..< 2).map { _ in Int.random(in: 0 ..< spoken.count, using: &random) }).sorted()
            let around = mutes(around: heard.map { spoken[$0] })
            let anywhere = mutes(around: (0 ..< 3).map { count in
                let start = Float(count * 10) + .random(in: 0 ... 5, using: &random)
                return (start, start + .random(in: 0 ... 5, using: &random))
            })
            let plain = seek(SegmentSeeker(), result, tokenizer: tokenizer).1.map { segment in
                TimestampedSegment(
                    start: TimeInterval(segment.start), end: TimeInterval(segment.end), text: WhisperKitEngine.stripWhisperTokens(segment.text),
                )
            }
            let timed = transcript(seek(WordTimedSegmentSeeker(seeker: ScriptedAlignment(times: times)), result, tokenizer: tokenizer).1)
            func words(_ segments: [TimestampedSegment], _ mutes: [MicMuteInterval]) -> Set<Int> {
                let kept = segments.removingMuted(mutes).map { " " + $0.text }.joined()
                return Set(texts.indices.filter { kept.contains(texts[$0]) })
            }
            let what = "round \(round): \(spoken), \(tokens), aligned \(times)"

            XCTAssertTrue(words(timed, around).isSuperset(of: heard), "\(heard) in \(what)")
            XCTAssertTrue(words(timed, anywhere).isSuperset(of: words(plain, anywhere)), "\(anywhere) in \(what)")
        }
    }

    private func mutes(around spoken: [(start: Float, end: Float)]) -> [MicMuteInterval] {
        var mutes: [MicMuteInterval] = []
        var from: TimeInterval = 0
        for word in spoken {
            mutes.append(MicMuteInterval(start: from, end: TimeInterval(word.start)))
            from = TimeInterval(word.end)
        }
        mutes.append(MicMuteInterval(start: from, end: 30))
        return mutes.sanitized
    }

    /// Up to `count` words in one window, with silences between some. Either the
    /// alignment has one end of each right and the stamps are anywhere, or the
    /// stamps are around the words and the alignment has them anywhere.
    private func turns(
        of count: Int, isAligned: Bool, using random: inout Seeded,
    ) -> (spoken: [(start: Float, end: Float)], tokens: [Int], times: [(Float, Float)]) {
        var clock: Float = 0.1
        let spoken = (0 ..< Int.random(in: 1 ... count, using: &random)).map { _ -> (start: Float, end: Float) in
            let start = clock + (Bool.random(using: &random) ? .random(in: 0 ... 4.5, using: &random) : 0)
            clock = start + .random(in: 0.11 ... 0.3, using: &random)
            return (start, clock)
        }
        func stamp(_ time: Float, _ rule: FloatingPointRoundingRule) -> Int {
            600 + Int((time / WhisperKit.secondsPerTimeToken).rounded(rule))
        }
        let isStartRight = spoken.map { _ in Bool.random(using: &random) }
        var tokens = [isAligned ? stamp(.random(in: 0 ... 14, using: &random), .down) : 600]
        var times: [(Float, Float)] = []
        var from: Float = isStartRight[0] ? spoken[0].start : .random(in: 0 ... spoken[0].end - 0.02, using: &random)
        for (index, word) in spoken.enumerated() {
            let isLast = index + 1 == spoken.count
            let next = isLast ? (start: 30, end: 30) : spoken[index + 1]
            // The next word has its start right, or begins anywhere after this one: later than it was spoken, too.
            let nextFrom = isLast || isStartRight[index + 1] ? next.start : .random(in: word.end ... next.end - 0.02, using: &random)
            let isMarked = Bool.random(using: &random) || (!isLast && !isStartRight[index] && isStartRight[index + 1])
            let isClosed = isMarked && Bool.random(using: &random)
            // Each begins where the one before it ends, so a word with its start right can end anywhere up to the next.
            let shortest = min(word.start + 0.02, nextFrom)
            let end = !isStartRight[index] ? word.end : isMarked ? .random(in: shortest ... nextFrom, using: &random) : nextFrom
            tokens.append(index)
            times.append((from, end))
            from = end
            if isMarked {
                tokens.append(isClosed ? count + 1 : count)
                times.append((end, nextFrom))
                from = nextFrom
            }
            // One word alone after a pair of stamps is left to the next window.
            let isAlone = tokens.count > 1 && tokens[tokens.count - 2] >= 600
            guard isClosed || (isLast && (isAlone || Bool.random(using: &random))) else { continue }
            tokens.append(stamp(isAligned ? .random(in: 15 ... 30, using: &random) : word.end, .up))
            if !isLast { tokens.append(stamp(isAligned ? .random(in: 0 ... 14, using: &random) : next.start, .down)) }
        }
        if !isAligned {
            let edges = (0 ... times.count).map { Float($0) * 2 + .random(in: 0 ... 1.9, using: &random) }
            times = Array(zip(edges, edges.dropFirst()))
        }
        return (spoken, tokens, times)
    }
}
