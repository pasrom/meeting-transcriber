import AppKit
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import SwiftUI
import ViewInspector
import XCTest

/// The search field of the Settings window and its results: what they show, and
/// the keys, in a real window. What a query finds is `SettingsSearchTests`.
@MainActor
final class SettingsSearchFieldTests: XCTestCase {
    private var announced: [String] = []

    private func sidebar(
        _ settings: AppSettings, _ search: SettingsSearchState, _ navigator: SettingsNavigator,
    ) throws -> InspectableView<ViewType.ClassifiedView> {
        try AnyView(SettingsSidebar(
            settings: settings, search: search, navigator: navigator, hasLeftoverWhisperKitModels: false,
        ) { [weak self] in self?.announced.append($0) }).inspect().classified()
    }

    // MARK: - What it shows

    func testThePanesGiveWayToTheResults() throws {
        let settings = try makeIsolatedSettings()
        let search = SettingsSearchState()
        let navigator = SettingsNavigator { _ in }
        let pane = A11yID.settingsTab(.audio)
        for blank in ["", "  "] {
            search.query = blank
            XCTAssertNoThrow(try sidebar(settings, search, navigator).find(viewWithAccessibilityIdentifier: pane))
        }
        search.query = "threshold"
        let shown = try sidebar(settings, search, navigator)
        XCTAssertThrowsError(try shown.find(viewWithAccessibilityIdentifier: pane))
        let result = try shown.find(viewWithAccessibilityIdentifier: A11yID.settingsSearchResult(.clusterThreshold))
        XCTAssertNoThrow(try result.find(text: SettingID.clusterThreshold.standaloneName))
        XCTAssertNoThrow(try result.find(text: SettingsFold.diarizationTuning.title), "where it is")
        XCTAssertNoThrow(try shown.find(text: SettingsTab.speakers.label))
    }

    /// Some settings are called what their section is.
    func testAResultDoesNotSayItsNameTwice() throws {
        let settings = try makeIsolatedSettings()
        let search = SettingsSearchState()
        let alike = SettingID.allCases.filter { ($0.entry.fold?.title ?? $0.entry.section.title) == $0.standaloneName }
        #if !APPSTORE
            XCTAssertTrue(alike.contains(.hooks), "test premise")
        #endif
        for setting in alike {
            search.query = setting.standaloneName
            let result = try sidebar(settings, search, SettingsNavigator { _ in })
                .find(viewWithAccessibilityIdentifier: A11yID.settingsSearchResult(setting))
            XCTAssertEqual(try result.findAll(ViewType.Text.self).map { try $0.string() }, [setting.standaloneName])
            XCTAssertEqual(try result.accessibilityLabel().string(), "\(setting.standaloneName), \(setting.tab.label)")
        }
    }

    func testNothingFoundSaysSo() throws {
        let search = SettingsSearchState()
        search.query = "zzz"
        let shown = try sidebar(makeIsolatedSettings(), search, SettingsNavigator { _ in })
        XCTAssertThrowsError(try shown.find(ViewType.List.self), "an empty list says nothing")
        XCTAssertNoThrow(try shown.find(ViewType.ContentUnavailableView.self))
    }

    func testAResultOpensItsSetting() throws {
        let settings = try makeIsolatedSettings()
        let search = SettingsSearchState()
        let navigator = SettingsNavigator { _ in }
        search.query = "poll"
        try sidebar(settings, search, navigator)
            .find(viewWithAccessibilityIdentifier: A11yID.settingsSearchResult(.pollInterval)).button().tap()
        XCTAssertEqual(settings.settingsPane, .meetings)
        XCTAssertEqual(navigator.marked, .pollInterval)
        XCTAssertTrue(navigator.isOpen(.meetingTiming))
        XCTAssertEqual(search.query, "poll", "the next result is one key away")
    }

    func testAResultThatIsNotShownSaysWhatItNeedsAndLeadsThere() throws {
        let settings = try makeIsolatedSettings()
        settings.vadEnabled = false
        let search = SettingsSearchState()
        let navigator = SettingsNavigator { _ in }
        search.query = SettingID.voiceActivityThreshold.name
        let result = try sidebar(settings, search, navigator)
            .find(viewWithAccessibilityIdentifier: A11yID.settingsSearchResult(.voiceActivityThreshold))
        let remedy = try XCTUnwrap(SettingRequirement.voiceActivityDetection.remedy)
        XCTAssertNoThrow(try result.find(text: SettingID.voiceActivityThreshold.standaloneName))
        XCTAssertNoThrow(try result.find(text: remedy.text))
        try result.button().tap()
        XCTAssertEqual(navigator.marked, .voiceActivityDetection)
    }

