@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import UserNotifications
import ViewInspector
import XCTest

/// The setting, the detectors' hold-back and the General tab rows behind "Ask
/// before recording". `AskBeforeRecordingTests` covers the watch loop that uses
/// them.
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

    // MARK: - General tab

    private func visibility(_ authorization: UNAuthorizationStatus) -> NotificationVisibility {
        NotificationVisibility(
            authorization: authorization,
            alert: .enabled,
            alertStyle: .banner,
            timeSensitive: .enabled,
            scheduledDelivery: .disabled,
        )
    }

    private func toggle(_ app: String, in view: GeneralSettingsView) throws -> InspectableView<ViewType.Toggle> {
        let row = try XCTUnwrap(view.askableApps.firstIndex(of: app), "\(app) has no row")
        return try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.askBeforeRecordingToggle(row))
            .find(ViewType.Toggle.self)
    }

    func testEachWatchedNativeAppHasASwitchThatSetsIt() throws {
        let settings = try makeIsolatedSettings()
        settings.watchWhatsApp = true
        settings.watchBrowserMeetings = true
        let view = GeneralSettingsView(settings: settings, notificationVisibility: nil)

        try toggle("WhatsApp", in: view).tap()
        XCTAssertEqual(settings.askBeforeRecordingApps, ["WhatsApp"])
        try toggle("WhatsApp", in: view).tap()
        XCTAssertEqual(settings.askBeforeRecordingApps, [])

        XCTAssertTrue(view.askableApps.contains("Microsoft Teams"))
        XCTAssertFalse(view.askableApps.contains("FaceTime"), "not watched")
        XCTAssertFalse(view.askableApps.contains("Browser Meetings"), "browser meetings always ask")
    }

    private func askFirstWarningShown(askingFirst: [String], authorization: UNAuthorizationStatus) throws -> Bool {
        let settings = try makeIsolatedSettings()
        settings.watchWhatsApp = true
        settings.askBeforeRecordingApps = askingFirst
        let view = GeneralSettingsView(settings: settings, notificationVisibility: visibility(authorization))
        return (try? view.inspect().find(viewWithAccessibilityIdentifier: A11yID.askBeforeRecordingWarning)) != nil
    }

    func testWarnsWhenAnAskingAppsQuestionCannotBeSeen() throws {
        XCTAssertTrue(try askFirstWarningShown(askingFirst: ["WhatsApp"], authorization: .denied))
        XCTAssertFalse(try askFirstWarningShown(askingFirst: ["WhatsApp"], authorization: .authorized))
        XCTAssertFalse(try askFirstWarningShown(askingFirst: [], authorization: .denied))
        XCTAssertFalse(try askFirstWarningShown(askingFirst: ["FaceTime"], authorization: .denied), "not watched")
    }
}
