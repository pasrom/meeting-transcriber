@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import UserNotifications
import ViewInspector
import XCTest

/// The setting, the detectors' hold-back and the rows of Apps to Watch behind "Ask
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
        detector.knownProcesses.reader = PowerAssertionFixture.signed()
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

    private func picker(_ setting: SettingID, _ settings: AppSettings) throws -> InspectableView<ViewType.Picker> {
        try MeetingsSettingsView(settings: settings, notificationVisibility: nil).inspect()
            .find(viewWithAccessibilityIdentifier: setting.id)
            .find(ViewType.Picker.self)
    }

    /// What is stored from before there was a choice reads as what it did.
    func testAChoiceShowsWhatIsStored() throws {
        let settings = try makeIsolatedSettings()
        XCTAssertEqual(try picker(.watchTeams, settings).selectedValue(WatchChoice.self), WatchChoice.automatic, "watched by default")
        XCTAssertEqual(try picker(.watchWhatsApp, settings).selectedValue(WatchChoice.self), WatchChoice.off)

        settings.askBeforeRecordingApps = ["Microsoft Teams", "WhatsApp"]
        XCTAssertEqual(try picker(.watchTeams, settings).selectedValue(WatchChoice.self), WatchChoice.askFirst)
        XCTAssertEqual(try picker(.watchWhatsApp, settings).selectedValue(WatchChoice.self), WatchChoice.off, "an entry alone watches nothing")
        XCTAssertEqual(try picker(.watchZoom, settings).selectedValue(WatchChoice.self), WatchChoice.automatic)
    }

    func testAChoiceIsStoredAsTheSwitchAndTheEntry() throws {
        let settings = try makeIsolatedSettings()
        func choose(_ choice: WatchChoice) throws {
            try picker(.watchWhatsApp, settings).select(value: choice)
            XCTAssertEqual(try picker(.watchWhatsApp, settings).selectedValue(WatchChoice.self), choice)
        }

        try choose(.askFirst)
        XCTAssertTrue(settings.watchWhatsApp)
        XCTAssertEqual(settings.askBeforeRecordingApps, ["WhatsApp"])

        try choose(.automatic)
        XCTAssertTrue(settings.watchWhatsApp)
        XCTAssertEqual(settings.askBeforeRecordingApps, [])

        try choose(.off)
        XCTAssertFalse(settings.watchWhatsApp)
        XCTAssertEqual(settings.askBeforeRecordingApps, [])
        XCTAssertTrue(settings.watchTeams, "the other rows keep theirs")
    }

    /// An older version, or a script, turns the app on without naming a choice.
    func testAnAppTurnedOffStillAsksWhenSomethingElseTurnsItOn() throws {
        let settings = try makeIsolatedSettings()
        try picker(.watchWhatsApp, settings).select(value: WatchChoice.askFirst)
        try picker(.watchWhatsApp, settings).select(value: WatchChoice.off)
        settings.watchWhatsApp = true
        XCTAssertEqual(try picker(.watchWhatsApp, settings).selectedValue(WatchChoice.self), WatchChoice.askFirst)
    }

    /// Read by a watch loop at any moment, the app must not be on and without
    /// its question yet.
    func testAnAppIsSetToAskBeforeItIsWatched() throws {
        // Safe: the observer runs inside the assignment, on this thread.
        nonisolated(unsafe) let settings = try makeIsolatedSettings()
        nonisolated(unsafe) var entriesWhenWatched: [String] = []
        withObservationTracking { _ = settings.watchWhatsApp } onChange: {
            entriesWhenWatched = settings.askBeforeRecordingApps
        }
        try picker(.watchWhatsApp, settings).select(value: WatchChoice.askFirst)
        XCTAssertEqual(entriesWhenWatched, ["WhatsApp"])
    }

    func testBrowserMeetingsOfferNoChoiceSinceTheyAlwaysAsk() throws {
        let settings = try makeIsolatedSettings()
        settings.watchBrowserMeetings = true
        XCTAssertFalse(settings.watchedAppRows.flatMap(\.apps).contains(where: \.requiresRecordingConsent))
        let row = try MeetingsSettingsView(settings: settings, notificationVisibility: nil).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.watchBrowserToggle)
        XCTAssertNoThrow(try row.find(ViewType.Toggle.self))
    }

    func testThePaneSaysWhatHappensWithoutAnAnswer() throws {
        let view = try MeetingsSettingsView(settings: makeIsolatedSettings(), notificationVisibility: nil)
        let texts = try XCTUnwrap(SettingsCatalogPane(.meetings, view).texts[.appsToWatch])
        XCTAssertTrue(texts.contains("\"Ask first\" sends a notification when a call starts. Without an answer, nothing is recorded."))
    }

    func testThePaneSaysThatAnAppRecordedAutomaticallyCanAskToo() throws {
        let view = try MeetingsSettingsView(settings: makeIsolatedSettings(), notificationVisibility: nil)
        let texts = try XCTUnwrap(SettingsCatalogPane(.meetings, view).texts[.appsToWatch])
        let text = "Teams, Zoom and Webex also ask when set to \"Record automatically\", if the app is not signed by its maker."
        #if APPSTORE
            XCTAssertFalse(texts.contains(text))
        #else
            XCTAssertTrue(texts.contains(text))
        #endif
    }

    func testTheSearchLeadsToTheChoice() {
        for query in ["ask before recording", "Ask first", "record automatically", "automatic recording", "confirm", "private call"] {
            let hits = SettingsSearch.groups(for: query) { _ in true }.flatMap(\.hits)
            XCTAssertTrue(hits.contains { $0.setting == .askBeforeRecordingApps }, query)
        }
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
