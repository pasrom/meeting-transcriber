@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

@MainActor
final class MeetingTranscriberAppTests: XCTestCase {
    // MARK: - shouldAutoWatch

    func testWatchingStartsByItselfForTheFlagOrTheSetting() {
        func starts(_ setting: Bool, _ arguments: [String], _ environment: [String: String] = [:]) -> Bool {
            MeetingTranscriberApp.shouldAutoWatch(
                autoWatchSetting: setting, commandLineArgs: arguments, environment: environment,
            )
        }
        XCTAssertTrue(starts(false, ["app", "--auto-watch"]))
        XCTAssertTrue(starts(true, ["app"]))
        XCTAssertFalse(starts(false, ["app"]))
        XCTAssertFalse(starts(true, ["app", "--auto-watch"], ["MEETINGTRANSCRIBER_DEBUG_SUPPRESS_AUTOWATCH": "1"]))
    }

    // MARK: - reportPreviousExit (issue #703)

    /// The one outcome that reaches the user: a marker whose process is gone.
    /// The notification carries the notice's title and the window.
    func testAnUncleanPreviousExitIsReportedWithItsWindow() throws {
        let notifier = RecordingNotifier()
        let lastAlive = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-09T10:52:00Z"))
        let now = lastAlive.addingTimeInterval(3 * 3600)

        MeetingTranscriberApp.reportPreviousExit(.unclean(lastAlive: lastAlive), to: notifier, now: now)

        XCTAssertEqual(notifier.calls.count, 1)
        XCTAssertEqual(notifier.calls.first?.title, PreviousExitNotice.title)
        XCTAssertEqual(notifier.calls.first?.body, PreviousExitNotice(lastAlive: lastAlive, now: now).body)
    }

    /// A clean quit is the normal launch and must stay silent, or the notice
    /// becomes noise the user learns to dismiss before the launch it matters.
    func testACleanPreviousExitIsNotReported() {
        let notifier = RecordingNotifier()

        MeetingTranscriberApp.reportPreviousExit(.clean, to: notifier)

        XCTAssertTrue(notifier.calls.isEmpty)
    }

    /// A second instance is not a crash, so opening the app twice must not
    /// claim it was down.
    func testAStillRunningInstanceIsNotReported() {
        let notifier = RecordingNotifier()

        MeetingTranscriberApp.reportPreviousExit(.stillRunning(pid: 4242), to: notifier)

        XCTAssertTrue(notifier.calls.isEmpty)
    }

    /// Both launch lines are read from an exported log, where a hidden value
    /// leaves no way to tell how long the app was gone or which copy is running.
    func testThePreviousExitLinesShowTheirValuesInTheDiagnosticLog() throws {
        let lastAlive = try XCTUnwrap(ISO8601DateFormatter().date(from: "2001-02-03T04:05:06Z"))
        let since = Date()

        MeetingTranscriberApp.reportPreviousExit(.unclean(lastAlive: lastAlive), to: RecordingNotifier())
        MeetingTranscriberApp.reportPreviousExit(.stillRunning(pid: 987_654), to: RecordingNotifier())

        let messages = DiagnosticLogStore.shared.snapshot(since: since).map(\.message)
        XCTAssertTrue(
            messages.contains("previous_run_ended_without_quit lastAlive=2001-02-03 04:05:06 +0000"), "\(messages)",
        )
        XCTAssertTrue(messages.contains("another_instance_running pid=987654"), "\(messages)")
    }

    // MARK: - openRecordApp

    @MainActor
    private final class MutableAppsProvider: RunningAppsProvider {
        var apps: [RunningApp]
        init(_ apps: [RunningApp]) { self.apps = apps }
        func runningApps() -> [RunningApp] { apps }
    }

    func testOpenRecordAppRefreshesPickerAndClearsNoticeBeforeBringingWindowToFront() {
        let chrome = RunningApp(id: 100, name: "Chrome", bundleIdentifier: "com.google.Chrome", icon: nil)
        let safari = RunningApp(id: 200, name: "Safari", bundleIdentifier: "com.apple.Safari", icon: nil)
        let provider = MutableAppsProvider([chrome])
        let picker = AppPickerState(appsProvider: provider)
        picker.refresh()
        picker.selectedApp = chrome

        // Simulate a failed Start from an earlier open so the unavailable notice is set,
        // then another app starts while the window is hidden.
        provider.apps = []
        XCTAssertNil(picker.resolveForStart())
        XCTAssertTrue(picker.selectedAppUnavailable)

        provider.apps = [safari]
        var broughtWindowID: String?
        var appsWhenBrought: [RunningApp] = []
        var unavailableWhenBrought = true

        MeetingTranscriberApp.openRecordApp(picker: picker) { id in
            broughtWindowID = id
            appsWhenBrought = picker.apps
            unavailableWhenBrought = picker.selectedAppUnavailable
        }

        XCTAssertEqual(broughtWindowID, "record-app")
        XCTAssertEqual(appsWhenBrought, [safari], "the picker must be refreshed before the hidden window comes forward")
        XCTAssertFalse(unavailableWhenBrought, "reopening the picker must clear a stale failed-start notice")
    }
}
