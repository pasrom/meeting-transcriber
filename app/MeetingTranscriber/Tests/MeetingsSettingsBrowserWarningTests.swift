@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import UserNotifications
import ViewInspector
import XCTest

/// Wiring test for the browser-consent warning: `BrowserConsentReadinessTests`
/// owns the decision logic, this only proves the Meetings tab actually renders it.
///
/// It exists because the failure it guards against is invisible by construction:
/// with notifications denied the browser-meeting toggle looks enabled, detection
/// keeps firing, and nothing is ever recorded. Settings is the only surface that
/// can say so, since warning by notification would depend on the very channel
/// that is broken.
@MainActor
final class MeetingsSettingsBrowserWarningTests: XCTestCase {
    /// Isolated defaults per call, torn down by the test itself — the idiom
    /// `makeRPCTestState()` uses, which needs no stored properties, no
    /// setUp/tearDown overrides and no implicitly-unwrapped optionals.
    private func makeSettings(browserMeetings: Bool) throws -> AppSettings {
        let suiteName = "MeetingsSettingsBrowserWarningTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(DefaultsSuite.open(suiteName))
        addTeardownBlock { DefaultsSuite.remove(suiteName) }
        let settings = AppSettings(defaults: suite)
        settings.watchBrowserMeetings = browserMeetings
        return settings
    }

    /// Authorised and fully visible, then override the one setting under test.
    private func visibility(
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

    private func warningText(
        browserMeetings: Bool,
        visibility: NotificationVisibility?,
    ) throws -> String? {
        let view = try MeetingsSettingsView(
            settings: makeSettings(browserMeetings: browserMeetings),
            notificationVisibility: visibility,
        )
        let found = try? view.inspect().find(viewWithAccessibilityIdentifier: A11yID.browserConsentWarning)
        return try found?.text().string()
    }

    func test_deniedNotifications_showTheWarning() throws {
        let text = try warningText(browserMeetings: true, visibility: visibility(authorization: .denied))
        let warning = try XCTUnwrap(text, "denied notifications must warn in the Meetings tab")
        XCTAssertTrue(warning.lowercased().contains("record"), warning)
    }

    func test_authorizedNotifications_showNoWarning() throws {
        XCTAssertNil(try warningText(browserMeetings: true, visibility: visibility()))
    }

    func test_browserWatchingOff_showsNoWarningEvenWhenDenied() throws {
        XCTAssertNil(try warningText(
            browserMeetings: false,
            visibility: visibility(authorization: .denied),
        ))
    }

    /// The regression this whole change is about: authorisation says yes, the
    /// alert style says no banner, and the old view saw only the first half.
    func test_authorizedButNoBanner_showsTheWarning() throws {
        let text = try warningText(browserMeetings: true, visibility: visibility(alertStyle: .none))
        let warning = try XCTUnwrap(text, "an invisible prompt must warn in the Meetings tab")
        XCTAssertTrue(warning.lowercased().contains("record"), warning)
    }

    /// Before the first permission check the status is unknown. Guessing either
    /// way is wrong: claiming a problem would cry wolf on every launch, and
    /// claiming health would hide a real one, so render nothing until it is read.
    func test_unknownAuthorization_showsNoWarningYet() throws {
        XCTAssertNil(try warningText(browserMeetings: true, visibility: nil))
    }

    /// The Meetings tab is reached through `SettingsView`, so the value has to
    /// survive one more hop than the tests above exercise. Without this, passing
    /// nil (or the wrong property) from the scene would go unnoticed.
    func test_settingsView_forwardsAuthorizationToTheMeetingsTab() throws {
        let view = try SettingsView(
            settings: makeSettings(browserMeetings: true),
            navigator: SettingsNavigator(),
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
            cohereEngine: CohereEngine(),
            updateChecker: nil,
            notificationVisibility: visibility(authorization: .denied),
            recognitionStatsLog: RecognitionStatsLog(),
            stageTimingLog: StageTimingLog(),
            recordingsDeleted: { _ in nil },
            recordingsDeletedByFolder: { _ in nil },
        )
        let warning = try view.detailView(for: .meetings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.browserConsentWarning)
        XCTAssertTrue(try warning.text().string().lowercased().contains("record"))
    }
}
