@testable import AudioTapLib
import Foundation
import XCTest

/// From the ticks of a track's first buffer to the time of day.
final class RecordedTimeTests: XCTestCase {
    private static let start = Date(timeIntervalSince1970: 1_777_000_000)
    private static let startTicks: UInt64 = secondsToMachTicks(5000)

    /// A recording of `ticked` seconds by the host clock and `passed` by the wall clock.
    private func recorded(ticked: Double, passed: Double) -> RecordedTime {
        RecordedTime(
            start: ClockReading(date: Self.start, ticks: Self.startTicks),
            end: ClockReading(date: Self.start.addingTimeInterval(passed), ticks: Self.startTicks + secondsToMachTicks(ticked)),
        )
    }

    private func date(at seconds: Double, in time: RecordedTime) -> Date? {
        date(at: seconds, firstBufferAt: seconds, in: time)
    }

    private func date(at seconds: Double, firstBufferAt first: Double, in time: RecordedTime) -> Date? {
        time.date(
            ofFileStart: machTicksToSeconds(Self.startTicks) + seconds, firstBuffer: secondsToMachTicks(machTicksToSeconds(Self.startTicks) + first),
        )
    }

    func testTicksBecomeTheTimeOfDay() throws {
        let date = try XCTUnwrap(date(at: 90.25, in: recorded(ticked: 600, passed: 600)))

        XCTAssertEqual(date.timeIntervalSince(Self.start), 90.25, accuracy: 0.001)
    }

    /// The clocks are never read at the same instant, and the wall clock is
    /// corrected in small steps all day.
    func testASmallDifferenceBetweenTheClocksIsAccepted() {
        XCTAssertNotNil(date(at: 1, in: recorded(ticked: 600, passed: 600.9)))
        XCTAssertNotNil(date(at: 1, in: recorded(ticked: 600, passed: 599.1)))
    }

    /// The host clock stands still while the Mac sleeps, and so do the tracks:
    /// what follows the sleep has another offset to the time of day than what
    /// came before.
    func testARecordingTheMacSleptInHasNoTimeOfDay() {
        XCTAssertNil(date(at: 1, in: recorded(ticked: 600, passed: 630)))
    }

    func testARecordingWhoseWallClockWasSetBackHasNoTimeOfDay() {
        XCTAssertNil(date(at: 1, in: recorded(ticked: 600, passed: 590)))
    }

    func testATrackWithoutAudioHasNoStart() {
        let time = recorded(ticked: 600, passed: 600)
        XCTAssertNil(time.date(ofFileStart: nil, firstBuffer: Self.startTicks + 1))
        XCTAssertNil(time.date(ofFileStart: machTicksToSeconds(Self.startTicks) + 1, firstBuffer: 0))
    }

    func testATimeOutsideTheRecordingIsNoStart() {
        let time = recorded(ticked: 600, passed: 600)
        XCTAssertNil(date(at: -0.1, in: time))
        XCTAssertNil(date(at: 600.1, in: time))
        XCTAssertNotNil(date(at: 599.9, in: time))
    }

    /// Something came and is not in the file, or the stamp is wrong.
    func testAFileThatBeginsLongAfterTheFirstBufferHasNoStart() {
        let time = recorded(ticked: 600, passed: 600)
        XCTAssertNil(date(at: 30, firstBufferAt: 0.5, in: time))
        XCTAssertNil(date(at: 0.5, firstBufferAt: 30, in: time))
        XCTAssertNotNil(date(at: 1.3, firstBufferAt: 0.5, in: time))
    }
}
