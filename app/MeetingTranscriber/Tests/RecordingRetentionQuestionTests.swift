import AppKit
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import SwiftUI
import ViewInspector
import XCTest

/// Settings asks before a change deletes recordings, and changes nothing until
/// the answer.
@MainActor
final class RecordingRetentionQuestionTests: XCTestCase {
    private func makeSettings(on: Bool) throws -> AppSettings {
        let settings = try makeIsolatedSettings()
        settings.recordingRetentionEnabled = on
        settings.recordingRetentionDays = 30
        return settings
    }

    private func makeDraft(_ settings: AppSettings, deletes count: Int?) -> RecordingRetentionPeriodDraft {
        RecordingRetentionPeriodDraft(settings: settings, settleDelay: .milliseconds(100)) { _ in count }
    }

    private func assertUnchanged(_ settings: AppSettings, on: Bool, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(settings.recordingRetentionEnabled, on, message, line: line)
        XCTAssertEqual(settings.recordingRetentionDays, 30, message, line: line)
    }

    // MARK: - When it asks

    func testSwitchingOnAsksAndWaitsForTheAnswer() throws {
        for count in [3, nil] {
            let settings = try makeSettings(on: false)
            let draft = makeDraft(settings, deletes: count)
            draft.text = "7"
            draft.switchDeletion(on: true, in: settings)
            let question = try XCTUnwrap(draft.question)
            XCTAssertEqual(question, .init(days: 7, count: count))
            assertUnchanged(settings, on: false)
            draft.confirm(question, in: settings)
            XCTAssertNil(draft.question)
            XCTAssertTrue(settings.recordingRetentionEnabled)
            XCTAssertEqual(settings.recordingRetentionDays, 7)
        }
    }

    func testReturnAsksForAShorterPeriod() throws {
        let settings = try makeSettings(on: true)
        let draft = makeDraft(settings, deletes: 1)
        draft.text = "7"
        draft.submit(to: settings)
        XCTAssertEqual(draft.question, .init(days: 7, count: 1))
        assertUnchanged(settings, on: true)
    }

    /// While the question is open, a job can finish and one more recording be due.
    func testTheYesIsForTheNumberThatWasAsked() throws {
        for (atFirst, then, asksAgain) in [(3, Optional(4), true), (3, nil, true), (3, 3, false), (3, 2, false), (nil, 4, false)] {
            let settings = try makeSettings(on: false)
            var count = atFirst
            let draft = RecordingRetentionPeriodDraft(settings: settings) { _ in count }
            draft.text = "7"
            draft.switchDeletion(on: true, in: settings)
            count = then
            try draft.confirm(XCTUnwrap(draft.question), in: settings)
            let name = "\(String(describing: atFirst)), then \(String(describing: then))"
            XCTAssertEqual(draft.question, asksAgain ? .init(days: 7, count: then) : nil, name)
            XCTAssertEqual(settings.recordingRetentionEnabled, !asksAgain, name)
            if asksAgain {
                assertUnchanged(settings, on: false, name)
                try draft.confirm(XCTUnwrap(draft.question), in: settings)
                XCTAssertEqual(settings.recordingRetentionDays, 7, name)
            }
        }
    }

    func testCancelLeavesTheSettingsAsTheyWere() throws {
        for isOn in [true, false] {
            let settings = try makeSettings(on: isOn)
            let draft = makeDraft(settings, deletes: 1)
            draft.text = "7"
            if isOn { draft.submit(to: settings) } else { draft.switchDeletion(on: true, in: settings) }
            XCTAssertNotNil(draft.question)
            draft.cancel(settings)
            XCTAssertNil(draft.question)
            XCTAssertEqual(draft.text, "30")
            assertUnchanged(settings, on: isOn)
        }
    }

    func testWithNothingToDeleteItDoesNotAsk() throws {
        let settings = try makeSettings(on: false)
        let draft = makeDraft(settings, deletes: 0)
        draft.switchDeletion(on: true, in: settings)
        XCTAssertTrue(settings.recordingRetentionEnabled)
        draft.text = "7"
        draft.submit(to: settings)
        XCTAssertEqual(settings.recordingRetentionDays, 7)
        XCTAssertNil(draft.question)
    }

