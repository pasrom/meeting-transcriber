@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import UserNotifications
import ViewInspector
import XCTest

/// The setting, the detectors' hold-back and the Meetings pane's rows behind "Ask
/// before recording". `AskBeforeRecordingTests` covers the watch loop that uses
/// them.
@MainActor
final class AskBeforeRecordingSettingsTests: XCTestCase {
    // MARK: - Setting

    func testNoAppAsksByDefaultAndTheChoiceSurvivesAReload() throws {
        let suite = "AskBeforeRecordingSettingsTests-\(getpid())-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
        addTeardownBlock { DefaultsSuite.remove(suite) }
        // Accounts of its own: the default ones are the user's Keychain items.
        func load() -> AppSettings {
            AppSettings(
                defaults: defaults, apiKeyAccount: "\(suite)-openAI", claudeAPIKeyAccount: "\(suite)-claude",
                notionAPIKeyAccount: "\(suite)-notion",
            )
        }
        let settings = load()
        XCTAssertEqual(settings.askBeforeRecordingApps, [])

        settings.askBeforeRecordingApps = ["FaceTime"]

        XCTAssertEqual(load().askBeforeRecordingApps, ["FaceTime"])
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

        detector.holdBack { $0.appName == "FaceTime" }
        XCTAssertNil(detector.checkOnce(), "first poll: nothing is confirmed yet")
        XCTAssertEqual(detector.checkOnce()?.pattern.appName, "WhatsApp")

        detector.holdBack { _ in false }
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

        detector.holdBack { $0.appName == "Microsoft Teams" }
        XCTAssertNil(detector.checkOnce())
        XCTAssertTrue(detector.isMeetingActive(meeting), "held back is not gone")
    }

    // MARK: - Meetings pane

    private func visibility(_ authorization: UNAuthorizationStatus) -> NotificationVisibility {
        NotificationVisibility(
            authorization: authorization,
            alert: .enabled,
            alertStyle: .banner,
            timeSensitive: .enabled,
            scheduledDelivery: .disabled,
        )
    }

    private func section(of view: MeetingsSettingsView) throws -> AskBeforeRecordingSection {
        try view.inspect().find(AskBeforeRecordingSection.self).actualView()
    }

    private func toggle(_ app: String, in view: MeetingsSettingsView) throws -> InspectableView<ViewType.Toggle> {
        let row = try XCTUnwrap(section(of: view).settings.askFirstRows.firstIndex { $0.first?.appName == app }, "\(app) has no row")
        return try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.askBeforeRecordingToggle(row))
            .find(ViewType.Toggle.self)
    }

    func testEachWatchedNativeAppHasASwitchThatSetsIt() throws {
        let settings = try makeIsolatedSettings()
        settings.watchWhatsApp = true
        settings.watchBrowserMeetings = true
        let view = MeetingsSettingsView(settings: settings, notificationVisibility: nil)

        try toggle("WhatsApp", in: view).tap()
        XCTAssertEqual(settings.askBeforeRecordingApps, ["WhatsApp"])
        try toggle("WhatsApp", in: view).tap()
        XCTAssertEqual(settings.askBeforeRecordingApps, [])

        let apps = try section(of: view).settings.askFirstRows.compactMap(\.first?.appName)
        XCTAssertTrue(apps.contains("Microsoft Teams"))
        XCTAssertFalse(apps.contains("FaceTime"), "not watched")
        XCTAssertFalse(apps.contains("Browser Meetings"), "browser meetings always ask")
    }

    /// With every switch off, the pane has to say what that means.
    func testThePaneSaysThatWatchedAppsRecordWithoutAsking() throws {
        let view = try MeetingsSettingsView(settings: makeIsolatedSettings(), notificationVisibility: nil)
        let texts = try XCTUnwrap(SettingsCatalogPane(.meetings, view).texts[.askBeforeRecording])
        XCTAssertTrue(texts.contains("Watched apps are recorded without asking, except those switched on here."))
    }

    func testTheSectionIsGoneWhenNoNativeAppIsWatched() throws {
        let settings = try makeIsolatedSettings()
        settings.watchBrowserMeetings = true
        let view = MeetingsSettingsView(settings: settings, notificationVisibility: nil)
        XCTAssertTrue(try SettingsCatalogPane(.meetings, view).sections.contains(.askBeforeRecording))

        settings.watchTeams = false
        settings.watchZoom = false
        settings.watchWebex = false
        XCTAssertFalse(try SettingsCatalogPane(.meetings, view).sections.contains(.askBeforeRecording))
    }

    private func askFirstWarningShown(askingFirst: [String], authorization: UNAuthorizationStatus) throws -> Bool {
        let settings = try makeIsolatedSettings()
        settings.watchWhatsApp = true
        settings.askBeforeRecordingApps = askingFirst
        let view = MeetingsSettingsView(settings: settings, notificationVisibility: visibility(authorization))
        return (try? view.inspect().find(viewWithAccessibilityIdentifier: A11yID.askBeforeRecordingWarning)) != nil
    }

    func testWarnsWhenAnAskingAppsQuestionCannotBeSeen() throws {
        XCTAssertTrue(try askFirstWarningShown(askingFirst: ["WhatsApp"], authorization: .denied))
        XCTAssertFalse(try askFirstWarningShown(askingFirst: ["WhatsApp"], authorization: .authorized))
        XCTAssertFalse(try askFirstWarningShown(askingFirst: [], authorization: .denied))
        XCTAssertFalse(try askFirstWarningShown(askingFirst: ["FaceTime"], authorization: .denied), "not watched")
    }
}
