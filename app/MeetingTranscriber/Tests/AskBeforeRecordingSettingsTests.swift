@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import XCTest

/// The setting and the detectors' hold-back behind "Ask before recording".
/// `AskBeforeRecordingTests` covers the watch loop that uses them.
@MainActor
final class AskBeforeRecordingSettingsTests: XCTestCase {
    // MARK: - Setting

    func testNoAppAsksByDefaultAndTheChoiceSurvivesAReload() throws {
        let suite = "AskBeforeRecordingSettingsTests-\(getpid())-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
        addTeardownBlock { DefaultsSuite.remove(suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.askBeforeRecordingApps, [])

        settings.askBeforeRecordingApps = ["FaceTime"]

        XCTAssertEqual(AppSettings(defaults: defaults).askBeforeRecordingApps, ["FaceTime"])
    }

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

    func testAHeldBackAssertionAppIsNotReturnedButStaysActive() throws {
        let detector = PowerAssertionDetector(confirmationCount: 1)
        detector.windowListProvider = { [] }
        detector.assertionProvider = {
            PowerAssertionFixture.assertions((pid: 700, processName: "MSTeams", assertName: "Microsoft Teams Call in progress"))
        }

        let meeting = try XCTUnwrap(detector.checkOnce())
        XCTAssertEqual(meeting.pattern.appName, "Microsoft Teams")

        detector.holdBack(["Microsoft Teams"])
        XCTAssertNil(detector.checkOnce())
        XCTAssertTrue(detector.isMeetingActive(meeting), "held back is not gone")
    }
}
