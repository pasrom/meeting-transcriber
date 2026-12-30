@testable import SpeechProcessing
import XCTest

/// Where a segment lands when the times of the trimmed audio are put back on
/// the recording's own timeline. Two regions, 10 to 14 s and 50 to 56 s, so the
/// junction is at 4 s in the trimmed audio and 36 s were cut out there.
final class VadSegmentMapRemapTests: XCTestCase {
    private let map = VadSegmentMap(
        segments: [SpeechRegion(start: 10, end: 14), SpeechRegion(start: 50, end: 56)],
        sampleRate: 16000,
    )

    private func assertRemapped(
        _ map: VadSegmentMap, _ start: TimeInterval, _ end: TimeInterval,
        to expected: (start: TimeInterval, end: TimeInterval), _ message: String = "",
        file: StaticString = #filePath, line: UInt = #line,
    ) throws {
        let segment = TimestampedSegment(start: start, end: end, text: "Words")
        let remapped = try XCTUnwrap(map.remapTimestamps([segment]).first)
        XCTAssertEqual(remapped.start, expected.start, accuracy: 1e-6, "start \(message)", file: file, line: line)
        XCTAssertEqual(remapped.end, expected.end, accuracy: 1e-6, "end \(message)", file: file, line: line)
    }

    func testAStartAtAJunctionBelongsToTheRegionThatBeginsThere() throws {
        try assertRemapped(map, 4, 6, to: (50, 52))
    }

    func testAnEndAtAJunctionBelongsToTheRegionThatEndsThere() throws {
        try assertRemapped(map, 1, 4, to: (11, 14))
    }

    func testASegmentAcrossAJunctionStretchesOverTheSilence() throws {
        try assertRemapped(map, 3, 5, to: (13, 51))
    }

    func testAPointAtAJunctionStaysAPoint() throws {
        try assertRemapped(map, 4, 4, to: (50, 50))
    }

    func testAnEndBeforeItsStartBecomesTheStart() throws {
        try assertRemapped(map, 5, 3, to: (51, 51))
    }

    func testTimesOutsideTheTrimmedAudioLandOnItsEdges() throws {
        try assertRemapped(map, 0, 1, to: (10, 11), "at the beginning")
        try assertRemapped(map, -0.5, 1, to: (10, 11), "before the first region")
        try assertRemapped(map, 9, 12, to: (55, 56), "after the last region")
        try assertRemapped(map, 11, 12, to: (56, 56), "wholly after the last region")
    }

    // MARK: - Silence kept around the speech

    /// The same speech with a second of silence kept on each side: 9 to 15 s and
    /// 49 to 57 s, junction at 6 s, speech at 1 to 5 s and 7 to 13 s.
    private let padded = VadSegmentMap(
        segments: [
            SpeechRegion(start: 9, end: 15, leadIn: 1, leadOut: 1),
            SpeechRegion(start: 49, end: 57, leadIn: 1, leadOut: 1),
        ],
        sampleRate: 16000,
    )

    func testAStartInTheSilenceAfterSpeechBelongsToTheSpeechThatFollows() throws {
        try assertRemapped(padded, 5.5, 9, to: (49, 52))
        try assertRemapped(padded, 5, 9, to: (49, 52), "where the speech ends")
    }

    func testAnEndInTheSilenceBeforeSpeechBelongsToTheSpeechBefore() throws {
        try assertRemapped(padded, 2, 6.5, to: (11, 15))
        try assertRemapped(padded, 2, 7, to: (11, 15), "where the speech begins")
    }

    func testASegmentWithSpeechFromBothSidesStretchesOverTheSilence() throws {
        try assertRemapped(padded, 4.9, 7.1, to: (13.9, 50.1))
    }

    /// A quiet word the detector did not count as speech.
    func testASegmentWithinTheKeptSilenceStaysThere() throws {
        try assertRemapped(padded, 5.2, 5.8, to: (14.2, 14.8))
        try assertRemapped(padded, 6.2, 6.8, to: (49.2, 49.8))
    }

    /// No detected speech in it, only a quiet word, so it stays where most of it is.
    func testASegmentInTheSilenceOfBothSidesGoesToTheLargerPart() throws {
        try assertRemapped(padded, 5.2, 6.01, to: (14.2, 15))
        try assertRemapped(padded, 5.9, 6.8, to: (49, 49.8))
        try assertRemapped(padded, 5.5, 6.5, to: (49, 49.5), "half and half")
    }

    /// A whole turn lies between the two silences the segment begins and ends in.
    func testASegmentAroundAWholeTurnStaysWithThatTurn() throws {
        let map = VadSegmentMap(
            segments: FluidVAD.keepingSilence(
                0.75, around: [(0, 5), (50, 55), (100, 105)].map { SpeechRegion(start: $0.0, end: $0.1) }, audioDuration: 110,
            ),
            sampleRate: 16000,
        )

        // Trimmed: speech 0-5, 6.5-11.5 and 13-18, the junctions at 5.75 and 12.25.
        let turn = try XCTUnwrap(map.remapTimestamps([TimestampedSegment(start: 5.3, end: 12.4, text: "Words")]).first)

        XCTAssertEqual(turn.start, 49.25, accuracy: 0.001)
        XCTAssertEqual(turn.end, 55.75, accuracy: 0.001)
    }

