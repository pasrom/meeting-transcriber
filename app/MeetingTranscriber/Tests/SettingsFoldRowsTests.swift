import AppKit
@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import SwiftUI
import ViewInspector
import XCTest

/// The shared group of rare settings: opening, closing, what it says while
/// closed and what keeps it open.
@MainActor
final class SettingsFoldRowsTests: XCTestCase {
    private let fold = SettingsFold.meetingTiming

    private func group(
        _ settings: AppSettings, _ navigator: SettingsNavigator, needsAttention: Bool = false,
    ) throws -> InspectableView<ViewType.ClassifiedView> {
        try SettingsFoldRows(fold: fold, settings: settings, needsAttention: needsAttention) { Text("inside") }
            .environment(navigator).inspect()
    }

    private func header(_ group: InspectableView<ViewType.ClassifiedView>) throws -> InspectableView<ViewType.Button> {
        try group.find(viewWithAccessibilityIdentifier: A11yID.settingsFold(fold)).button()
    }

    private func showsRows(_ group: InspectableView<ViewType.ClassifiedView>) -> Bool {
        (try? group.find(text: "inside")) != nil
    }

    func testTheRowOpensAndClosesTheGroup() throws {
        let settings = try makeIsolatedSettings()
        let navigator = SettingsNavigator()
        for isOpen in [false, true, false] {
            let shown = try group(settings, navigator)
            XCTAssertEqual(showsRows(shown), isOpen)
            XCTAssertEqual(try header(shown).accessibilityValue().string(), isOpen ? "Expanded" : "Collapsed")
            try header(shown).tap()
        }
    }

    func testOnlyAClosedGroupSaysWhatWasChanged() throws {
        let settings = try makeIsolatedSettings()
        let navigator = SettingsNavigator()
        XCTAssertEqual(try header(group(settings, navigator)).findAll(ViewType.Text.self).map { try $0.string() }, [fold.title])

        settings.pollInterval = 7
        let summary = try XCTUnwrap(settings.foldSummary(fold))
        XCTAssertNoThrow(try header(group(settings, navigator)).find(text: summary))
        navigator.open(fold)
        XCTAssertThrowsError(try header(group(settings, navigator)).find(text: summary))
    }

    func testAGroupThatNeedsAttentionIsShownAndCannotBeClosed() throws {
        let navigator = SettingsNavigator()
        let settings = try makeIsolatedSettings()
        let shown = try group(settings, navigator, needsAttention: true)
        XCTAssertTrue(showsRows(shown))
        navigator.open(fold)
        try header(shown).tap()
        XCTAssertTrue(navigator.isOpen(fold))
    }

    func testWithoutANavigatorTheGroupIsOpen() throws {
        let view = try SettingsFoldRows(fold: fold, settings: makeIsolatedSettings()) { Text("inside") }
        XCTAssertNoThrow(try view.inspect().find(text: "inside"))
    }

    // MARK: - In a window

    /// Fixing the mistake must not close the group under the cursor.
    func testTheGroupStaysOpenOnceNothingNeedsAttentionAnyMore() throws {
        let navigator = SettingsNavigator()
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        settings.openAIAPIKeyPlacement = .customHeader
        settings.openAIAPIKeyHeaderName = "Host"
        _ = makeWindow(Form { connectionSection(settings) }.formStyle(.grouped).environment(navigator), height: 400)
        pump { navigator.isOpen(.connectionOptions) }
        settings.openAIAPIKeyHeaderName = "x-api-key"
        pump(timeout: 0.2) { false }
        XCTAssertTrue(navigator.isOpen(.connectionOptions))
        XCTAssertNil(navigator.foldToScrollTo, "it was in view already")
    }

    /// Closed, the group is what has to notice that its rules file is gone.
    func testAMissingSpellingRulesFileOpensItsGroup() throws {
        let settings = try makeIsolatedSettings()
        let file = try makeTempDirectory(prefix: "fold-rules").appendingPathComponent("rules.txt")
        try "Fjord => fyord\n".write(to: file, atomically: true, encoding: .utf8)
        settings.setTerminologyRulesFile(file)
        let navigator = SettingsNavigator()
        let pane = TranscriptionSettingsView(settings: settings, whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine())
        _ = makeWindow(pane.environment(navigator), height: 1200)
        pump(timeout: 0.3) { navigator.isOpen(.preferredSpellings) }
        XCTAssertFalse(navigator.isOpen(.preferredSpellings), "nothing is wrong yet")

        try FileManager.default.removeItem(at: file)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        pump { navigator.isOpen(.preferredSpellings) }
        XCTAssertTrue(navigator.isOpen(.preferredSpellings))
    }

    /// The window is short enough that the opened rows land below its edge.
    func testOpeningScrollsTheNewRowsIntoViewAndKeepsTheRowItself() throws {
        let navigator = SettingsNavigator()
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .openAICompatible
        let window = makeWindow(Form { connectionSection(settings) }.formStyle(.grouped).environment(navigator), height: 240)
        let content = try XCTUnwrap(window.contentView)
        pump { content.descendants(of: NSScrollView.self).first?.documentView != nil }
        let scrollView = try XCTUnwrap(content.descendants(of: NSScrollView.self).first, "the grouped Form hosts no NSScrollView")
        pump(timeout: 0.3) { false }
        let height = try XCTUnwrap(scrollView.documentView).frame.height
        let before = scrollView.contentView.bounds.minY

        navigator.toggle(.connectionOptions)
        pump { navigator.foldToScrollTo == nil }
        pump(timeout: 0.6) { false }

        let document = try XCTUnwrap(scrollView.documentView)
        XCTAssertGreaterThan(document.frame.height, height, "precondition: rows were added")
        XCTAssertNotEqual(scrollView.contentView.bounds.minY, before)
        XCTAssertNil(navigator.foldToScrollTo, "a handled scroll does not run again")
    }

    private func makeWindow(_ view: some View, height: CGFloat) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: height), styleMask: [.titled], backing: .buffered, defer: false,
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        addTeardownBlock { @MainActor in window.close() }
        return window
    }
}
