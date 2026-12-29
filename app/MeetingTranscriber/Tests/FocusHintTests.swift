@testable import Core
@testable import MeetingTranscriber
import UserNotifications
import ViewInspector
import XCTest

/// The line in the Meetings pane saying that a Focus can hide the question
/// before a recording: where it stands, and that it stands there once.
@MainActor
final class FocusHintTests: XCTestCase {
    private static let seen = visibility()

    private static func visibility(
        authorization: UNAuthorizationStatus = .authorized,
        alertStyle: UNAlertStyle = .banner,
        timeSensitive: UNNotificationSetting = .enabled,
    ) -> NotificationVisibility {
        NotificationVisibility(
            authorization: authorization,
            alert: .enabled,
            alertStyle: alertStyle,
            timeSensitive: timeSensitive,
            scheduledDelivery: .disabled,
        )
    }

    private func pane(
        whatsApp: WatchChoice, browser: Bool, visibility: NotificationVisibility? = seen,
    ) throws -> SettingsCatalogPane {
        let settings = try makeIsolatedSettings()
        let row = try XCTUnwrap(settings.watchedAppRows.first { $0.builtIn?.setting == .watchWhatsApp })
        settings.setWatchChoice(whatsApp, for: row)
        settings.watchBrowserMeetings = browser
        return try SettingsCatalogPane(
            .meetings, MeetingsSettingsView(settings: settings, notificationVisibility: visibility),
        )
    }

    /// One entry per hint drawn.
    private func sections(_ pane: SettingsCatalogPane) -> [SettingsSection] {
        pane.sectionViews.flatMap { view in
            view.findAll { (try? $0.accessibilityIdentifier()) == A11yID.focusHint }
                .compactMap { _ in SettingsCatalogPane.section(of: view) }
        }
    }

    func testItStandsOnceWhereTheAppAsks() throws {
        let expected: [(WatchChoice, Bool, [SettingsSection])] = [
            (.off, false, []),
            (.automatic, false, []),
            (.askFirst, false, [.appsToWatch]),
            (.off, true, [.browserMeetings]),
            (.automatic, true, [.browserMeetings]),
            (.askFirst, true, [.appsToWatch]),
        ]
        for (whatsApp, browser, place) in expected {
            XCTAssertEqual(try sections(pane(whatsApp: whatsApp, browser: browser)), place, "\(whatsApp), browser \(browser)")
        }
    }

    func testAnAddedAppThatAsksFirstBringsItToo() throws {
        let settings = try makeIsolatedSettings()
        settings.watchAddedApp("com.example.app")
        let row = try XCTUnwrap(settings.watchedAppRows.first { $0.builtIn == nil })
        settings.setWatchChoice(.askFirst, for: row)
        let view = MeetingsSettingsView(settings: settings, notificationVisibility: Self.seen)
        XCTAssertEqual(try sections(SettingsCatalogPane(.meetings, view)), [.appsToWatch])
    }

    /// The warning box is about the same question and comes first: while no
    /// question is shown at all, a Focus changes nothing.
    func testItWaitsWhileTheWarningBoxStands() throws {
        let hidden = [
            Self.visibility(authorization: .denied),
            Self.visibility(alertStyle: .none),
            Self.visibility(timeSensitive: .disabled),
        ]
        for visibility in hidden {
            for (whatsApp, browser) in [(WatchChoice.askFirst, false), (.off, true), (.askFirst, true)] {
                let pane = try pane(whatsApp: whatsApp, browser: browser, visibility: visibility)
                XCTAssertEqual(sections(pane), [], "\(whatsApp), browser \(browser), \(visibility.logDescription)")
                XCTAssertFalse(
                    Set(pane.identifiers).isDisjoint(with: [A11yID.askBeforeRecordingWarning, A11yID.browserConsentWarning]),
                    "without the box the pane would say nothing",
                )
            }
        }
    }

    /// A build without the Time Sensitive entitlement, and the moment before the
    /// first check: no box in either case.
    func testItStandsWhenTheAppKnowsOfNoProblem() throws {
        for visibility in [Self.visibility(timeSensitive: .notSupported), nil] {
            XCTAssertEqual(try sections(pane(whatsApp: .askFirst, browser: false, visibility: visibility)), [.appsToWatch])
            XCTAssertEqual(try sections(pane(whatsApp: .off, browser: true, visibility: visibility)), [.browserMeetings])
        }
    }

    func testItNamesTheRemedyAndOpensTheFocusSettings() throws {
        for (whatsApp, browser) in [(WatchChoice.askFirst, false), (.off, true)] {
            let root = try pane(whatsApp: whatsApp, browser: browser).root
            XCTAssertEqual(
                try root.find(viewWithAccessibilityIdentifier: A11yID.focusHint).text().string(),
                "With a Focus such as Do Not Disturb, macOS may hide this question. "
                    + "Allow notifications from Meeting Transcriber in that Focus.",
            )
            let link = try root.find(viewWithAccessibilityIdentifier: A11yID.focusSettingsLink).link()
            XCTAssertEqual(try link.labelView().text().string(), "Open Focus Settings\u{2026}")
            XCTAssertEqual(try link.url().absoluteString, "x-apple.systempreferences:com.apple.Focus-Settings.extension")
        }
    }

    func testTheSearchLeadsToTheSettingsItIsAbout() {
        for query in ["focus", "do not disturb"] {
            let hits = SettingsSearch.groups(for: query) { _ in true }.flatMap(\.hits).map(\.setting)
            XCTAssertTrue(hits.contains(.askBeforeRecordingApps), query)
            XCTAssertTrue(hits.contains(.watchBrowserMeetings), query)
        }
    }
}
