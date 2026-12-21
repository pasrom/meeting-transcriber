@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
import XCTest

/// The built-in mic's raw array state (issue #1090) reaching the user: once
/// per recording, as its own notice rather than a capture fault, because the
/// channel still delivers audio, only far quieter and noisier.
@MainActor
final class MicRawArrayNoticeTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private var noticeBody: String {
        ChannelHealthController.micRawArrayAlert.body
    }

    private func tick(_ controller: ChannelHealthController, _ recorder: MockRecorder, through seconds: TimeInterval) {
        for offset in stride(from: 0.0, through: seconds, by: 1.0) {
            controller.applyTick(recorder: recorder, now: t0.addingTimeInterval(offset))
        }
    }

    func testTheStateIsToldOncePerRecording() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        controller.simulateStartForTests()
        recorder.micEnteredRawArrayState = true
        tick(controller, recorder, through: 60)

        let notices = notifier.calls.filter { $0.body == noticeBody }
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(notices.first?.title, ChannelHealthController.micRawArrayAlert.title)
        XCTAssertEqual(notices.first?.urgency, .timeSensitive, "the first one in this launch")
        XCTAssertNil(controller.micFault, "a degraded track is not a capture fault")
    }

    /// Time-sensitive is reserved for what the user can act on now. For
    /// someone who always calls on the built-in mic and speakers this state is
    /// the normal case, so only the first notice of a launch pierces Focus.
    func testTheNextRecordingIsToldAgainButNoLongerTimeSensitive() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        controller.simulateStartForTests()
        recorder.micEnteredRawArrayState = true
        tick(controller, recorder, through: 5)
        controller.stop()

        controller.simulateStartForTests()
        tick(controller, recorder, through: 5)
        controller.stop()
        controller.simulateStartForTests()
        tick(controller, recorder, through: 5)

        let notices = notifier.calls.filter { $0.body == noticeBody }
        XCTAssertEqual(notices.map(\.urgency), [.timeSensitive, .standard, .standard])
    }

    /// A new launch is a new controller, which may pierce Focus once again.
    func testANewLaunchMayBeTimeSensitiveAgain() {
        for _ in 0 ..< 2 {
            let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
            controller.simulateStartForTests()
            recorder.micEnteredRawArrayState = true
            tick(controller, recorder, through: 5)
            XCTAssertEqual(notifier.calls.filter { $0.body == noticeBody }.map(\.urgency), [.timeSensitive])
        }
    }

    /// The notice follows the recording-long latch, not the live reading: a
    /// stretch on the array that ended before the poll saw it is still in the
    /// track, and is still told.
    func testTheNoticeFollowsTheLatchNotTheLiveReading() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        controller.simulateStartForTests()
        recorder.micEnteredRawArrayState = true
        recorder.micOnRawArray = false
        tick(controller, recorder, through: 5)

        XCTAssertEqual(notifier.calls.filter { $0.body == noticeBody }.count, 1)
    }

    func testAMicrophoneNotInTheStateIsNotTold() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        controller.simulateStartForTests()
        tick(controller, recorder, through: 60)

        XCTAssertFalse(notifier.calls.contains { $0.body == noticeBody })
    }

    func testARecordingWithoutAMicrophoneIsNotTold() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        controller.simulateStartForTests(channels: .appOnly)
        recorder.micEnteredRawArrayState = true
        tick(controller, recorder, through: 5)

        XCTAssertFalse(notifier.calls.contains { $0.body == noticeBody })
    }

    // MARK: - Boosted (issue #1090)

    private var boostedBody: String {
        ChannelHealthController.micRawArrayBoostedAlert.body
    }

    /// With the boost on, the track was put right, so the notice says so,
    /// once per recording and without piercing Focus.
    func testABoostedRecordingIsToldItWasBoostedInsteadOfDegraded() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        controller.simulateStartForTests()
        recorder.micEnteredRawArrayState = true
        recorder.micRawArrayBoosted = true
        tick(controller, recorder, through: 60)

        let notices = notifier.calls.filter { $0.body == boostedBody }
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(notices.first?.title, ChannelHealthController.micRawArrayBoostedAlert.title)
        XCTAssertEqual(notices.first?.urgency, .standard)
        XCTAssertFalse(notifier.calls.contains { $0.body == noticeBody }, "not the degraded notice")
    }

    /// The boosted notice does not spend the launch's one time-sensitive
    /// notice: a later recording with the boost off is still told urgently.
    func testABoostedNoticeLeavesTheTimeSensitiveOneUnspent() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        controller.simulateStartForTests()
        recorder.micEnteredRawArrayState = true
        recorder.micRawArrayBoosted = true
        tick(controller, recorder, through: 5)
        controller.stop()

        recorder.micRawArrayBoosted = false
        controller.simulateStartForTests()
        tick(controller, recorder, through: 5)

        XCTAssertEqual(notifier.calls.filter { $0.body == noticeBody }.map(\.urgency), [.timeSensitive])
    }

    func testTheBoostedCopyIsFactual() {
        let alert = ChannelHealthController.micRawArrayBoostedAlert
        XCTAssertEqual(alert.title, "Microphone Level Boosted")
        XCTAssertTrue(alert.body.contains("voice processing"), alert.body)
        XCTAssertTrue(alert.body.contains("built-in microphone"), alert.body)
        XCTAssertTrue(alert.body.lowercased().contains("background noise"), alert.body)
        XCTAssertTrue(alert.body.contains("external microphone"), alert.body)
        XCTAssertFalse(alert.body.contains("\u{2014}"), "no em dash in user-facing copy")
    }

    /// Says what happened and what avoids it, without claiming it was fixed.
    func testTheCopyNamesTheCauseAndTheWaysAround() {
        let body = noticeBody
        XCTAssertTrue(body.contains("built-in microphone"), body)
        XCTAssertTrue(body.contains("voice processing"), body)
        XCTAssertTrue(body.contains("quieter and noisier"), body)
        XCTAssertTrue(body.contains("built-in speakers"), body)
        XCTAssertTrue(body.contains("external microphone"), body)
        XCTAssertFalse(body.lowercased().contains("fixed"), body)
        XCTAssertFalse(body.contains("\u{2014}"), "no em dash in user-facing copy")
    }
}
