@testable import Core
@testable import SpeechProcessing
import XCTest

/// Spelling rules whose words an engine cut into two segments. The engines cut
/// long sentences at a word count, so this hits any rule of several words. The
/// times and speakers of the segments must stay right.
final class TerminologySegmentBoundaryTests: XCTestCase {
    private func normalized(_ rules: String, _ segments: [TimestampedSegment]) -> [TimestampedSegment] {
        TerminologyNormalizer(rulesText: rules).normalize(segments)
    }

    private func pair(
        _ first: String, _ second: String, gap: TimeInterval = 0.1, speakers: (String, String) = ("", ""),
    ) -> [TimestampedSegment] {
        [
            TimestampedSegment(start: 0, end: 5, text: first, speaker: speakers.0),
            TimestampedSegment(start: 5 + gap, end: 9, text: second, speaker: speakers.1),
        ]
    }

    /// Two words become one, which can stand in one segment only: the one that
    /// held more of the phrase. No other word moves and the times stay.
    func testAPhraseCutInTwoIsReplacedInTheSegmentThatHeldMoreOfIt() {
        let first = normalized("Kubernetes => kuber netes", pair("wir nutzen kuber", "netes, und zwar gern"))
        XCTAssertEqual(first.map(\.text), ["wir nutzen Kubernetes,", "und zwar gern"])
        XCTAssertEqual(first.map(\.start), [0, 5.1])
        XCTAssertEqual(first.map(\.end), [5, 9])

        let second = normalized("Northstar => north starlight", pair("we use north", "starlight, every day"))
        XCTAssertEqual(second.map(\.text), ["we use", "Northstar, every day"])
    }

    /// As many words after as before: each stays in the segment it was said in.
    func testAPhraseWithTheSameNumberOfWordsKeepsEachWordInItsSegment() {
        let result = normalized("Kubernetes Cluster => kubernets kluster", pair("der kubernets", "kluster läuft"))
        XCTAssertEqual(result.map(\.text), ["der Kubernetes", "Cluster läuft"])
    }

    /// The canonical spelling is matched too, so it is protected from its own
    /// shorter variant across the cut, as within one segment.
    func testACanonicalPhraseCutInTwoIsNotExpandedAgain() {
        let segments = pair("der Kubernetes", "Cluster läuft")
        XCTAssertEqual(normalized("Kubernetes Cluster => Cluster", segments).map(\.text), segments.map(\.text))
    }

    /// A phrase cut into three, with a segment that held nothing else: that
    /// segment is gone and its time goes to the segment that took its words.
    func testASegmentLeftWithoutWordsGivesItsTimeToTheOneThatTookThem() {
        let segments = [
            TimestampedSegment(start: 0, end: 2, text: "we use north star"),
            TimestampedSegment(start: 2, end: 3, text: "suite."),
            TimestampedSegment(start: 3, end: 6, text: "It works."),
        ]
        let result = normalized("Northstar => north star suite", segments)
        XCTAssertEqual(result.map(\.text), ["we use Northstar.", "It works."])
        XCTAssertEqual(result.map(\.start), [0, 3])
        XCTAssertEqual(result.map(\.end), [3, 6])

        let leading = [
            TimestampedSegment(start: 1, end: 2, text: "north"),
            TimestampedSegment(start: 2, end: 6, text: "starlight works"),
        ]
        let moved = normalized("Northstar => north starlight", leading)
        XCTAssertEqual(moved.map(\.text), ["Northstar works"])
        XCTAssertEqual(moved.map(\.start), [1])
        XCTAssertEqual(moved.map(\.end), [6])
    }

    /// A pause, a sentence end, another speaker or a segment marked as a
    /// loudspeaker copy separates the words: they were not said as one phrase.
    /// Neither is a segment with estimated times joined to a timed one, because
    /// the gap between them says nothing about a pause.
    func testWordsThatDoNotBelongTogetherAreNotJoined() {
        let rules = "Northstar => north star"
        for segments in [
            pair("we use north", "star is out", gap: 1),
            pair("we went north.", "star is out"),
            pair("we use north", "star is out", speakers: ("Remote", "Me")),
        ] {
            XCTAssertEqual(normalized(rules, segments).map(\.text), segments.map(\.text))
        }
        var copy = pair("we use north", "star is out")
        copy[1].suppressed = true
        XCTAssertEqual(normalized(rules, copy).map(\.text), copy.map(\.text))
        var estimated = pair("we use north", "star is out")
        estimated[1].timesEstimated = true
        XCTAssertEqual(normalized(rules, estimated).map(\.text), estimated.map(\.text))
    }

    /// Two tracks are merged by time, so the other side's segment can stand
    /// between the two halves of one speaker's phrase.
    func testAPhraseIsFoundAcrossAnInterleavedSegmentOfTheOtherTrack() {
        let segments = [
            TimestampedSegment(start: 0, end: 5, text: "we use north", speaker: "Remote"),
            TimestampedSegment(start: 4, end: 5, text: "yes", speaker: "Me"),
            TimestampedSegment(start: 5.1, end: 9, text: "star daily", speaker: "Remote"),
        ]
        let result = normalized("Northstar => north star", segments)
        XCTAssertEqual(result.map(\.text), ["we use Northstar", "yes", "daily"])
        XCTAssertEqual(result.map(\.speaker), ["Remote", "Me", "Remote"])
        XCTAssertEqual(result.map(\.start), [0, 4, 5.1])
    }
}
