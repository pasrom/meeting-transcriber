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
        let row = try RecordingRetentionRows(settings: settings) { _ in 0 }.inspect()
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
        let shown = show(settings)
        for typed in ["7", "70"] {
            try shown.type(typed)
            XCTAssertEqual(settings.recordingRetentionDays, 30, typed)
        }
        try shown.pressReturn()
        XCTAssertEqual(settings.recordingRetentionDays, 70)
        XCTAssertNil(shown.draft.refusal)
    }

    // MARK: - Switching on

    /// The period in view has to be the one that deletes.
    func testSwitchingOnTakesWhatIsInTheField() throws {
        let settings = try makeSettings(on: false)
        let shown = show(settings)
        try shown.type("90")
        try shown.clickSwitch()
        XCTAssertTrue(settings.recordingRetentionEnabled)
        XCTAssertEqual(settings.recordingRetentionDays, 90)
    }

    /// Putting the old period back and switching on would delete by a period
    /// nobody asked for.
    func testSwitchingOnWithWhatIsNoPeriodStaysOff() throws {
        for typed in ["5000", "90 days", "1.000", "", "-30"] {
            let settings = try makeSettings(on: false)
            let shown = show(settings)
            try shown.type(typed)
            try shown.clickSwitch()
            XCTAssertFalse(settings.recordingRetentionEnabled, typed)
            XCTAssertEqual(settings.recordingRetentionDays, 30, typed)
            XCTAssertEqual(try shown.field.stringValue, "30", typed)
            XCTAssertEqual(try shown.toggle.state, .off, "the switch in view: \(typed)")
            XCTAssertEqual(shown.draft.refusal, .notSwitchedOn, typed)

            try shown.clickSwitch()
            XCTAssertTrue(settings.recordingRetentionEnabled, "with 30 in view and the reason read")
            XCTAssertNil(shown.draft.refusal)
        }
    }

    /// The click may take the focus from the field first, which puts the old
    /// period back before the switch is asked.
    func testSwitchingOnStaysOffAlsoWhenTheFieldWasLeftFirst() throws {
        let settings = try makeSettings(on: false)
        let shown = show(settings)
        try shown.type("5000")
        shown.leaveField()
        XCTAssertEqual(shown.draft.refusal, .noPeriod)
        try shown.clickSwitch()
        XCTAssertFalse(settings.recordingRetentionEnabled)
        XCTAssertEqual(shown.draft.refusal, .notSwitchedOn)
    }

    // MARK: - Leaving the field

    private enum Leaving: CaseIterable {
        case focus, pane, windowClosing, windowLosingTheKeyboard
    }

    private func leave(_ shown: Shown, by way: Leaving) {
        switch way {
        case .focus: shown.leaveField()

        case .pane: shown.window.contentView = NSView()

        case .windowClosing: shown.post(NSWindow.willCloseNotification)

        // Also what the window posts when another app comes to the front.
        case .windowLosingTheKeyboard: shown.window.resignKey()
        }
        pump(timeout: 0.2) { false }
    }

    /// Each way ends the editing by a path of its own, so each gets a window
    /// for what is refused and one for what is taken. Which periods those are
    /// is the draft's to decide, in the two tests after this one.
    func testEveryWayOfLeavingEndsTheEditing() throws {
        for way in Leaving.allCases {
            var settings = try makeSettings(on: true)
            var shown = show(settings)
            try shown.type("7")
            leave(shown, by: way)
            XCTAssertEqual(settings.recordingRetentionDays, 30, "\(way)")
            XCTAssertEqual(shown.draft.text, "30", "\(way)")
            XCTAssertEqual(shown.draft.refusal, .shorterWithoutReturn, "\(way)")

            settings = try makeSettings(on: true)
            shown = show(settings)
            try shown.type("90")
            leave(shown, by: way)
            XCTAssertEqual(settings.recordingRetentionDays, 90, "\(way)")
            XCTAssertNil(shown.draft.refusal, "\(way)")
        }
    }

    func testReturnTakesAShorterPeriodWhileDeletionIsOn() throws {
        let settings = try makeSettings(on: true)
        let shown = show(settings)
        try shown.type("7")
        try shown.pressReturn()
        XCTAssertEqual(settings.recordingRetentionDays, 7)
    }

    /// It deletes, so it takes more than turning to something else.
    func testAShorterPeriodCountsOnlyOnReturnWhileDeletionIsOn() throws {
        for typed in ["7", "0"] {
            let settings = try makeSettings(on: true)
            let draft = RecordingRetentionPeriodDraft(settings: settings) { _ in 0 }
            draft.text = typed
            draft.leave(to: settings)
            XCTAssertEqual(settings.recordingRetentionDays, 30, typed)
            XCTAssertEqual(draft.text, "30", typed)
            XCTAssertEqual(draft.refusal, .shorterWithoutReturn, typed)

            draft.text = typed
            draft.submit(to: settings)
            XCTAssertEqual(settings.recordingRetentionDays, Int(typed))
        }
    }

    func testALongerPeriodOrOneThatDeletesNothingYetIsTakenOnLeaving() throws {
        for (isOn, typed) in [(true, "90"), (false, "90"), (false, "7")] {
            let settings = try makeSettings(on: isOn)
            let draft = RecordingRetentionPeriodDraft(settings: settings) { _ in 0 }
            draft.text = typed
            draft.leave(to: settings)
            XCTAssertEqual(settings.recordingRetentionDays, Int(typed), "on: \(isOn)")
            XCTAssertNil(draft.refusal, "on: \(isOn)")
        }
    }

    func testAnotherWindowDoesNotEndTheEditing() throws {
        let settings = try makeSettings(on: false)
        let shown = show(settings)
        try shown.type("90")
        shown.window.identifier = nil
        shown.post(NSWindow.willCloseNotification)
        shown.window.resignKey()
        XCTAssertEqual(settings.recordingRetentionDays, 30)
        XCTAssertEqual(shown.draft.text, "90")
    }

    /// Taking "-30" for 0, as the setting does, would delete everything.
    func testWhatIsNoPeriodIsPutBack() throws {
        let settings = try makeSettings(on: true)
        let draft = RecordingRetentionPeriodDraft(settings: settings) { _ in 0 }
        for end in [draft.submit, draft.leave] {
            for typed in ["", "-30", "3651", "1.5", "a month"] {
                draft.text = typed
                end(settings)
                XCTAssertEqual(settings.recordingRetentionDays, 30, typed)
                XCTAssertEqual(draft.text, "30", typed)
                XCTAssertEqual(draft.refusal, .noPeriod, typed)
            }
        }
        for (typed, days) in [(" 7 ", 7), ("0", 0), ("3650", 3650)] {
            draft.text = typed
            draft.submit(to: settings)
            XCTAssertEqual(settings.recordingRetentionDays, days, typed)
            XCTAssertNil(draft.refusal)
        }
    }

    // MARK: - Saying why

    func testARefusalIsSaidUnderTheRowUntilTheNextEdit() throws {
        let settings = try makeSettings(on: true)
        let draft = RecordingRetentionPeriodDraft(settings: settings) { _ in 0 }
        let note = {
            try? RecordingRetentionRows(settings: settings, draft: draft).inspect()
                .find(viewWithAccessibilityIdentifier: A11yID.recordingRetentionRefusal).find(ViewType.Text.self).string()
        }
        XCTAssertNil(note())
        draft.text = "7"
        draft.leave(to: settings)
        XCTAssertEqual(note(), "Not changed. Press Return to use a shorter period.")
        draft.text = "x"
        XCTAssertNil(note())
        draft.submit(to: settings)
        XCTAssertEqual(note(), "Not changed. Enter a whole number of days from 0 to 3650.")
        settings.recordingRetentionEnabled = false
        draft.text = "x"
        draft.switchDeletion(on: true, in: settings)
        XCTAssertEqual(note(), "Not switched on. Enter a whole number of days from 0 to 3650, or switch it on again to use 30.")
    }

    func testTheHelpSaysWhatZeroDaysMeans() {
        XCTAssertTrue(SettingsHelp.recordingRetention.contains("With 0 days, a recording is deleted right after it was processed"))
    }

    // MARK: - In a window

    /// The rows in a window that says it is the Settings window, driven through
    /// the real field and switch.
    private struct Shown {
        let window: NSWindow
        let draft: RecordingRetentionPeriodDraft

        private func control<T: NSView>(_ type: T.Type, where matches: (T) -> Bool = { _ in true }) throws -> T {
            try XCTUnwrap(window.contentView?.descendants(of: type).first(where: matches))
        }

        @MainActor var field: NSTextField {
            get throws { try control(NSTextField.self) { $0.isEditable } }
        }

        @MainActor var toggle: NSSwitch {
            get throws { try control(NSSwitch.self) }
        }

        @MainActor
        func type(_ text: String) throws {
            let field = try field
            if field.currentEditor() == nil { window.makeFirstResponder(field) }
            settle()
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            settle()
        }

        @MainActor
        func pressReturn() throws {
            try XCTUnwrap(field.currentEditor()).doCommand(by: #selector(NSResponder.insertNewline))
            settle()
        }

        @MainActor
        func clickSwitch() throws {
            try toggle.performClick(nil)
            settle()
        }

        @MainActor
        func leaveField() {
            window.makeFirstResponder(nil)
            settle()
        }

        @MainActor
        func post(_ name: Notification.Name) {
            NotificationCenter.default.post(name: name, object: window)
        }

        @MainActor
        private func settle() {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        }
    }

    private func show(_ settings: AppSettings) -> Shown {
        let draft = RecordingRetentionPeriodDraft(settings: settings) { _ in 0 }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(Notification.settingsWindowID)
        window.contentView = NSHostingView(rootView: Form { RecordingRetentionRows(settings: settings, draft: draft) }.formStyle(.grouped))
        window.orderFront(nil)
        addTeardownBlock { @MainActor in window.close() }
        let shown = Shown(window: window, draft: draft)
        pump { window.contentView?.descendants(of: NSSwitch.self).isEmpty == false }
        pump(timeout: 0.2) { false }
        return shown
    }
}