    /// The Notion rows answer for themselves while they are on screen, and the
    /// stored setup does otherwise.
    func testTheConnectionToNotionIsTheOneOnScreen() throws {
        let settings = try makeIsolatedSettings()
        let navigator = SettingsNavigator { _ in }
        XCTAssertFalse(navigator.isNotionConnected(settings))
        navigator.shownNotionConnection = .connected
        XCTAssertTrue(navigator.isNotionConnected(settings))
        settings.notionExportEnabled = true
        settings.notionDatabaseID = "database"
        settings.notionAPIKey = "key"
        navigator.shownNotionConnection = .notConnected
        XCTAssertFalse(navigator.isNotionConnected(settings))
        navigator.shownNotionConnection = nil
        XCTAssertTrue(navigator.isNotionConnected(settings))
    }

    /// Asked with every key, arrow and announcement, on the main thread.
    func testTheKeychainIsAskedOnceUntilTheNotionRowsHaveBeenShown() throws {
        let settings = try makeIsolatedSettings()
        settings.notionExportEnabled = true
        settings.notionDatabaseID = "database"
        var asked = 0
        let navigator = SettingsNavigator(announce: { _ in }, hasNotionKey: { _ in
            asked += 1
            return true
        })
        let search = SettingsSearchState()
        let field = try searchField(in: host(SettingsSidebar(
            settings: settings, search: search, navigator: navigator, hasLeftoverWhisperKitModels: false,
        ) { _ in }))
        let editor = try edit(field)
        for letter in "notion database" {
            editor.insertText(String(letter), replacementRange: editor.selectedRange())
            editor.doCommand(by: #selector(NSResponder.moveDown))
            pump(timeout: 0.02) { false }
        }
        XCTAssertEqual(asked, 1)

        // The rows can have saved or removed the key meanwhile.
        navigator.shownNotionConnection = .notConnected
        XCTAssertFalse(navigator.isNotionConnected(settings))
        XCTAssertEqual(asked, 1)
        navigator.shownNotionConnection = nil
        XCTAssertTrue(navigator.isNotionConnected(settings))
        XCTAssertEqual(asked, 2)
    }

    /// Their row is found only while there are some.
    func testTheWindowTellsTheSearchAboutOldModels() async throws {
        for models in try await [nil, SettingsCatalogSituation.leftoverModels(self)] {
            let view = try settingsView(makeIsolatedSettings(), SettingsNavigator { _ in }, legacyModels: models)
            let sidebar = try view.inspect().find(SettingsSidebar.self).actualView()
            XCTAssertEqual(sidebar.hasLeftoverWhisperKitModels, models != nil)
        }
    }

    // MARK: - The highlight

    func testTheHighlightStopsAtBothEndsAndStartsOverWithANewQuery() {
        let search = SettingsSearchState()
        search.query = "threshold"
        let groups = SettingsSearch.groups(for: search.query) { _ in true }
        let hits = groups.flatMap(\.hits)
        XCTAssertGreaterThan(hits.count, 1)
        XCTAssertEqual(search.highlighted(in: groups), hits.first)
        search.moveHighlight(by: -1, in: groups)
        XCTAssertEqual(search.highlighted(in: groups), hits.first)
        for _ in 0 ... hits.count {
            search.moveHighlight(by: 1, in: groups)
        }
        XCTAssertEqual(search.highlighted(in: groups), hits.last)
        search.query = "thresh"
        XCTAssertEqual(search.highlighted(in: groups), hits.first)
    }

    // MARK: - In a window

    func testCommandFTypingArrowsReturnAndEscape() throws {
        let settings = try makeIsolatedSettings()
        let navigator = SettingsNavigator { _ in }
        let window = makeWindow(settings, navigator)
        let field = try XCTUnwrap(window.contentView?.descendants(of: NSSearchField.self).first)

        // Every change of focus, so that one that comes back is seen as well.
        var focusChanges = 0
        let watch = window.observe(\.firstResponder) { _, _ in focusChanges += 1 }
        defer { watch.invalidate() }
        try pressCommandF(in: window)
        pump { field.currentEditor() != nil }
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "Command-F does not reach the field")
        XCTAssertGreaterThan(focusChanges, 0, "precondition: the watch sees the focus move")
        focusChanges = 0

        editor.insertText("threshold", replacementRange: editor.selectedRange())
        let hits = SettingsSearch.groups(for: "threshold", meets: SettingConditions(
            settings: settings, hasLeftoverWhisperKitModels: false,
        ) { false }.meets).flatMap(\.hits)
        XCTAssertGreaterThan(hits.count, 1)
        XCTAssertNotEqual(hits[0].destination.tab, hits[1].destination.tab, "precondition: each opens a pane")
        editor.doCommand(by: #selector(NSResponder.moveDown))
        editor.doCommand(by: #selector(NSResponder.insertNewline))
        XCTAssertEqual(navigator.marked, hits[1].destination)
        XCTAssertEqual(settings.settingsPane, hits[1].destination.tab)
        waitForRow(of: hits[1].destination, in: window)
        editor.doCommand(by: #selector(NSResponder.moveUp))
        editor.doCommand(by: #selector(NSResponder.insertNewline))
        XCTAssertEqual(navigator.marked, hits[0].destination)
        waitForRow(of: hits[0].destination, in: window)
        XCTAssertEqual(focusChanges, 0, "opening a result takes the focus from the field")
        XCTAssertNotNil(field.currentEditor())

        editor.doCommand(by: #selector(NSResponder.cancelOperation))
        pump { field.stringValue.isEmpty }
        XCTAssertEqual(field.stringValue, "")
    }

    /// With the mouse, too, the next result stays one key away.
    func testAClickOnAResultLeavesTheCursorInTheField() throws {
        let settings = try makeIsolatedSettings()
        let navigator = SettingsNavigator { _ in }
        let window = makeWindow(settings, navigator)
        let hits = SettingsSearch.groups(for: "threshold", meets: SettingConditions(
            settings: settings, hasLeftoverWhisperKitModels: false,
        ) { false }.meets).flatMap(\.hits)
        XCTAssertEqual(hits.count, 2, "precondition")
        XCTAssertNotEqual(hits[0].destination.tab, hits[1].destination.tab, "precondition: each under a heading of its own")
        let editor = try edit(searchField(in: window))
        editor.insertText("threshold", replacementRange: editor.selectedRange())
        pump { (2 ..< SettingsTab.allCases.count).contains(sidebarList(in: window)?.numberOfRows ?? 0) }
        let list = try XCTUnwrap(sidebarList(in: window))
        window.layoutIfNeeded()

        // Not the first result, which is highlighted without a click. Above it
        // are the first result and the headings of both panes.
        let row = list.convert(list.rect(ofRow: 3), to: nil)
        try click(NSPoint(x: row.midX, y: row.midY), in: window)
        pump { navigator.marked != nil }
        XCTAssertEqual(navigator.marked, hits[1].destination)
        waitForRow(of: hits[1].destination, in: window)
        XCTAssertIdentical(window.firstResponder, editor)

        // The keys go on from the result that was clicked.
        editor.doCommand(by: #selector(NSResponder.insertNewline))
        XCTAssertEqual(navigator.marked, hits[1].destination)
        editor.doCommand(by: #selector(NSResponder.moveUp))
        editor.doCommand(by: #selector(NSResponder.insertNewline))
        XCTAssertEqual(navigator.marked, hits[0].destination)
    }

    func testCommandFShowsAHiddenSidebarAndReachesTheField() throws {
        let window = try makeWindow(makeIsolatedSettings(), SettingsNavigator { _ in })
        let field = try searchField(in: window)
        let split = try XCTUnwrap(window.contentView?.descendants(of: NSSplitView.self).first)
        let controller = try XCTUnwrap(split.delegate as? NSSplitViewController)
        controller.toggleSidebar(nil)
        pump { field.isHiddenOrHasHiddenAncestor }
        XCTAssertTrue(field.isHiddenOrHasHiddenAncestor, "precondition: the sidebar is hidden")

        try pressCommandF(in: window)
        pump { field.currentEditor() != nil && !field.isHiddenOrHasHiddenAncestor }
        waitForTwoPasses()
        XCTAssertFalse(field.isHiddenOrHasHiddenAncestor)
        XCTAssertNotNil(field.currentEditor())
    }

    /// With something typed, and with the focus elsewhere.
    func testCommandFComesBackToTheFieldAndSelectsWhatWasTyped() throws {
        let window = try makeWindow(makeIsolatedSettings(), SettingsNavigator { _ in })
        let field = try XCTUnwrap(window.contentView?.descendants(of: NSSearchField.self).first)
        try pressCommandF(in: window)
        pump { field.currentEditor() != nil }
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("caption", replacementRange: editor.selectedRange())
        pump(timeout: 0.2) { false }
        window.makeFirstResponder(nil)
        XCTAssertNil(field.currentEditor())

        try pressCommandF(in: window)
        pump { field.currentEditor() != nil }
        XCTAssertEqual(field.currentEditor()?.selectedRange, NSRange(location: 0, length: 7))
    }

    /// As in System Settings: the arrows move through the panes at once. A pane
    /// with a text field must not take that either.
    func testTheWindowOpensWithTheListOfPanesFocused() throws {
        for pane in [SettingsTab.meetings, .recordings, .meetingNotes] {
            let settings = try makeIsolatedSettings()
            settings.protocolProvider = .openAICompatible
            settings.settingsPane = pane
            let window = makeWindow(settings, SettingsNavigator { _ in })
            pump { window.firstResponder is NSTableView }
            pump(timeout: 0.3) { false }
            XCTAssertIdentical(window.firstResponder, sidebarList(in: window), "\(pane)")
        }
    }

    func testClosingTheWindowEndsTheSearch() throws {
        let window = try makeWindow(makeIsolatedSettings(), SettingsNavigator { _ in })
        let field = try searchField(in: window)
        let editor = try edit(field)
        editor.insertText("caption", replacementRange: editor.selectedRange())
        pump(timeout: 0.2) { false }

        window.identifier = NSUserInterfaceItemIdentifier("speaker-naming")
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        pump(timeout: 0.2) { false }
        XCTAssertEqual(field.stringValue, "caption", "another window closed")

        window.identifier = NSUserInterfaceItemIdentifier(Notification.settingsWindowID)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        pump { field.stringValue.isEmpty && window.firstResponder is NSTableView }
        XCTAssertEqual(field.stringValue, "")
        let list = try XCTUnwrap(sidebarList(in: window))
        XCTAssertEqual(list.numberOfRows, SettingsTab.allCases.count + SettingsGroup.allCases.count, "the panes and their headings")
        XCTAssertIdentical(window.firstResponder, list)
    }

    func testWithNothingTypedTheKeysAreTheFieldsOwn() throws {
        let window = try makeWindow(makeIsolatedSettings(), SettingsNavigator { _ in })
        let field = try searchField(in: window)
        let editor = try edit(field)
        let commands = [
            #selector(NSResponder.moveUp), #selector(NSResponder.moveDown),
            #selector(NSResponder.insertNewline), #selector(NSResponder.cancelOperation),
        ]
        let isTaken = { command in field.delegate?.control?(field, textView: editor, doCommandBy: command) }
        XCTAssertEqual(commands.map(isTaken), [false, false, false, false])
        editor.insertText("caption", replacementRange: editor.selectedRange())
        XCTAssertEqual(commands.map(isTaken), [true, true, true, true])
    }

    func testTheArrowsSayWhereTheyAre() throws {
        let settings = try makeIsolatedSettings()
        let search = SettingsSearchState()
        let field = try searchField(in: host(SettingsSidebar(
            settings: settings, search: search, navigator: SettingsNavigator { _ in }, hasLeftoverWhisperKitModels: false,
        ) { [weak self] in self?.announced.append($0) }))
        let editor = try edit(field)
        editor.insertText("speakers", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.moveDown))
        XCTAssertEqual(announced, ["Minimum speakers, Speakers, Number of Speakers"])
    }

    /// VoiceOver stays on the field, so the list has to speak.
    func testTheResultsAreAnnouncedOnceTheTypingPauses() throws {
        let settings = try makeIsolatedSettings()
        let search = SettingsSearchState()
        _ = host(SettingsSidebar(
            settings: settings, search: search, navigator: SettingsNavigator { _ in }, hasLeftoverWhisperKitModels: false,
        ) { [weak self] in self?.announced.append($0) })
        for typed in ["f", "fo", "zzz"] {
            search.query = typed
            pump(timeout: 0.05) { false }
        }
        pump { !announced.isEmpty }
        XCTAssertEqual(announced, ["No settings found"])

        settings.vadEnabled = true
        search.query = SettingID.voiceActivityThreshold.standaloneName
        pump { announced.count > 1 }
        XCTAssertEqual(announced.last, "1 setting found. Voice activity threshold, Transcription, \(SettingsFold.speechThreshold.title)")
    }

    /// Leaving the pane ends what it knew: the next one starts from the setup.
    func testTheNotionRowsTellWhetherTheyAreConnected() throws {
        let settings = try makeIsolatedSettings()
        let navigator = SettingsNavigator { _ in }
        let model = NotionExportSettingsModel(settings: settings) { _ in StubNotionSettingsClient() }
        let window = host(AnyView(Form { NotionExportSettingsView(settings: settings, model: model) }.environment(navigator)))
        pump { navigator.shownNotionConnection == .notConnected }
        XCTAssertEqual(navigator.shownNotionConnection, .notConnected)
        model.isNotionConnected = true
        pump { navigator.shownNotionConnection == .connected }
        XCTAssertEqual(navigator.shownNotionConnection, .connected)
        (window.contentViewController as? NSHostingController<AnyView>)?.rootView = AnyView(EmptyView())
        pump { navigator.shownNotionConnection == nil }
        XCTAssertNil(navigator.shownNotionConnection)
    }

    private func settingsView(
        _ settings: AppSettings, _ navigator: SettingsNavigator, legacyModels: LegacyWhisperModelsState? = nil,
    ) -> SettingsView {
        SettingsView(
            settings: settings, navigator: navigator, whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
            cohereEngine: CohereEngine(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
            legacyWhisperModels: legacyModels,
        )
    }

    private func makeWindow(_ settings: AppSettings, _ navigator: SettingsNavigator) -> NSWindow {
        let window = host(settingsView(settings, navigator))
        pump { window.contentView?.descendants(of: NSSearchField.self).isEmpty == false }
        waitForThePaneList(in: window)
        return window
    }

    /// An opening window gives the list the keyboard a pass later, from the field
    /// that AppKit had put it in. The app gets there before the first key press;
    /// a test that types without the event loop would lose the focus to it.
    private func waitForThePaneList(in window: NSWindow?, line: UInt = #line) {
        pump { window?.firstResponder is NSTableView }
        XCTAssertTrue(window?.firstResponder is NSTableView, "the window has not settled its focus", line: line)
    }

    /// Until the pane that was opened has its row, and what that put off has run.
    private func waitForRow(of setting: SettingID, in window: NSWindow, line: UInt = #line) {
        let isShown = {
            window.contentView?.descendants(of: SettingRowAnchor.self)
                .contains { $0.setting == setting && $0.enclosingScrollView != nil && !$0.bounds.isEmpty } == true
        }
        pump(until: isShown)
        XCTAssertTrue(isShown(), "\(setting) is not shown", line: line)
        waitForTwoPasses()
    }

    /// A request for the focus takes two: the view hears of it on the next pass,
    /// and moves the focus on the one after.
    private func waitForTwoPasses() {
        for _ in 0 ..< 2 {
            var isNextPass = false
            DispatchQueue.main.async { isNextPass = true }
            pump { isNextPass }
        }
    }

    /// Through the event queue, where a control that tracks the mouse looks for
    /// the button to come up.
    private func click(_ point: NSPoint, in window: NSWindow) throws {
        let app = NSApplication.shared
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            try app.postEvent(XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1,
            )), atStart: false)
        }
        while let event = app.nextEvent(matching: [.leftMouseDown, .leftMouseUp], until: nil, inMode: .default, dequeue: true) {
            event.window?.sendEvent(event)
        }
    }

    private func searchField(in window: NSWindow) throws -> NSSearchField {
        pump { window.contentView?.descendants(of: NSSearchField.self).isEmpty == false }
        return try XCTUnwrap(window.contentView?.descendants(of: NSSearchField.self).first)
    }

    /// Puts the cursor in the field, once the window has settled its own focus.
    private func edit(_ field: NSSearchField) throws -> NSTextView {
        waitForThePaneList(in: field.window)
        field.selectText(nil)
        return try XCTUnwrap(field.currentEditor() as? NSTextView)
    }

    private func sidebarList(in window: NSWindow) -> NSTableView? {
        window.contentView?.descendants(of: NSTableView.self).first
    }

    private func host(_ view: some View) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in window.close() }
        window.orderFront(nil)
        window.layoutIfNeeded()
        return window
    }

    private func pressCommandF(in window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3,
        ))
        XCTAssertTrue(window.performKeyEquivalent(with: event), "nothing in the window takes Command-F")
    }
}