    /// The words may lie on either side of the junction, so the span takes in both.
    func testTheSpanOfTheWordsReachesOverAJunction() throws {
        func span(_ within: ClosedRange<TimeInterval>) throws -> ClosedRange<TimeInterval>? {
            var segment = TimestampedSegment(start: 6.2, end: 6.8, text: "Words")
            segment.heardWithin = within
            return try XCTUnwrap(padded.remapTimestamps([segment]).first).heardWithin
        }

        XCTAssertEqual(try span(5.5 ... 9), 14.5 ... 52)
        XCTAssertEqual(try span(6 ... 9), 15 ... 52, "beginning at the junction")
        XCTAssertEqual(try span(2 ... 6), 11 ... 49, "ending at it")
        XCTAssertEqual(try span(7 ... 9), 50 ... 52)
    }

    /// The first region ends at 4.06 s, and `Float(4.06)` is a little less; at
    /// 4.26 s it is a little more, so that a start there misses the region before.
    func testTheSpanReachesOverAJunctionThatAFloatMisses() throws {
        for (length, isLess) in [(4.06, true), (4.26, false)] {
            let time = TimeInterval(Float(length))
            XCTAssertEqual(time < length, isLess)
            let map = VadSegmentMap(
                segments: [
                    SpeechRegion(start: 10, end: 10 + length, leadIn: 0.75, leadOut: 0.75),
                    SpeechRegion(start: 50, end: 60, leadIn: 0.75, leadOut: 0.75),
                ],
                sampleRate: 16000,
            )
            func span(_ within: ClosedRange<TimeInterval>) throws -> ClosedRange<TimeInterval> {
                var segment = TimestampedSegment(start: 1, end: 2, text: "Words")
                segment.heardWithin = within
                return try XCTUnwrap(map.remapTimestamps([segment]).first?.heardWithin)
            }

            XCTAssertEqual(try span(1 ... time).upperBound, 50, accuracy: 0.001)
            XCTAssertEqual(try span(time ... time + 2).lowerBound, 10 + length, accuracy: 0.001)
        }
    }

    // MARK: - Times as the engines give them

    /// Speech ends at 1.28 s, a whole step of each engine and of the detector,
    /// and `Float(1.28)` is a little less. The later in the audio, the more: at
    /// 9 hours it is 1.4 ms, and the last count is a whole day.
    func testATimeWithAFloatsErrorLandsOnTheRightSide() throws {
        func whisper(_ step: Int) -> TimeInterval {
            let inWindow = Float(step % 1500) * Float(0.02)
            return TimeInterval(Float(step / 1500 * 30) + inWindow)
        }
        let steps: [(name: String, time: (Int) -> TimeInterval)] = [
            ("Whisper, 0.02 s", { whisper($0 * 64) }),
            ("Parakeet and Cohere, 0.08 s", { TimeInterval($0 * 16) * 0.08 }),
            ("0.08 s in Float", { TimeInterval(Float($0 * 16) * Float(0.08)) }),
        ]
        for (name, time) in steps {
            for count in [1, 2, 3, 7, 11, 100, 801, 1601, 2813, 5001, 25602, 67499] {
                let edge = TimeInterval(count) * 1.28
                let map = VadSegmentMap(
                    segments: FluidVAD.keepingSilence(
                        0.75, around: [SpeechRegion(start: 0, end: edge), SpeechRegion(start: edge + 50, end: edge + 60)],
                        audioDuration: edge + 70,
                    ),
                    sampleRate: 16000,
                )
                let segment = TimestampedSegment(start: time(count), end: edge + 4, text: "Words")
                let start = try XCTUnwrap(map.remapTimestamps([segment]).first).start
                XCTAssertEqual(start, edge + 49.25, accuracy: 0.002, "\(name), \(edge) s")

                // The second speech begins 1.5 s later in the trimmed audio, a little before or after a Float of it.
                let early = TimestampedSegment(start: edge - 1, end: TimeInterval(Float(edge + 1.5)), text: "Words")
                let end = try XCTUnwrap(map.remapTimestamps([early]).first).end
                XCTAssertEqual(end, edge + 0.75, accuracy: 0.002, "end, \(edge) s")
            }
        }
    }

    // MARK: - Samples and times agree

    func testSpeechUpToTheEndKeepsItsLastSample() {
        let audio = [Float](repeating: 1, count: 16002)
        let regions = FluidVAD.keepingSilence(
            0.75, around: [SpeechRegion(start: 0, end: 1.024)], audioDuration: TimeInterval(audio.count) / 16000,
        )

        XCTAssertEqual(VadSegmentMap(segments: regions, sampleRate: 16000).extractSpeechSamples(from: audio).count, 16002)
    }

