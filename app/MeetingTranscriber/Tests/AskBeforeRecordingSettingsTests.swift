@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import XCTest

/// The detectors' hold-back, which lets the loop keep an app out of a poll.
@MainActor
final class AskBeforeRecordingSettingsTests: XCTestCase {
    // MARK: - Detectors

    func testAHeldBackAppLeavesTheOtherAppsCountsAlone() {
        let detector = MicInputDetector(confirmationCount: 2)
        detector.windowListProvider = { [] }
        detector.processProvider = {
            [
                .init(bundleID: "com.apple.avconferenced", pid: 100, isRunningInput: true),
                .init(bundleID: "net.whatsapp.WhatsApp", pid: 101, isRunningInput: true),
            ]
        }

        detector.holdBack(["FaceTime"])
        XCTAssertNil(detector.checkOnce(), "first poll: nothing is confirmed yet")
        XCTAssertEqual(detector.checkOnce()?.pattern.appName, "WhatsApp")

        detector.holdBack([])
        XCTAssertEqual(detector.checkOnce()?.pattern.appName, "FaceTime", "counted all along")
    }

    func testAHeldBackAssertionAppIsNotReturnedButStaysActive() {
        let detector = PowerAssertionDetector(confirmationCount: 1)
        detector.windowListProvider = { [] }
        detector.assertionProvider = {
            PowerAssertionFixture.assertions((pid: 700, processName: "MSTeams", assertName: "Microsoft Teams Call in progress"))
        }

        let meeting = detector.checkOnce()
        XCTAssertEqual(meeting?.pattern.appName, "Microsoft Teams")

        detector.holdBack(["Microsoft Teams"])
        XCTAssertNil(detector.checkOnce())
        XCTAssertEqual(meeting.map(detector.isMeetingActive), true, "held back is not gone")
    }
}
