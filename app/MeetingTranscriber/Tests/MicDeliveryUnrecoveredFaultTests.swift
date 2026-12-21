@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
import XCTest

/// What the user hears when the microphone's delivery watch stops rebuilding
/// an engine that still delivers from another device or at the wrong rate
/// (issue #1107): one "Capture Channel Faulty" notification, through the same
/// fault monitor and notification path as the other channel faults. The
/// channel keeps delivering signal, so none of the silence faults fires, and
/// before this the cap was only a log line.
@MainActor
final class MicDeliveryUnrecoveredFaultTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let body = ChannelHealthController.faultMessage(
        channel: .mic, fault: .deliveryUnrecovered, everCarriedSignal: true,
    )

    func testTheMonitorReportsItAtOnceAndOnceWithoutCorroboration() {
        var monitor = ChannelFaultMonitor(window: 90)
        XCTAssertEqual(
            monitor.update(
                ages: .deliveringSignalNow, gaveUp: false, elapsedSinceStart: 0,
                corroborated: false, deliveryUnrecovered: true,
            ),
            .deliveryUnrecovered,
        )
        XCTAssertNil(monitor.update(
            ages: .deliveringSignalNow, gaveUp: false, elapsedSinceStart: 600,
            corroborated: true, deliveryUnrecovered: true,
        ))
    }

    /// A reset for the next recording re-arms it like every other report.
    func testAResetReArmsIt() {
        var monitor = ChannelFaultMonitor(window: 90)
        _ = monitor.update(
            ages: .deliveringSignalNow, gaveUp: false, elapsedSinceStart: 0,
            corroborated: false, deliveryUnrecovered: true,
        )
        monitor.reset()
        XCTAssertEqual(
            monitor.update(
                ages: .deliveringSignalNow, gaveUp: false, elapsedSinceStart: 0,
                corroborated: false, deliveryUnrecovered: true,
            ),
            .deliveryUnrecovered,
        )
    }

    func testItReachesTheUserOnceThroughTheController() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        recorder.micLevelDBFS = -20
        recorder.appLevelDBFS = -20
        recorder.micSignalAges = .deliveringSignalNow
        recorder.appSignalAges = .deliveringSignalNow

        controller.applyTick(recorder: recorder, now: t0)
        recorder.micDeliveryUnrecovered = true
        for offset in stride(from: 10.0, through: 120.0, by: 10.0) {
            _ = controller.applyTick(recorder: recorder, now: t0.addingTimeInterval(offset))
        }

        XCTAssertEqual(notifier.calls.filter { $0.body == body }.count, 1)
        XCTAssertEqual(notifier.calls.first { $0.body == body }?.title, "Capture Channel Faulty")
        XCTAssertEqual(controller.micFault, .deliveryUnrecovered)
    }

    /// What to do first, and no promise the copy cannot keep.
    func testTheMessageLeadsWithTheRemedy() {
        XCTAssertTrue(body.hasPrefix("Stop the recording and start it again."))
        XCTAssertTrue(body.contains("wrong speed"))
        XCTAssertFalse(body.contains("Restart Meeting Transcriber"), "the channel did not stop")
    }
}
