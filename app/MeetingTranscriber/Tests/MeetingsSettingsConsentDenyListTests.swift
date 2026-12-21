@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// Wiring test for the never-record list in the Meetings tab.
/// `ConsentDenyListTests` owns the list logic; this only proves the tab
/// renders the rows and that Remove writes back, which is the user's only way
/// to undo a "Never for this app" they regret.
@MainActor
final class MeetingsSettingsConsentDenyListTests: XCTestCase {
    private func makeSettings(browserMeetings: Bool, denied: [String]) throws -> AppSettings {
        let suiteName = "MeetingsSettingsConsentDenyListTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(DefaultsSuite.open(suiteName))
        addTeardownBlock { DefaultsSuite.remove(suiteName) }
        let settings = AppSettings(defaults: suite)
        settings.watchBrowserMeetings = browserMeetings
        settings.consentDeniedApps = denied
        return settings
    }

    private func view(browserMeetings: Bool, denied: [String]) throws -> MeetingsSettingsView {
        try MeetingsSettingsView(
            settings: makeSettings(browserMeetings: browserMeetings, denied: denied),
            notificationVisibility: nil,
        )
    }

    func testSectionIsHiddenWhenNothingIsDenied() throws {
        // A permanently empty box in a settings tab is noise; the section only
        // has a reason to exist once there is something to undo.
        let view = try view(browserMeetings: true, denied: [])
        XCTAssertNil(
            try? view.inspect().find(viewWithAccessibilityIdentifier: A11yID.consentDenyListSection),
        )
    }

    func testSectionStaysVisibleWhenBrowserWatchingIsOff() throws {
        // Deliberately NOT gated on the browser toggle, though today only
        // browser meetings can add an entry. The gate the deny list hangs off is
        // `requiresRecordingConsent`, a general pattern property, so as soon as
        // another app adopts it a denial made there would become impossible to
        // undo behind a browser-specific switch. Emptiness is the only condition
        // for hiding it.
        let view = try view(browserMeetings: false, denied: ["Fjordfox"])
        XCTAssertNotNil(
            try? view.inspect().find(viewWithAccessibilityIdentifier: A11yID.consentDenyListSection),
        )
    }

    func testDeniedAppsAreListed() throws {
        let view = try view(browserMeetings: true, denied: ["Fjordfox", "Slack"])
        XCTAssertNotNil(
            try? view.inspect().find(viewWithAccessibilityIdentifier: A11yID.consentDenyListSection),
        )
        XCTAssertNotNil(
            try? view.inspect().find(viewWithAccessibilityIdentifier: A11yID.consentDeniedAppRemove(0)),
        )
        XCTAssertNotNil(
            try? view.inspect().find(viewWithAccessibilityIdentifier: A11yID.consentDeniedAppRemove(1)),
        )
    }

    /// An entry is what the detector calls the app: mostly its name, sometimes
    /// its bundle ID. Either way the row shows the installed app.
    func testAnEntryIsFoundByBundleIDAndByName() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("NeverRecordedApp-\(UUID().uuidString)")
        let app = folder.appendingPathComponent("Fjordfox.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let byBundleID = { $0 == "com.example.fjordfox" ? app : nil }

        for entry in ["com.example.fjordfox", "Fjordfox"] {
            let found = NeverRecordedApp(entry: entry, folders: [folder], appWithBundleID: byBundleID)
            XCTAssertEqual(found.name, "Fjordfox")
            XCTAssertEqual(found.url?.standardizedFileURL.path, app.standardizedFileURL.path)
        }

        let path = "../\(folder.lastPathComponent)/Fjordfox"
        XCTAssertNil(NeverRecordedApp(entry: path, folders: [folder], appWithBundleID: byBundleID).url, "a path is no app name")
    }

    func testAnEntryOfAnAppThatIsNotInstalledShowsAsItIs() {
        for entry in ["com.example.gone", "Gone", ""] {
            let gone = NeverRecordedApp(entry: entry, folders: [URL(fileURLWithPath: "/Applications")]) { _ in nil }
            XCTAssertEqual(gone.name, entry)
            XCTAssertNil(gone.url)
        }
    }

    func testAnEntryIsLookedUpOnce() {
        var asked: [String] = []
        let lookup = NeverRecordedAppLookup { entry in
            asked.append(entry)
            return NeverRecordedApp(entry: entry, folders: []) { _ in nil }
        }
        for entry in ["Fjordfox", "Slack", "Fjordfox"] {
            XCTAssertEqual(lookup.app(for: entry).name, entry)
        }
        XCTAssertEqual(asked, ["Fjordfox", "Slack"])
    }

    func testTheListHasASectionOfItsOwn() throws {
        let shown = try SettingsCatalogPane(.meetings, view(browserMeetings: true, denied: ["Fjordfox"]))
        XCTAssertEqual(shown.sections, [.appsToWatch, .askBeforeRecording, .browserMeetings, .neverRecordedApps, .detection])
        XCTAssertEqual(shown.texts[.neverRecordedApps]?.contains("Fjordfox"), true)
        let empty = try SettingsCatalogPane(.meetings, view(browserMeetings: true, denied: []))
        XCTAssertEqual(empty.sections, [.appsToWatch, .askBeforeRecording, .browserMeetings, .detection])
    }

    func testBrowserMeetingsSayThatTheAppAsksFirst() throws {
        let shown = try SettingsCatalogPane(.meetings, view(browserMeetings: false, denied: []))
        XCTAssertEqual(shown.texts[.browserMeetings]?.contains { $0.contains("The app asks first and records only if you agree.") }, true)
    }

    func testRemoveIdentifiersCarryNoAppNames() throws {
        // `GET /ui/tree` publishes identifiers unredacted because they are
        // app-set. An app name here would expose which apps the user refused to
        // have recorded to any holder of the local automation token.
        let view = try view(browserMeetings: true, denied: ["Fjordfox", "Slack"])
        for app in ["Fjordfox", "Slack"] {
            XCTAssertNil(
                try? view.inspect().find(viewWithAccessibilityIdentifier: "consentDeniedAppRemove.\(app)"),
                "\(app): the row identifier must not carry the app name",
            )
        }
    }

    func testRemoveWritesBackAndLeavesTheOtherEntries() throws {
        let settings = try makeSettings(browserMeetings: true, denied: ["Fjordfox", "Slack"])
        let view = MeetingsSettingsView(
            settings: settings,
            notificationVisibility: nil,
        )
        try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.consentDeniedAppRemove(0))
            .button()
            .tap()
        XCTAssertEqual(settings.consentDeniedApps, ["Slack"])
    }
}
