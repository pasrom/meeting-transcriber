import AppKit
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import SwiftUI
import ViewInspector
import XCTest

/// The output folder in Settings asks before it brings recordings back into the
/// reach of "Delete old recordings", and stays as it is until the answer.
@MainActor
final class OutputFolderChangeTests: XCTestCase {
    private func makeSettings(in folder: URL) throws -> AppSettings {
        let settings = try makeIsolatedSettings()
        settings.recordingRetentionDays = 30
        settings.setCustomOutputDir(folder)
        return settings
    }

    private func name(_ settings: AppSettings) -> String {
        settings.effectiveOutputDir.lastPathComponent
    }

    func testTheYesIsForTheNumberThatWasAsked() throws {
        let first = try makeTempDirectory(prefix: "OutputFolderFirst")
        let second = try makeTempDirectory(prefix: "OutputFolderSecond")
        for (atFirst, then, asksAgain) in [(3, Optional(4), true), (3, nil, true), (3, 2, false), (nil, 4, false)] {
            let settings = try makeSettings(in: first)
            var count = atFirst
            let change = OutputFolderChange { _ in count }
            change.choose(second, in: settings)
            count = then
            try change.confirm(XCTUnwrap(change.question), in: settings)
            let label = "\(String(describing: atFirst)), then \(String(describing: then))"
            XCTAssertEqual(change.question, asksAgain ? .init(folder: second, days: 30, count: then) : nil, label)
            XCTAssertEqual(name(settings), (asksAgain ? first : second).lastPathComponent, label)
        }
    }

    func testWithNothingToDeleteItDoesNotAsk() throws {
        let second = try makeTempDirectory(prefix: "OutputFolderSecond")
        let settings = try makeSettings(in: makeTempDirectory(prefix: "OutputFolderFirst"))
        let change = OutputFolderChange { _ in 0 }
        change.choose(second, in: settings)
        XCTAssertEqual(name(settings), second.lastPathComponent)
        change.choose(nil, in: settings)
        XCTAssertNil(settings.customOutputDirBookmark)
        XCTAssertNil(change.question)
    }

    func testTheWords() {
        for (days, count, period) in [(30, Optional(3), "older than 30 days"), (1, 1, "older than 1 day will"), (0, nil, "processed ones")] {
            let message = OutputFolderChange.Question(folder: nil, days: days, count: count).message
            XCTAssertTrue(message.contains(period), message)
            XCTAssertTrue(message.contains("deleted for good"), message)
            XCTAssertTrue(message.contains("Settings \u{2192} Recordings"), message)
            XCTAssertEqual(message.contains("could not be determined"), count == nil, message)
        }
    }

    func testBothButtonsAsk() throws {
        let second = try makeTempDirectory(prefix: "OutputFolderSecond")
        for (button, folder) in [(A11yID.outputFolderChooseButton, second), (A11yID.outputFolderResetButton, nil)] {
            let first = try makeTempDirectory(prefix: "OutputFolderFirst")
            let settings = try makeSettings(in: first)
            let change = OutputFolderChange { _ in 2 }
            let section = OutputFolderSection(settings: settings, change: change) { second }
            try section.inspect().find(viewWithAccessibilityIdentifier: button).button().tap()
            XCTAssertEqual(change.question, .init(folder: folder, days: 30, count: 2), button)
            XCTAssertEqual(name(settings), first.lastPathComponent, button)
        }
    }

    func testTheDialogDecides() throws {
        let second = try makeTempDirectory(prefix: "OutputFolderSecond")
        for deletes in [false, true] {
            let first = try makeTempDirectory(prefix: "OutputFolderFirst")
            let settings = try makeSettings(in: first)
            let change = OutputFolderChange { _ in 2 }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Form { OutputFolderSection(settings: settings, change: change) }.formStyle(.grouped))
            window.orderFront(nil)
            addTeardownBlock { @MainActor in window.close() }
            pump(timeout: 0.3) { false }

            change.choose(second, in: settings)
            let button = { (title: String) in
                window.attachedSheet?.contentView?.descendants(of: NSButton.self).first { $0.title == title }
            }
            pump { button("Delete 2 Recordings") != nil }
            XCTAssertEqual(name(settings), first.lastPathComponent, "while the dialog is open")
            try XCTUnwrap(button(deletes ? "Delete 2 Recordings" : "Cancel"), "no dialog").performClick(nil)
            pump { change.question == nil }
            XCTAssertNil(change.question)
            XCTAssertEqual(name(settings), (deletes ? second : first).lastPathComponent, "deletes: \(deletes)")
        }
    }

    func testThePaneAsksWithTheCountItIsGiven() throws {
        let first = try makeTempDirectory(prefix: "OutputFolderFirst")
        let settings = try makeSettings(in: first)
        let navigator = SettingsNavigator()
        var asked = 0
        let view = SettingsView(
            settings: settings, navigator: navigator, whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
            cohereEngine: CohereEngine(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
            recordingsDeleted: { _ in nil }, recordingsDeletedByFolder: { folder in
                XCTAssertNil(folder)
                asked += 1
                return 2
            },
        )
        try view.detailView(for: .general).inspect().find(viewWithAccessibilityIdentifier: A11yID.outputFolderResetButton).button().tap()
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(name(settings), first.lastPathComponent)
    }
}
