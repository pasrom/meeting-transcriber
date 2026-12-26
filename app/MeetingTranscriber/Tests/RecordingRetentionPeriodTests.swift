import AppKit
@testable import Core
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector
import XCTest

/// "Delete after" in Settings → Recordings. A second after a change every
/// recording past the period is deleted for good, so the period has to be
/// settable first, and no value may act that was only passed on the way.
@MainActor
final class RecordingRetentionPeriodTests: XCTestCase {
    private func makeSettings(on: Bool) throws -> AppSettings {
        let settings = try makeIsolatedSettings()
        settings.recordingRetentionEnabled = on
        settings.recordingRetentionDays = 30
        return settings
    }

    func testThePeriodCanBeSetWhileNothingIsDeletedYet() throws {
        let settings = try makeSettings(on: false)
        let row = try RecordingRetentionRows(settings: settings).inspect()
        XCTAssertFalse(try row.find(viewWithAccessibilityIdentifier: A11yID.recordingRetentionDaysField).isDisabled())
        let stepper = try row.find(viewWithAccessibilityIdentifier: A11yID.recordingRetentionDaysStepper)
        XCTAssertFalse(stepper.isDisabled())
        try stepper.find(ViewType.Stepper.self).increment()
        XCTAssertEqual(settings.recordingRetentionDays, 31)
        XCTAssertFalse(settings.recordingRetentionEnabled)
    }

    /// The first digit of 90 is a period too.
    func testTypingActsOnlyOnceItIsConfirmed() throws {
        let settings = try makeSettings(on: true)
        let draft = RecordingRetentionPeriodDraft(settings: settings)
        let field = try RecordingRetentionRows(settings: settings, draft: draft).inspect().find(ViewType.TextField.self)
        for typed in ["9", "90"] {
            try field.setInput(typed)
            XCTAssertEqual(settings.recordingRetentionDays, 30, typed)
        }
        try field.callOnSubmit()
        XCTAssertEqual(settings.recordingRetentionDays, 90)
    }

    /// A click on a switch does not take the focus from the field, so the period
    /// in view would otherwise not be the one that deletes.
    func testSwitchingOnTakesWhatIsInTheField() throws {
        let settings = try makeSettings(on: false)
        let draft = RecordingRetentionPeriodDraft(settings: settings)
        let rows = try RecordingRetentionRows(settings: settings, draft: draft).inspect()
        try rows.find(ViewType.TextField.self).setInput("90")
        try rows.find(viewWithAccessibilityIdentifier: A11yID.recordingRetentionToggle).find(ViewType.Toggle.self).tap()
        XCTAssertTrue(settings.recordingRetentionEnabled)
        XCTAssertEqual(settings.recordingRetentionDays, 90)
    }

    /// Taking "-30" for 0, as the setting does, would delete everything.
    func testWhatIsNoPeriodIsPutBack() throws {
        let settings = try makeSettings(on: true)
        let draft = RecordingRetentionPeriodDraft(settings: settings)
        for typed in ["", "-30", "3651", "1.5", "a month"] {
            draft.text = typed
            draft.commit(to: settings)
            XCTAssertEqual(settings.recordingRetentionDays, 30, typed)
            XCTAssertEqual(draft.text, "30", typed)
        }
        for (typed, days) in [(" 7 ", 7), ("0", 0), ("3650", 3650)] {
            draft.text = typed
            draft.commit(to: settings)
            XCTAssertEqual(settings.recordingRetentionDays, days, typed)
        }
    }

    /// Closing the window only hides it, which the field does not notice.
    func testClosingTheWindowKeepsWhatWasTyped() throws {
        let settings = try makeSettings(on: false)
        let draft = RecordingRetentionPeriodDraft(settings: settings)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Form { RecordingRetentionRows(settings: settings, draft: draft) }.formStyle(.grouped))
        addTeardownBlock { @MainActor in window.close() }
        pump { draft.text == "30" }
        pump(timeout: 0.2) { false }
        draft.text = "90"
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertEqual(settings.recordingRetentionDays, 30, "another window")
        window.identifier = NSUserInterfaceItemIdentifier(Notification.settingsWindowID)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertEqual(settings.recordingRetentionDays, 90)
    }
}
