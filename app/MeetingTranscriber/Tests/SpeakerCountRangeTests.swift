@testable import Core
@testable import MeetingTranscriber
import XCTest

/// The speaker-count range: normalisation, the coupled bound edits and the
/// cap clamp.
final class SpeakerCountRangeTests: XCTestCase {
    func testAutoHasNoBounds() {
        XCTAssertTrue(SpeakerCountRange.auto.isAuto)
        XCTAssertNil(SpeakerCountRange.auto.exactCount)
        XCTAssertFalse(SpeakerCountRange(min: 3, max: nil).isAuto)
    }

    func testEqualBoundsAreAnExactCount() {
        XCTAssertEqual(SpeakerCountRange.exactly(4).exactCount, 4)
        XCTAssertEqual(SpeakerCountRange(min: 4, max: 4), .exactly(4))
        XCTAssertNil(SpeakerCountRange(min: 3, max: 5).exactCount)
        XCTAssertNil(SpeakerCountRange(min: 3, max: nil).exactCount)
        XCTAssertNil(SpeakerCountRange(min: nil, max: 3).exactCount)
    }

    func testABoundBelowOneIsNoBound() {
        XCTAssertEqual(SpeakerCountRange(min: 0, max: -2), .auto)
        XCTAssertEqual(SpeakerCountRange(min: 0, max: 6), SpeakerCountRange(min: nil, max: 6))
        XCTAssertEqual(SpeakerCountRange.exactly(0), .auto)
    }

    /// FluidAudio's own resolution: a minimum above the maximum drops to it.
    func testAMinimumAboveTheMaximumDropsToIt() {
        let range = SpeakerCountRange(min: 9, max: 5)
        XCTAssertEqual(range.min, 5)
        XCTAssertEqual(range.max, 5)
    }

    func testRaisingTheMinimumPastTheMaximumRaisesTheMaximum() {
        let range = SpeakerCountRange(min: 2, max: 4).withMin(6)
        XCTAssertEqual(range, SpeakerCountRange(min: 6, max: 6))
        XCTAssertEqual(SpeakerCountRange(min: 2, max: 8).withMin(5), SpeakerCountRange(min: 5, max: 8))
        XCTAssertEqual(SpeakerCountRange(min: 2, max: nil).withMin(12), SpeakerCountRange(min: 12, max: nil))
        XCTAssertEqual(SpeakerCountRange(min: 2, max: 8).withMin(0), SpeakerCountRange(min: nil, max: 8))
    }

    func testLoweringTheMaximumBelowTheMinimumLowersTheMinimum() {
        let range = SpeakerCountRange(min: 6, max: 9).withMax(3)
        XCTAssertEqual(range, SpeakerCountRange(min: 3, max: 3))
        XCTAssertEqual(SpeakerCountRange(min: 2, max: 9).withMax(5), SpeakerCountRange(min: 2, max: 5))
        XCTAssertEqual(SpeakerCountRange(min: 2, max: 9).withMax(0), SpeakerCountRange(min: 2, max: nil))
    }

    func testClampLowersEachBoundToTheCap() {
        XCTAssertEqual(SpeakerCountRange(min: 6, max: 14).clamped(toCap: 4), .exactly(4))
        XCTAssertEqual(SpeakerCountRange(min: 2, max: 14).clamped(toCap: 8), SpeakerCountRange(min: 2, max: 8))
        XCTAssertEqual(SpeakerCountRange(min: 12, max: nil).clamped(toCap: 8), SpeakerCountRange(min: 8, max: nil))
        XCTAssertEqual(SpeakerCountRange.auto.clamped(toCap: 4), .auto)
        XCTAssertEqual(SpeakerCountRange(min: 3, max: 6).clamped(toCap: 20), SpeakerCountRange(min: 3, max: 6))
    }
}