    /// Neither deletes anything, so not even the count is asked for.
    func testSwitchingOffAndALongerPeriodDoNotAsk() throws {
        let settings = try makeSettings(on: true)
        let draft = RecordingRetentionPeriodDraft(settings: settings) { _ in
            XCTFail("counted")
            return 1
        }
        draft.step(to: 31, in: settings)
        XCTAssertEqual(settings.recordingRetentionDays, 31)
        draft.text = "90"
        draft.leave(to: settings)
        XCTAssertEqual(settings.recordingRetentionDays, 90)
        draft.switchDeletion(on: false, in: settings)
        XCTAssertFalse(settings.recordingRetentionEnabled)
        draft.step(to: 7, in: settings)
        XCTAssertEqual(settings.recordingRetentionDays, 7)
    }

    // MARK: - The stepper

    func testClicksOfTheStepperAskOnceTheyHaveStopped() throws {
        let settings = try makeSettings(on: true)
        var asked: [Int] = []
        let draft = RecordingRetentionPeriodDraft(settings: settings, settleDelay: .milliseconds(200)) { proposed in
            asked.append(proposed.days)
            return 2
        }
        let stepper = { try RecordingRetentionRows(settings: settings, draft: draft).inspect().find(ViewType.Stepper.self) }
        for _ in 0 ..< 5 { try stepper().decrement() }
        XCTAssertEqual(draft.text, "25", "each click is in view")
        XCTAssertNil(draft.question)
        assertUnchanged(settings, on: true, "while clicking")
        pump { draft.question != nil }
        XCTAssertEqual(draft.question, .init(days: 25, count: 2))
        XCTAssertEqual(asked, [25])
        assertUnchanged(settings, on: true, "while asking")
    }

    func testWhatTheStepperPassedDoesNotOutliveAnEditOrTheWindow() throws {
        let ends: [(String, (RecordingRetentionPeriodDraft, AppSettings) -> Void)] = [
            ("typed over", { draft, _ in draft.text = "90" }),
            ("stepped back", { draft, settings in draft.step(to: 30, in: settings) }),
            ("window closed", { draft, settings in draft.windowClosed(settings) }),
        ]
        for (name, end) in ends {
            let settings = try makeSettings(on: true)
            let draft = makeDraft(settings, deletes: 2)
            draft.step(to: 29, in: settings)
            end(draft, settings)
            pump(timeout: 0.3) { false }
            XCTAssertNil(draft.question, name)
            assertUnchanged(settings, on: true, name)
        }
    }

    // MARK: - The words

    func testTheQuestionNamesTheNumberAndThePeriod() {
        typealias Question = RecordingRetentionPeriodDraft.Question
        let three = Question(days: 7, count: 3)
        XCTAssertEqual([three.title, three.confirmTitle], ["Delete 3 old recordings?", "Delete 3 Recordings"])
        XCTAssertEqual(
            three.message, "The recordings are older than 7 days and will be deleted for good. Meeting notes and transcripts stay.",
        )
        let one = Question(days: 1, count: 1)
        XCTAssertEqual([one.title, one.confirmTitle], ["Delete 1 old recording?", "Delete 1 Recording"])
        XCTAssertTrue(one.message.contains("older than 1 day and"))
        let unknown = Question(days: 7, count: nil)
        XCTAssertEqual([unknown.title, unknown.confirmTitle], ["Delete old recordings?", "Delete Recordings"])
        for days in [0, 7] {
            for count in [nil, 1, 3] {
                let message = Question(days: days, count: count).message
                XCTAssertTrue(message.contains("deleted for good"), message)
                XCTAssertEqual(message.contains("could not be determined"), count == nil, message)
                XCTAssertTrue(message.contains(days == 0 ? "process" : "7 days"), message)
            }
        }
    }

    // MARK: - The dialog

    private enum Answer: CaseIterable {
        case delete, cancel, returnKey, escape
    }

