@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// While a recording waits for its call to come back, silence is no fault: it
/// would have ended before, and nobody would have been told anything.
@MainActor
final class BrowserDropoutWarningTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    /// Ticks once a second up to `last`; the call is missing from 16 s to 60 s.
    private func run(
        _ controller: ChannelHealthController, _ recorder: MockRecorder, _ seconds: ClosedRange<Int>, dropout: Bool = true,
    ) {
        for second in seconds {
            controller.applyTick(
                recorder: recorder, now: t0.addingTimeInterval(Double(second)),
                isCallMissing: dropout && (16 ... 60).contains(second),
            )
        }
    }

    func testARecordingWithoutItsCallIsNotReportedAsSilent() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        recorder.micLevelDBFS = -90
        recorder.appLevelDBFS = -120

        run(controller, recorder, 0 ... 89)
        XCTAssertEqual(notifier.calls.map(\.title), [])
        XCTAssertFalse(controller.recordingSilentActive)

        // Still silent for the whole window after the call is back.
        run(controller, recorder, 90 ... 92)
        XCTAssertEqual(notifier.calls.map(\.title), ["Recording Appears Silent"])
    }

    func testSpeechOnOneTrackDoesNotMakeTheOtherAFault() {
        for silent in [AudioChannel.app, .mic] {
            let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
            recorder.micLevelDBFS = silent == .mic ? -120 : -25
            recorder.appLevelDBFS = silent == .app ? -120 : -25
            if silent == .app {
                recorder.appSignalAges = ChannelHealthHarness.deliveringSilence
            } else {
                recorder.micSignalAges = ChannelHealthHarness.deliveringSilence
            }

            run(controller, recorder, 0 ... 89)
            XCTAssertEqual(notifier.calls.map(\.title), [])
            XCTAssertFalse(controller.appSilentActive || controller.micSilentActive)

            run(controller, recorder, 90 ... 92)
            XCTAssertEqual(silent == .app ? controller.appFault : controller.micFault, .digitalSilence)
            XCTAssertTrue(silent == .app ? controller.appSilentActive : controller.micSilentActive)
        }
    }

    /// The call may not come back, and then nobody would hear of it.
    func testAFaultThatNeedsNoSilenceIsToldWhileTheCallIsMissing() {
        let faults: [(MockRecorder) -> Void] = [
            { $0.appWriteFailure = .diskFull }, { $0.micWriteFailure = .diskFull }, { $0.appCaptureGaveUp = true },
            { $0.micCaptureGaveUp = true }, { $0.micDeliveryUnrecovered = true }, { $0.micEnteredRawArrayState = true },
            { $0.micCaptureStall = MicCaptureStall(isActive: true, count: 1) },
        ]
        for (index, breakIt) in faults.enumerated() {
            let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
            recorder.micLevelDBFS = -25
            recorder.appLevelDBFS = -120
            recorder.appSignalAges = ChannelHealthHarness.deliveringSilence
            run(controller, recorder, 0 ... 40)
            XCTAssertEqual(notifier.calls.map(\.title), [], "\(index)")

            breakIt(recorder)
            run(controller, recorder, 41 ... 41)
            XCTAssertEqual(notifier.calls.count, 1, "\(index)")
            run(controller, recorder, 42 ... 89)
            XCTAssertEqual(notifier.calls.count, 1, "told once, \(index)")
        }
    }

    /// Two reports that need no window, but are drawn from a silent app track.
    func testAReportDrawnFromSilenceWaitsForTheCall() {
        let reports: [(MockRecorder) -> Void] = [
            { $0.appSilentTrackWatchdogGaveUp = true }, { $0.otherAppInCall = "Zoom" },
        ]
        for (index, report) in reports.enumerated() {
            let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
            recorder.micLevelDBFS = -25
            recorder.appLevelDBFS = -120
            recorder.appSignalAges = ChannelHealthHarness.deliveringSilence
            run(controller, recorder, 0 ... 16)
            report(recorder)
            run(controller, recorder, 17 ... 60)
            XCTAssertEqual(notifier.calls.map(\.title), [], "\(index)")

            run(controller, recorder, 61 ... 61)
            XCTAssertEqual(notifier.calls.count, 1, "\(index)")
        }
    }

    /// The counter-test: the same silence in a call that is there.
    func testTheSameSilenceInACallIsReported() {
        let (controller, recorder, notifier, _) = ChannelHealthHarness.make(for: self)
        recorder.micLevelDBFS = -25
        recorder.appLevelDBFS = -120
        recorder.appSignalAges = ChannelHealthHarness.deliveringSilence

        run(controller, recorder, 0 ... 40, dropout: false)
        XCTAssertEqual(controller.appFault, .digitalSilence)
        XCTAssertEqual(notifier.calls.count, 1)
    }

    func testAWarningShownBeforeTheDropoutGoesOut() {
        let (controller, recorder, _, _) = ChannelHealthHarness.make(for: self)
        for (mic, app) in [(-25.0, -120.0), (-120, -25), (-120, -120)] {
            controller.simulateStartForTests()
            recorder.micLevelDBFS = mic
            recorder.appLevelDBFS = app
            controller.applyTick(recorder: recorder, now: t0)
            controller.applyTick(recorder: recorder, now: t0.addingTimeInterval(31))
            XCTAssertTrue(controller.micSilentActive || controller.appSilentActive || controller.recordingSilentActive)

            controller.applyTick(recorder: recorder, now: t0.addingTimeInterval(32), isCallMissing: true)
            XCTAssertFalse(controller.micSilentActive || controller.appSilentActive || controller.recordingSilentActive)
        }
    }

    // MARK: - From the loop to the monitor

    func testTheLoopSaysWhenItOnlyWaitsForTheCall() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchBrowserMeetings], askingFirst: [])
        rig.assertions = AskFirstRig.browserCall
        loop.start()
        defer { loop.stop() }
        await waitFor(rig.prompt.isOpen)
        rig.prompt.answer(.granted)
        await waitFor(rig.recorded == ["Google Chrome"])

        rig.assertions = [:]
        await rig.waitForPolls(3)
        rig.now += AskFirstRig.grace - 1
        await rig.waitForPolls(3)
        XCTAssertFalse(loop.isCallMissing, "within the grace period all is as before")
        rig.now += 2
        await waitFor(loop.isCallMissing)
        rig.assertions = AskFirstRig.browserCall
        await waitFor(!loop.isCallMissing)

        rig.assertions = [:]
        await rig.waitForPolls(3)
        rig.now += 30
        await waitFor(loop.isCallMissing)
        rig.now += 31
        await waitFor(loop.state == .watching)
        XCTAssertFalse(loop.isCallMissing)
    }

    func testTheMonitorOfARecordingFollowsTheLoop() async throws {
        let channelHealth = ChannelHealthController(
            notifier: SilentNotifier(), debounceSeconds: { 0 }, indicatorEnabled: { false },
        )
        let recorder = makeMockRecorder()
        recorder.micLevelDBFS = -120
        recorder.appLevelDBFS = -120
        let controller = try makeWatchingController(
            logDir: makeTempDirectory(prefix: "dropout"), makeRecorder: { recorder }, channelHealth: channelHealth,
        )
        controller.startManualRecording(pid: getpid(), appName: "Chrome", title: "Standup")
        addTeardownBlock { await controller.stopManualRecording() }
        await waitFor(channelHealth.recordingSilentActive)

        let loop = try XCTUnwrap(controller.watchLoop)
        loop.isCallMissing = true
        await waitFor(!channelHealth.recordingSilentActive)
        loop.isCallMissing = false
        await waitFor(channelHealth.recordingSilentActive)
    }
}