    /// Edges between two samples, which add up over many cuts unless the map
    /// counts the samples that were really taken.
    func testEdgesBetweenTwoSamplesDoNotAddUp() throws {
        let regions: [SpeechRegion] = (0 ..< 300).map { count in
            let second = TimeInterval(count * 2)
            return SpeechRegion(start: second + 0.00003, end: second + 1.00005)
        }
        let map = VadSegmentMap(segments: regions, sampleRate: 16000)
        var audio = [Float](repeating: 0, count: 600 * 16000)
        audio[598 * 16000 + 8000] = 1

        let heardAt = try XCTUnwrap(map.extractSpeechSamples(from: audio).firstIndex(of: 1))

        let time = TimeInterval(heardAt) / 16000
        let back = try XCTUnwrap(map.remapTimestamps([TimestampedSegment(start: time, end: time, text: "Word")]).first)
        XCTAssertEqual(back.start, 598.5, accuracy: 0.0001)
    }

    /// Many cuts, and the last region still begins in the audio where the map says.
    func testTheMapCountsTheSamplesThatAreCutOut() throws {
        let chunk: TimeInterval = 0.256
        let speech: [SpeechRegion] = (1 ... 300).map { count in
            let start = TimeInterval(count * 9) * chunk
            return SpeechRegion(start: start, end: start + chunk)
        }
        let map = VadSegmentMap(
            segments: FluidVAD.keepingSilence(0.75, around: speech, audioDuration: 700), sampleRate: 16000,
        )
        let last = try XCTUnwrap(map.segments.last)
        var audio = [Float](repeating: 0, count: 700 * 16000)
        let marked = Int((last.start * 16000).rounded())
        audio[marked] = 1

        let extracted = map.extractSpeechSamples(from: audio)

        let heardAt = try XCTUnwrap(extracted.firstIndex(of: 1))
        let expected: TimeInterval = map.trimmedDuration - last.duration
        XCTAssertEqual(TimeInterval(heardAt) / 16000, expected, accuracy: 1e-6)
        XCTAssertEqual(extracted.count, Int((map.trimmedDuration * 16000).rounded()))
    }

    // MARK: - How much silence is kept

    func testSilenceIsKeptOnBothSidesOfSpeech() {
        let kept = FluidVAD.keepingSilence(
            1, around: [SpeechRegion(start: 10, end: 14), SpeechRegion(start: 50, end: 56)], audioDuration: 60,
        )

        XCTAssertEqual(kept.map(\.start), [9, 49])
        XCTAssertEqual(kept.map(\.end), [15, 57])
        XCTAssertEqual(kept.map(\.leadIn), [1, 1])
        XCTAssertEqual(kept.map(\.leadOut), [1, 1])
    }

    func testKeptSilenceEndsWithTheRecording() {
        // The detector counts in whole chunks, so its last region can run past the audio.
        let kept = FluidVAD.keepingSilence(
            1, around: [SpeechRegion(start: 0.25, end: 3), SpeechRegion(start: 8, end: 10.25)], audioDuration: 10,
        )

        XCTAssertEqual(kept.map(\.start), [0, 7])
        XCTAssertEqual(kept.map(\.end), [4, 10])
        XCTAssertEqual(kept.map(\.leadIn), [0.25, 1])
        XCTAssertEqual(kept.map(\.leadOut), [1, 0])
    }

    func testAShortPauseStaysAsLongAsItWas() {
        let kept = FluidVAD.keepingSilence(
            1, around: [SpeechRegion(start: 10, end: 14), SpeechRegion(start: 15.5, end: 20)], audioDuration: 60,
        )

        XCTAssertEqual(kept.map(\.start), [9])
        XCTAssertEqual(kept.map(\.end), [21])
        XCTAssertEqual(kept.map(\.leadIn), [1])
        XCTAssertEqual(kept.map(\.leadOut), [1])
    }

    /// 1.5 s apart, so the kept silences touch and nothing is cut.
    func testRegionsThatJustTouchBecomeOne() {
        let kept = FluidVAD.keepingSilence(
            0.75, around: [SpeechRegion(start: 10, end: 14), SpeechRegion(start: 15.5, end: 20)], audioDuration: 60,
        )

        XCTAssertEqual(kept.map(\.start), [9.25])
        XCTAssertEqual(kept.map(\.end), [20.75])
    }

    /// Measured: with 0.5 s the default Whisper model ran 24 of 384 turns into a
    /// neighbour, with 0.75 s 3, and 1 s was no better. Twice this has to stay
    /// above the pause that ends a segment.
    func testTheSilenceKeptIsTheOneMeasured() {
        XCTAssertEqual(FluidVAD.keptSilenceSeconds, 0.75)
        XCTAssertGreaterThan(2 * FluidVAD.keptSilenceSeconds, TimestampedSegment.pauseSplitSeconds)
    }
}
