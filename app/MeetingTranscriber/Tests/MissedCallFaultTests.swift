@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
import XCTest

/// What the user hears when a recording has nothing of a call that another
/// process carries (issue #1148): one notification as soon as the capture layer
/// says so, and no second one that says less. When the capture layer says so
/// is pinned in AudioTapLib.
@MainActor
final class MissedCallFaultTests: XCTestCase {
    private let window: TimeInterval = 90
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - The monitor

    func testItIsReportedAtOnceAndOnce() {
        var monitor = ChannelFaultMonitor(window: window)
        XCTAssertEqual(
            monitor.update(ages: .unknown, gaveUp: false, elapsedSinceStart: 10, corroborated: false, missesRunningCall: true),
            .missesRunningCall,
        )
        XCTAssertNil(monitor.update(
            ages: .unknown, gaveUp: false, elapsedSinceStart: 11, corroborated: true, missesRunningCall: true,
        ))
    }

    /// The report at the end of the window says that nothing arrives, which
    /// the user has been told with the likely reason.
    func testNoBuffersIsNotReportedOnTopOfIt() {
        var monitor = ChannelFaultMonitor(window: window)
        _ = monitor.update(ages: .unknown, gaveUp: false, elapsedSinceStart: 10, corroborated: false, missesRunningCall: true)
        XCTAssertNil(monitor.update(
            ages: .unknown, gaveUp: false, elapsedSinceStart: window, corroborated: true, missesRunningCall: true,
        ))
    }

    /// The call was somebody else's, and then the recorded app joined its own
    /// while its tap delivers nothing (issue #693). The warning that was
    /// wrong must not swallow the one that is right.
    func testNoBuffersIsReportedOnceTheMissedCallNoLongerHolds() {
        var monitor = ChannelFaultMonitor(window: window)
        _ = monitor.update(ages: .unknown, gaveUp: false, elapsedSinceStart: 10, corroborated: false, missesRunningCall: true)
        XCTAssertEqual(
            monitor.update(ages: .unknown, gaveUp: false, elapsedSinceStart: 120, corroborated: false), .noBuffers,
        )
    }

    /// The app began to play after all, and its tap died later: a new failure.
    func testATrackThatDeliveredAfterItIsJudgedLikeAnyOther() {
        var monitor = ChannelFaultMonitor(window: window)
        _ = monitor.update(ages: .unknown, gaveUp: false, elapsedSinceStart: 10, corroborated: false, missesRunningCall: true)
        XCTAssertEqual(
            monitor.update(
                ages: ChannelSignalAges(secondsSinceLastBuffer: window, secondsSinceLastEnergy: window),
                gaveUp: false, elapsedSinceStart: 600, corroborated: true,
            ),
            .noBuffers,
        )
    }

    func testAGiveUpIsStillReportedAfterItAndEndsIt() {
        var monitor = ChannelFaultMonitor(window: window)
        _ = monitor.update(ages: .unknown, gaveUp: false, elapsedSinceStart: 10, corroborated: false, missesRunningCall: true)
        XCTAssertEqual(
            monitor.update(ages: .unknown, gaveUp: true, elapsedSinceStart: 20, corroborated: false, missesRunningCall: true),
            .gaveUp,
        )
        var gaveUpFirst = ChannelFaultMonitor(window: window)
        _ = gaveUpFirst.update(ages: .unknown, gaveUp: true, elapsedSinceStart: 5, corroborated: false)
        XCTAssertNil(gaveUpFirst.update(
            ages: .unknown, gaveUp: true, elapsedSinceStart: 10, corroborated: false, missesRunningCall: true,
        ))
    }

    /// The recorded app plays after all and its track cannot be written: the
    /// warning, true a moment ago, must not swallow that audio is being lost.
    func testAFailedWriteIsReportedWhileTheWarningStands() {
        var monitor = ChannelFaultMonitor(window: window)
        _ = monitor.update(ages: .unknown, gaveUp: false, elapsedSinceStart: 10, corroborated: false, missesRunningCall: true)
        XCTAssertEqual(
            monitor.update(
                ages: .unknown, gaveUp: false, elapsedSinceStart: 20, corroborated: false,
                writeFailure: .diskFull, missesRunningCall: true,
            ),
            .diskFull,
        )
    }