    func testOnlyTheDeleteButtonDeletes() throws {
        for answer in Answer.allCases {
            let settings = try makeSettings(on: false)
            let window = show(settings, makeDraft(settings, deletes: 3))
            try XCTUnwrap(window.contentView?.descendants(of: NSSwitch.self).first).performClick(nil)
            pump { window.attachedSheet?.contentView?.descendants(of: NSButton.self).count ?? 0 >= 2 }
            let sheet = try XCTUnwrap(window.attachedSheet, "no dialog")
            pump(timeout: 0.3) { false }
            assertUnchanged(settings, on: false, "while the dialog is open")
            let button = { (title: String) in
                try XCTUnwrap(sheet.contentView?.descendants(of: NSButton.self).first { $0.title == title }, title)
            }
            XCTAssertTrue(try button("Delete 3 Recordings").hasDestructiveAction)
            XCTAssertEqual(try button("Delete 3 Recordings").keyEquivalent, "")
            switch answer {
            case .delete: try button("Delete 3 Recordings").performClick(nil)
            case .cancel: try button("Cancel").performClick(nil)
            case .returnKey: try sheet.sendEvent(key("\r", 36, in: sheet))
            case .escape: try sheet.sendEvent(key("\u{1b}", 53, in: sheet))
            }
            pump { window.attachedSheet == nil }
            pump(timeout: 0.2) { false }
            XCTAssertNil(window.attachedSheet, "\(answer)")
            XCTAssertEqual(settings.recordingRetentionEnabled, answer == .delete, "\(answer)")
            window.close()
        }
    }

    func testADialogWithANewNumberFollowsTheYesToTheOldOne() throws {
        let settings = try makeSettings(on: false)
        var count = 3
        let window = show(settings, RecordingRetentionPeriodDraft(settings: settings) { _ in count })
        try XCTUnwrap(window.contentView?.descendants(of: NSSwitch.self).first).performClick(nil)
        let button = { (title: String) in
            window.attachedSheet?.contentView?.descendants(of: NSButton.self).first { $0.title == title }
        }
        pump { button("Delete 3 Recordings") != nil }
        count = 4
        try XCTUnwrap(button("Delete 3 Recordings")).performClick(nil)
        pump { button("Delete 4 Recordings") != nil }
        assertUnchanged(settings, on: false)
        try XCTUnwrap(button("Delete 4 Recordings"), "no second dialog").performClick(nil)
        pump { settings.recordingRetentionEnabled }
        XCTAssertTrue(settings.recordingRetentionEnabled)
    }

    /// The dialog takes the keyboard from the window, which ends an edit otherwise.
    func testTheQuestionOutlivesTheWindowLosingTheKeyboard() throws {
        let settings = try makeSettings(on: true)
        let draft = makeDraft(settings, deletes: 3)
        let window = show(settings, draft)
        draft.text = "7"
        draft.submit(to: settings)
        window.resignKey()
        XCTAssertEqual(draft.question, .init(days: 7, count: 3))
        XCTAssertNil(draft.refusal)
    }

    func testThePaneAsksWithTheCountItIsGiven() throws {
        for (count, expected) in [(Optional(3), "Delete 3 old recordings?"), (nil, "Delete old recordings?")] {
            let settings = try makeSettings(on: false)
            let navigator = SettingsNavigator()
            let deleted: RecordingRetentionPeriodDraft.Count = { _ in count }
            let view = SettingsView(
                settings: settings, navigator: navigator, whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
                cohereEngine: CohereEngine(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
                recordingsDeleted: deleted,
            ) { _ in nil }
            let window = host(view.detailView(for: .recordings).environment(navigator))
            // The switch in the row of the setting.
            let row = try XCTUnwrap(window.contentView?.descendants(of: SettingRowAnchor.self).first { $0.setting == .recordingRetention })
            let frame = row.convert(row.bounds, to: nil)
            let toggle = window.contentView?.descendants(of: NSSwitch.self).first { frame.intersects($0.convert($0.bounds, to: nil)) }
            try XCTUnwrap(toggle).performClick(nil)
            pump { window.attachedSheet != nil }
            let texts = window.attachedSheet?.contentView?.descendants(of: NSTextField.self).map(\.stringValue) ?? []
            XCTAssertTrue(texts.contains(expected), "\(texts)")
            assertUnchanged(settings, on: false)
            window.attachedSheet.map(window.endSheet)
            window.close()
        }
    }

    private func key(_ characters: String, _ code: UInt16, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code,
        ))
    }

    private func show(_ settings: AppSettings, _ draft: RecordingRetentionPeriodDraft) -> NSWindow {
        host(Form { RecordingRetentionRows(settings: settings, draft: draft) }.formStyle(.grouped))
    }

    private func host(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(Notification.settingsWindowID)
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        addTeardownBlock { @MainActor in window.close() }
        pump { window.contentView?.descendants(of: NSSwitch.self).isEmpty == false }
        pump(timeout: 0.3) { false }
        return window
    }
}
