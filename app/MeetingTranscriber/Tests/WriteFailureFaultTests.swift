@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
import XCTest

/// What the user hears when audio does not reach its file, a full disk above
/// all: one notification during the recording, through the fault monitor and
/// notification path of the other channel faults. The channels keep delivering
/// signal, so none of the silence faults fires.
@MainActor
final class WriteFailureFaultTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func update(
        _ monitor: inout ChannelFaultMonitor, at elapsed: TimeInterval,
        _ failure: TrackWriteFailure?, gaveUp: Bool = false,
    ) -> ChannelFault? {
        monitor.update(
            ages: .deliveringSignalNow, gaveUp: gaveUp, elapsedSinceStart: elapsed,
            corroborated: false, writeFailure: failure,
        )
    }

    func testTheMonitorReportsItAtOnceAndOnceWithoutCorroboration() {
        var monitor = ChannelFaultMonitor(window: 90)
        XCTAssertNil(update(&monitor, at: 0, nil))
        XCTAssertEqual(update(&monitor, at: 1, .diskFull), .diskFull)
        XCTAssertNil(update(&monitor, at: 600, .diskFull))
    }

    func testAnotherErrorIsNotCalledAFullDisk() {
        var monitor = ChannelFaultMonitor(window: 90)
        XCTAssertEqual(update(&monitor, at: 0, .other), .writeFailed)
    }

    func testAResetReArmsIt() {
        var monitor = ChannelFaultMonitor(window: 90)
        _ = update(&monitor, at: 0, .diskFull)
        monitor.reset()
        XCTAssertEqual(update(&monitor, at: 0, .diskFull), .diskFull)
    }

    /// A give-up says the channel is gone for good; "saving continues" after
    /// it would be wrong.
    func testItIsNotReportedAfterAGiveUp() {
        var monitor = ChannelFaultMonitor(window: 90)
        XCTAssertEqual(update(&monitor, at: 0, .diskFull, gaveUp: true), .gaveUp)
        XCTAssertNil(update(&monitor, at: 1, .diskFull, gaveUp: true))
    }

    /// A full disk fails both tracks, a moment apart.
    func testBothTracksFailingAreOneNotification() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        recorder.micLevelDBFS = -20
        recorder.appLevelDBFS = -20

        recorder.micWriteFailure = .diskFull
        controller.applyTick(recorder: recorder, now: t0)
        XCTAssertEqual(notifier.calls.map(\.title), ["Audio Not Being Saved"])
        XCTAssertEqual(controller.micFault, .diskFull)
        XCTAssertNil(controller.appFault)

        recorder.appWriteFailure = .diskFull
        controller.applyTick(recorder: recorder, now: t0.addingTimeInterval(1))
        XCTAssertEqual(notifier.calls.count, 1)
        XCTAssertEqual(controller.appFault, .diskFull, "/state still says it of both")
    }

    /// The microphone cannot tell a full disk for certain, the app track can.
    /// Whichever is asked first, the text is the one the user can act on.
    func testTheFullDiskIsNamedWhicheverTrackKnowsIt() {
        for (mic, app) in [(TrackWriteFailure.other, TrackWriteFailure.diskFull), (.diskFull, .other)] {
            let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
            recorder.micWriteFailure = mic
            recorder.appWriteFailure = app
            controller.applyTick(recorder: recorder, now: t0)
            XCTAssertEqual(notifier.calls.count, 1)
            XCTAssertTrue(notifier.calls.first?.body.hasPrefix("The disk is full") ?? false)
            XCTAssertEqual(controller.micFault, mic == .diskFull ? .diskFull : .writeFailed)
        }
    }

    /// The next recording is told again.
    func testTheNextRecordingIsToldAgain() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        recorder.appWriteFailure = .diskFull
        controller.applyTick(recorder: recorder, now: t0)
        controller.stop()
        controller.applyTick(recorder: recorder, now: t0.addingTimeInterval(100))
        XCTAssertEqual(notifier.calls.map(\.title), ["Audio Not Being Saved", "Audio Not Being Saved"])
    }

    func testItReachesTheUserOnceThroughTheController() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        recorder.micLevelDBFS = -20
        recorder.appLevelDBFS = -20

        controller.applyTick(recorder: recorder, now: t0)
        XCTAssertTrue(notifier.calls.isEmpty)
        recorder.appWriteFailure = .diskFull
        for offset in stride(from: 10.0, through: 120.0, by: 10.0) {
            _ = controller.applyTick(recorder: recorder, now: t0.addingTimeInterval(offset))
        }

        XCTAssertEqual(notifier.calls.map(\.title), ["Audio Not Being Saved"])
        XCTAssertEqual(notifier.calls.first?.urgency, .timeSensitive)
        XCTAssertEqual(controller.appFault, .diskFull)
        XCTAssertNil(controller.micFault)
    }

    /// The disk is named only when it is known to be full, and neither text
    /// speaks of one track alone.
    func testOnlyAFullDiskIsNamed() {
        let full = ChannelHealthController.faultMessage(channel: .app, fault: .diskFull, everCarriedSignal: true)
        let other = ChannelHealthController.faultMessage(channel: .app, fault: .writeFailed, everCarriedSignal: true)
        XCTAssertTrue(full.hasPrefix("The disk is full"))
        XCTAssertTrue(full.contains("Free up space"))
        XCTAssertFalse(other.lowercased().contains("disk"))
        XCTAssertFalse(other.lowercased().contains("space"))
        for text in [full, other] {
            XCTAssertTrue(text.contains("this recording"))
            XCTAssertFalse(text.contains("meeting app"))
        }
    }
}