    /// `/state` keeps the fault reported last, so the warning must not follow.
    func testAFailedWriteGoesFirstAndEndsIt() {
        var monitor = ChannelFaultMonitor(window: window)
        for (elapsed, expected) in [(10.0, ChannelFault.writeFailed), (11, nil)] {
            XCTAssertEqual(
                monitor.update(
                    ages: .unknown, gaveUp: false, elapsedSinceStart: elapsed, corroborated: false,
                    writeFailure: .other, missesRunningCall: true,
                ),
                expected,
            )
        }
    }

    func testItIsNotReportedAfterNoBuffers() {
        var monitor = ChannelFaultMonitor(window: window)
        XCTAssertEqual(
            monitor.update(ages: .unknown, gaveUp: false, elapsedSinceStart: window, corroborated: false), .noBuffers,
        )
        XCTAssertNil(monitor.update(
            ages: .unknown, gaveUp: false, elapsedSinceStart: 120, corroborated: false, missesRunningCall: true,
        ))
    }

    func testTheNextRecordingIsReportedAnew() {
        var monitor = ChannelFaultMonitor(window: window)
        _ = monitor.update(ages: .unknown, gaveUp: false, elapsedSinceStart: 10, corroborated: false, missesRunningCall: true)
        monitor.reset()
        XCTAssertEqual(
            monitor.update(ages: .unknown, gaveUp: false, elapsedSinceStart: 10, corroborated: false, missesRunningCall: true),
            .missesRunningCall,
        )
    }

    // MARK: - The copy

    /// What to do first, since a banner cuts the rest, with the app's name,
    /// which tells the reader whether it is their call. Without the
    /// output-device lever, which rebuilds a tap that works.
    func testTheAlertLeadsWithTheRemedyAndNamesTheApp() {
        let alert = ChannelHealthController.captureAlert(
            channel: .app, fault: .missesRunningCall, everCarriedSignal: false, otherApp: "Other Caller",
        )
        XCTAssertEqual(alert.title, "Capture Channel Silent")
        XCTAssertTrue(alert.body.hasPrefix("If your call is in Other Caller, stop this recording and record that app instead."), alert.body)
        XCTAssertFalse(alert.body.contains("Control Center"), alert.body)
        XCTAssertFalse(alert.body.contains(SystemSettingsPaths.screenRecording), alert.body)
    }

    /// It has benign readings, so it does not pierce a Focus.
    func testTheAlertIsNotTimeSensitive() {
        let alert = ChannelHealthController.captureAlert(channel: .app, fault: .missesRunningCall, everCarriedSignal: false)
        XCTAssertEqual(alert.urgency, .standard)
    }

    // MARK: - Through the controller

    func testItReachesTheUserLongBeforeTheWindow() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        controller.simulateStartForTests()
        recorder.appLevelDBFS = -120
        recorder.micLevelDBFS = -20
        recorder.appSignalAges = .unknown
        recorder.micSignalAges = .deliveringSignalNow
        controller.applyTick(recorder: recorder, now: t0)
        XCTAssertNil(controller.appFault, "precondition: nothing arriving is not news yet")

        recorder.otherAppInCall = "Other Caller"
        for offset in stride(from: 10.0, through: 300, by: 10) {
            controller.applyTick(recorder: recorder, now: t0.addingTimeInterval(offset))
        }

        XCTAssertEqual(controller.appFault, .missesRunningCall)
        XCTAssertNil(controller.micFault, "it is the app channel's alone")
        let silent = notifier.calls.filter { $0.title == "Capture Channel Silent" }
        XCTAssertEqual(silent.map(\.body), [
            ChannelHealthController.missedCallMessage(otherApp: "Other Caller"),
        ])
    }

    /// The microphone's track cannot be written while the app track misses the
    /// call: two pieces of news, in either order.
    func testAFullDiskIsToldBesideIt() {
        for diskFirst in [true, false] {
            let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
            recorder.micLevelDBFS = -20
            recorder.appSignalAges = .unknown
            recorder.micSignalAges = .deliveringSignalNow
            for step in 0 ..< 2 {
                if (step == 0) == diskFirst { recorder.micWriteFailure = .diskFull } else { recorder.otherAppInCall = "Other Caller" }
                controller.applyTick(recorder: recorder, now: t0.addingTimeInterval(TimeInterval(step)))
            }
            XCTAssertEqual(Set(notifier.calls.map(\.title)), ["Audio Not Being Saved", "Capture Channel Silent"])
            XCTAssertEqual(notifier.calls.count, 2)
            XCTAssertEqual(controller.micFault, .diskFull)
            XCTAssertEqual(controller.appFault, .missesRunningCall)
        }
    }
}
