@testable import AudioTapLib
import XCTest

/// Which frames of the track were captured while muted, on a clock of 1000
/// frames a second.
final class MicMuteScheduleTests: XCTestCase {
    private let margin = Int(MicMuteSchedule.unmuteMargin * 1000)

    /// What `schedule` zeroes of `frames` captured at `start`, written.
    private func write(_ frames: Int, at start: Double, to schedule: inout MicMuteSchedule) -> [Range<Int>] {
        defer { schedule.noteTrackLength(schedule.timeline.position + Double(frames) / 1000) }
        return schedule.advance(from: start, frames: frames, rate: 1000)
    }

    func testABlockIsSplitAtTheToggles() {
        var schedule = MicMuteSchedule()
        XCTAssertTrue(schedule.toggle(true, at: 10.125))
        XCTAssertTrue(schedule.toggle(false, at: 10.25))
        XCTAssertEqual(write(1000, at: 10, to: &schedule), [125 ..< 250 + margin])
        XCTAssertEqual(schedule.timeline.closed.map(\.start), [0.125])
        XCTAssertEqual(schedule.timeline.closed[0].end, 0.25 + MicMuteSchedule.unmuteMargin, accuracy: 0.0001)
        XCTAssertEqual(write(100, at: 11, to: &schedule), [])
    }

    /// The backlog of a held-up writer: both toggles are long made when the
    /// audio from between them gets written.
    func testWhatIsWrittenLateIsJudgedByWhenItWasCaptured() {
        var schedule = MicMuteSchedule()
        _ = schedule.toggle(true, at: 11)
        _ = schedule.toggle(false, at: 12)
        XCTAssertEqual(write(1000, at: 10, to: &schedule), [])
        XCTAssertEqual(write(1000, at: 11, to: &schedule), [0 ..< 1000])
        XCTAssertEqual(write(1000, at: 12, to: &schedule), [0 ..< margin])
    }

    func testAMuteAgainWithinTheMarginWasNeverLifted() {
        var schedule = MicMuteSchedule()
        _ = schedule.toggle(true, at: 10)
        _ = schedule.toggle(false, at: 10.5)
        XCTAssertTrue(schedule.toggle(true, at: 10.6))
        XCTAssertEqual(write(2000, at: 10, to: &schedule), [0 ..< 2000])
        XCTAssertTrue(schedule.timeline.isMuted)
    }

    /// Captured at some time up to 11.1, with a mute in it that is over.
    func testWhatIsSilencedAsAWholeEndsWhereTheTogglesSay() {
        var schedule = MicMuteSchedule()
        _ = write(1000, at: 9, to: &schedule)
        _ = schedule.toggle(true, at: 10.1)
        _ = schedule.toggle(false, at: 10.2)
        XCTAssertEqual(schedule.advanceMuted(from: 11, frames: 100, rate: 1000), [0 ..< 100])
        schedule.noteTrackLength(1.1)
        XCTAssertEqual(schedule.timeline.closed, [MicMuteInterval(start: 1, end: 1.1)])
        XCTAssertEqual(write(100, at: 11.1, to: &schedule), [])

        _ = schedule.toggle(true, at: 11.25)
        XCTAssertEqual(schedule.advanceMuted(from: 11.2, frames: 100, rate: 1000), [0 ..< 100])
        XCTAssertTrue(schedule.timeline.isMuted, "that mute goes on")
    }

    func testOnlyAChangeCounts() {
        var schedule = MicMuteSchedule()
        XCTAssertFalse(schedule.toggle(false, at: 10))
        XCTAssertTrue(schedule.toggle(true, at: 10))
        XCTAssertFalse(schedule.toggle(true, at: 11))
    }

    /// What the recorder saves at a toggle, for a recording that crashes
    /// before the track gets there.
    func testATogglesTimelineSaysWhereItWillCome() {
        var schedule = MicMuteSchedule()
        _ = write(1000, at: 10, to: &schedule)
        _ = schedule.toggle(true, at: 11.5)
        XCTAssertNil(schedule.timeline.openSince)
        XCTAssertEqual(schedule.expected.openSince, 1.5)
        XCTAssertTrue(schedule.isMuted(before: 11.6))
        XCTAssertFalse(schedule.isMuted(before: 11.4))
    }
}
