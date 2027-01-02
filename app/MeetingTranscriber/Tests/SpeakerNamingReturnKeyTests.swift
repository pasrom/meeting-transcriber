import AppKit
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import SwiftUI
import ViewInspector
import XCTest

/// What Return does in the naming dialog, hosted in a real window: the event
/// monitor and the text field's own Return exist only there. The rule itself is
/// `NamingReturnKeyGateTests`.
@MainActor
final class SpeakerNamingReturnKeyTests: XCTestCase {
    @MainActor
    private final class Host: ObservableObject {
        /// Nil while no meeting waits for names, as during a re-run.
        @Published var data: PipelineQueue.SpeakerNamingData?
        @Published var pendingJobCount = 1
        @Published var gracePeriod: TimeInterval
        /// Refuses a confirm and notes it, for `isUnlocked`.
        var isProbing = false
        var probeConfirmed = false
        var confirmed: [[String: String]] = []
        var leftOut: [Set<String>] = []
        var announced: [String] = []
        /// Shown in place of a new dialog for the meeting it was made for, so
        /// that a test can tick its checkbox, which in the window only a real
        /// click reaches.
        var marked: (meeting: UUID, dialog: SpeakerNamingView)?

        init(data: PipelineQueue.SpeakerNamingData, gracePeriod: TimeInterval) {
            self.data = data
            self.gracePeriod = gracePeriod
        }

        func answer(_ result: PipelineQueue.SpeakerNamingResult) -> String? {
            if isProbing {
                probeConfirmed = true
                return "Not now"
            }
            if case let .confirmed(mapping) = result { confirmed.append(mapping) }
            if case let .leavingOut(answer) = result { leftOut.append(answer.voices) }
            return nil
        }
    }

    private struct Root: View {
        @ObservedObject var host: Host
        let openedByUser: Bool

        var body: some View {
            if let data = host.data {
                dialog(data)
            } else {
                Text("No speaker data available.")
            }
        }

        private func dialog(_ data: PipelineQueue.SpeakerNamingData) -> SpeakerNamingView {
            if let marked = host.marked, marked.meeting == data.jobID { return marked.dialog }
            var view = openedByUser
                ? SpeakerNamingView(data: data, gracePeriod: host.gracePeriod, openedByUser: true) { [host] result in
                    _ = host.answer(result)
                }
                : SpeakerNamingView.answering(
                    data: data, suggestions: nil, pendingJobCount: host.pendingJobCount, gracePeriod: host.gracePeriod,
                ) { [host] in host.answer($0) }
            view.announce = { [host] in host.announced.append($0) }
            return view
        }
    }

    /// How long the buttons are locked here: real time, so short.
    private static let lock: TimeInterval = 0.01
    /// A lock no test sees the end of.
    private static let longLock: TimeInterval = 600

    private static func data(suggestion: String? = "Speaker A") -> PipelineQueue.SpeakerNamingData {
        PipelineQueue.SpeakerNamingData(
            jobID: UUID(), meetingTitle: "Standup", mapping: ["SPEAKER_00": suggestion ?? "SPEAKER_00"],
            speakingTimes: ["SPEAKER_00": 60], embeddings: ["SPEAKER_00": [1, 0, 0]],
            audioPath: nil, segments: [], participants: [], isDualSource: false,
        )
    }

    /// The dialog in a window, the short lock over. With no lock nothing asks
    /// for its end, so there is no refusal's line either.
    private func show(
        gracePeriod: TimeInterval = lock, data: PipelineQueue.SpeakerNamingData = data(), openedByUser: Bool = false,
    ) -> (host: Host, window: NSWindow) {
        let host = Host(data: data, gracePeriod: gracePeriod)
        let window = present(Root(host: host, openedByUser: openedByUser))
        if gracePeriod == Self.lock { waitForUnlock(host, window) }
        return (host, window)
    }

    /// The dialog with its only voice marked to be left out.
    private func showMarked() throws -> (host: Host, window: NSWindow) {
        var data = Self.data()
        data.transcript = .init(segments: [])
        let host = Host(data: data, gracePeriod: Self.lock)
        let dialog = SpeakerNamingView.answering(data: data, suggestions: nil, gracePeriod: Self.lock) { [host] in host.answer($0) }
        host.marked = (data.jobID, dialog)
        let window = present(Root(host: host, openedByUser: false))
        // Now: the dialog starts afresh when it appears.
        try dialog.inspect().find(viewWithAccessibilityIdentifier: A11yID.leaveOut("SPEAKER_00")).toggle().tap()
        waitForUnlock(host, window)
        return (host, window)
    }

    private func present(_ view: some View) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in window.close() }
        window.orderFront(nil)
        window.layoutIfNeeded()
        pump { !monitorViews(in: window).isEmpty && window.firstResponder is NSTextView }
        return window
    }

    /// Whether Confirm is enabled, asked with its Command-Return. The host
    /// refuses that answer, which leaves the dialog as it was but for the
    /// refusal's line. SwiftUI shows a test process no other sign of it.
    private func isUnlocked(_ host: Host, _ window: NSWindow) -> Bool {
        host.isProbing = true
        host.probeConfirmed = false
        defer { host.isProbing = false }
        guard let event = try? keyDown("\r", code: 36, in: window, modifiers: .command) else { return false }
        _ = window.performKeyEquivalent(with: event)
        return host.probeConfirmed
    }

    private func waitForUnlock(_ host: Host, _ window: NSWindow, line: UInt = #line) {
        var unlocked = false
        pump {
            unlocked = isUnlocked(host, window)
            return unlocked
        }
        XCTAssertTrue(unlocked, "test premise: the lock ended", line: line)
    }

    /// Locks the buttons again, as another waiting meeting does, along with
    /// whatever `change` does to the dialog.
    private func lockAgain(
        _ host: Host, _ window: NSWindow, line: UInt = #line, change: () -> Void = {},
    ) {
        host.gracePeriod = Self.longLock
        change()
        host.pendingJobCount += 1
        var locked = false
        pump {
            locked = !isUnlocked(host, window)
            return locked
        }
        XCTAssertTrue(locked, "test premise: the lock started", line: line)
    }

    /// Ends a long lock, by another short one. A Return the dialog refuses
    /// after this was refused by its rule.
    private func unlock(_ host: Host, _ window: NSWindow, line: UInt = #line) {
        host.gracePeriod = Self.lock
        host.pendingJobCount += 1
        waitForUnlock(host, window, line: line)
    }

    private func keyDown(
        _ characters: String, code: UInt16, in window: NSWindow,
        modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false,
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: isRepeat, keyCode: code,
        ))
    }

    /// A key as the app handles it: first the dialog's monitor, then, if that
    /// lets it through, the window. The application does the same, but hands
    /// keys to the key window alone, which the test process may not have.
    /// `testTheMonitorSeesKeysSentThroughTheApplication` covers the way there.
    private func press(
        _ characters: String, code: UInt16, in window: NSWindow,
        modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false,
    ) throws {
        let event = try keyDown(characters, code: code, in: window, modifiers: modifiers, isRepeat: isRepeat)
        if monitorViews(in: window).first?.takes(event) != true,
           !(modifiers.contains(.command) && window.performKeyEquivalent(with: event)) {
            window.sendEvent(event)
        }
    }

    private func monitorViews(in window: NSWindow) -> [NamingInputMonitor.MonitorView] {
        window.contentView?.descendants(of: NamingInputMonitor.MonitorView.self) ?? []
    }

    private func pressReturn(in window: NSWindow, isRepeat: Bool = false) throws {
        try press("\r", code: 36, in: window, isRepeat: isRepeat)
    }

    private func click(in window: NSWindow, count: Int = 1) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            try NSApplication.shared.sendEvent(XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 3, y: 3), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: count, pressure: 1,
            )))
        }
    }

    /// The user goes to another app and the dialog takes the focus again. By
    /// notification: the test process must not take the focus from the user.
    private func loseAndRegainFocus(_ window: NSWindow) {
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    }

    private func focusNameField(in window: NSWindow) throws -> NSTextView {
        let field = try XCTUnwrap(window.contentView?.descendants(of: NSTextField.self).first(where: \.isEditable))
        XCTAssertTrue(window.makeFirstResponder(field))
        return try XCTUnwrap(window.firstResponder as? NSTextView)
    }

    // MARK: - Confirming

    func testAfterAClickReturnConfirmsWithTheTypedName() throws {
        let (host, window) = show()
        try click(in: window)
        let editor = try focusNameField(in: window)
        editor.selectAll(nil)
        try press("B", code: 11, in: window)

        try pressReturn(in: window)

        XCTAssertEqual(host.confirmed, [["SPEAKER_00": "B"]])
        XCTAssertTrue(host.announced.isEmpty)
    }

    func testAfterAClickReturnConfirmsWithNoFieldFocused() throws {
        let (host, window) = show()
        try click(in: window)
        window.makeFirstResponder(nil)

        try pressReturn(in: window)

        XCTAssertEqual(host.confirmed.count, 1)
    }

    func testCommandReturnConfirmsAtOnce() throws {
        let (host, window) = show()

        try press("\r", code: 36, in: window, modifiers: .command)
        pump { !host.confirmed.isEmpty }

        XCTAssertEqual(host.confirmed.count, 1)
    }

    // MARK: - A window the user opened

    func testAWindowTheUserOpenedConfirmsWithoutAClick() throws {
        let (host, window) = show(gracePeriod: 0, openedByUser: true)

        try pressReturn(in: window)

        XCTAssertEqual(host.confirmed.count, 1)
    }

    /// Return would finish the enrollment with nothing enrolled. The hint goes
    /// once there is a name.
    func testAWindowTheUserOpenedNeedsAName() throws {
        for data in [Self.data(suggestion: nil), Self.data()] {
            let (host, window) = show(gracePeriod: 0, data: data, openedByUser: true)
            let editor = try focusNameField(in: window)
            editor.selectAll(nil)
            editor.deleteBackward(nil)
            try click(in: window)
            let content = try XCTUnwrap(window.contentView)
            let height = content.fittingSize.height

            try pressReturn(in: window)

            XCTAssertTrue(host.confirmed.isEmpty)
            XCTAssertEqual(host.announced, ["Enter a name to confirm."])
            pump { content.fittingSize.height > height }
            XCTAssertGreaterThan(content.fittingSize.height, height, "no line for the hint")
            try press("B", code: 11, in: window)
            pump { content.fittingSize.height == height }
            XCTAssertEqual(content.fittingSize.height, height, "the hint stayed")
        }
    }

    /// The Return that confirms the names, held a little too long, must not
    /// also press Done: the last step says which voices were not stored.
    func testAHeldReturnDoesNotCloseTheEnrollment() throws {
        let data = Self.data()
        var closed = 0
        let folder = try makeTempDirectory(prefix: "enrollment_return")
        let window = present(VoiceEnrollmentView(
            matcher: SpeakerMatcher(dbPath: folder.appendingPathComponent("speakers.json")),
            diarizerFactory: { MockDiarization() },
            onClose: { closed += 1 },
            initialStage: .naming(.init(
                url: folder.appendingPathComponent("voice.wav"),
                diarization: DiarizationResult(
                    segments: [], speakingTimes: data.speakingTimes, autoNames: [:], embeddings: data.embeddings,
                ),
                namingData: data, knownNames: [], speakerCount: 1,
            )),
        ))
        func nameFieldIsThere() -> Bool {
            window.contentView?.descendants(of: NSTextField.self).contains(where: \.isEditable) == true
        }

        try pressReturn(in: window)
        pump { !nameFieldIsThere() }
        XCTAssertFalse(nameFieldIsThere(), "test premise: the Return confirmed the names")
        try pressReturn(in: window, isRepeat: true)
        XCTAssertEqual(closed, 0)

        try pressReturn(in: window)
        XCTAssertEqual(closed, 1)
    }

    // MARK: - Not confirming

    /// The rest of a command typed elsewhere, and Return again because the
    /// first one seemed to do nothing.
    func testWithoutAClickNoReturnConfirms() throws {
        let (host, window) = show()

        try press("x", code: 7, in: window)
        for _ in 0 ..< 3 {
            try pressReturn(in: window)
        }

        XCTAssertTrue(host.confirmed.isEmpty)
        XCTAssertEqual(host.announced, Array(repeating: "Press Command-Return to confirm.", count: 3))
    }

    /// The missing lock alone does not make it a window the user opened.
    func testWithoutALockReturnStillNeedsAClick() throws {
        let (host, window) = show(gracePeriod: 0)

        try pressReturn(in: window)

        XCTAssertTrue(host.confirmed.isEmpty)
    }

    /// The monitor sees the events of the whole app.
    func testReturnAndClicksInAnotherWindowAreNotTheDialogs() throws {
        let (host, window) = show()
        let other = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: false,
        )
        other.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in other.close() }
        other.orderFront(nil)

        let event = try keyDown("\r", code: 36, in: other)
        NSApplication.shared.sendEvent(event)
        XCTAssertTrue(host.announced.isEmpty, "the dialog answered the other window's Return")
        XCTAssertEqual(monitorViews(in: window).map { $0.takes(event) }, [false], "the other window's Return ends here")

        try click(in: other)
        try pressReturn(in: window)
        XCTAssertTrue(host.confirmed.isEmpty, "a click in the other window counted")
        XCTAssertEqual(host.announced.count, 1)
    }

    /// Return goes to the session like Confirm, which refuses an answer that
    /// would leave nothing.
    func testReturnWithEverybodyMarkedLeavesThemOutInsteadOfNamingThem() throws {
        let (host, window) = try showMarked()

        try click(in: window)
        try pressReturn(in: window)

        XCTAssertEqual(host.leftOut, [["SPEAKER_00"]])
        XCTAssertEqual(host.confirmed, [])
    }

    /// The same label in the next meeting is somebody else.
    func testTheMarksDoNotGoOnToTheNextMeeting() throws {
        let (host, window) = try showMarked()
        var next = Self.data(suggestion: "Speaker B")
        next.transcript = .init(segments: [])
        lockAgain(host, window) { host.data = next }
        unlock(host, window)

        try click(in: window)
        try pressReturn(in: window)

        XCTAssertEqual(host.leftOut, [])
        XCTAssertEqual(host.confirmed, [["SPEAKER_00": "Speaker B"]])
    }

    /// It can be aimed at the window that was there before.
    func testAClickDuringTheLockDoesNotCount() throws {
        let (host, window) = show(gracePeriod: Self.longLock)
        XCTAssertFalse(isUnlocked(host, window), "test premise")
        try click(in: window)
        unlock(host, window)

        try pressReturn(in: window)

        XCTAssertTrue(host.confirmed.isEmpty)
        XCTAssertEqual(host.announced.count, 1)
    }

    func testReturnDuringTheLockDoesNotConfirm() throws {
        let (host, window) = show()
        try click(in: window)
        lockAgain(host, window)

        try pressReturn(in: window)

        XCTAssertTrue(host.confirmed.isEmpty)
        XCTAssertEqual(host.announced.count, 1)
    }

    /// Return held down since before the click is not a new one.
    func testAHeldReturnDoesNotConfirm() throws {
        let (host, window) = show()
        try click(in: window)

        try pressReturn(in: window, isRepeat: true)

        XCTAssertTrue(host.confirmed.isEmpty)
    }

    /// The field answers a Return by selecting its text, and the next stray
    /// letter would replace the name.
    func testAReturnThatDoesNotConfirmLeavesTheFieldAlone() throws {
        let (host, window) = show()
        let editor = try focusNameField(in: window)
        editor.setSelectedRange(NSRange(location: 3, length: 0))

        try pressReturn(in: window)

        XCTAssertEqual(host.announced.count, 1, "test premise: the Return arrived")
        XCTAssertIdentical(window.firstResponder, editor)
        XCTAssertEqual(editor.string, "Speaker A")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 0))
    }

    /// Return commits what an input method is composing; it is not the dialog's.
    func testReturnWhileComposingGoesToTheField() throws {
        let (host, window) = show()
        let editor = try focusNameField(in: window)
        editor.setMarkedText(
            "ni", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0),
        )
        XCTAssertTrue(editor.hasMarkedText(), "test premise")

        try pressReturn(in: window)

        XCTAssertTrue(host.announced.isEmpty)
        XCTAssertTrue(host.confirmed.isEmpty)
    }

    // MARK: - What starts it over

    /// The next meeting takes the window over, or a re-run brings new voices.
    func testNewDataForgetsTheClick() throws {
        let (host, window) = show()
        try click(in: window)
        lockAgain(host, window) { host.data = Self.data() }
        unlock(host, window)

        try pressReturn(in: window)

        XCTAssertTrue(host.confirmed.isEmpty)
        XCTAssertEqual(host.announced.count, 1)
    }

    /// A re-run takes the dialog away. One that failed brings it back with the
    /// data from before, so no new data says that this is a new start.
    func testTheClickBeforeAFailedRerunDoesNotCount() throws {
        let (host, window) = show()
        try click(in: window)
        let before = host.data
        host.data = nil
        pump { monitorViews(in: window).isEmpty }
        host.data = before
        waitForUnlock(host, window)

        try pressReturn(in: window)

        XCTAssertTrue(host.confirmed.isEmpty)
        XCTAssertEqual(host.announced.count, 1)
    }

    func testAnotherWaitingMeetingDoesNotForgetTheClick() throws {
        let (host, window) = show()
        try click(in: window)
        lockAgain(host, window)
        unlock(host, window)

        try pressReturn(in: window)

        XCTAssertEqual(host.confirmed.count, 1)
    }

    /// Clicked, back in the chat, then another meeting becomes ready and brings
    /// the dialog to the front, still on the first one.
    func testAClickFromBeforeTheFocusWasLostDoesNotCount() throws {
        let (host, window) = show()
        try click(in: window)
        lockAgain(host, window)
        loseAndRegainFocus(window)
        unlock(host, window)

        try pressReturn(in: window)

        XCTAssertTrue(host.confirmed.isEmpty)
        XCTAssertEqual(host.announced, [SpeakerNamingView.returnHint])
    }

    // MARK: - The hint and the monitor

    func testTheHintIsShownUntilAClick() throws {
        let (_, window) = show(gracePeriod: 0)
        let content = try XCTUnwrap(window.contentView)
        let height = content.fittingSize.height

        try pressReturn(in: window)
        pump { content.fittingSize.height > height }
        XCTAssertGreaterThan(content.fittingSize.height, height, "no line for the hint")

        try click(in: window)
        pump { content.fittingSize.height == height }
        XCTAssertEqual(content.fittingSize.height, height)
    }

    func testTheMonitorSeesKeysSentThroughTheApplication() throws {
        let (host, window) = show()

        try NSApplication.shared.sendEvent(keyDown("\r", code: 36, in: window))

        XCTAssertEqual(host.announced.count, 1)
    }

    func testADismantledMonitorNoLongerSeesKeys() throws {
        let (host, window) = show()
        let view = try XCTUnwrap(monitorViews(in: window).first)
        NamingInputMonitor.dismantleNSView(view, coordinator: ())

        try NSApplication.shared.sendEvent(keyDown("\r", code: 36, in: window))

        XCTAssertNotNil(view.window, "test premise: leaving the window did not stop it")
        XCTAssertTrue(host.announced.isEmpty)
    }

    /// The first name field has the focus as the dialog comes up, so stray
    /// typing lands in it and not only its Return matters.
    func testTheFirstNameFieldHasTheFocusFromTheStart() {
        let (_, window) = show()

        XCTAssertEqual((window.firstResponder as? NSTextView)?.string, "Speaker A")
    }
}

extension SpeakerNamingReturnKeyTests {
    // MARK: - Suggested names

    /// The button's own click comes before the names are in the fields, so it does
    /// not stand for having looked at them. Nor does the rest of a double click.
    func testAfterSuggestedNamesReturnNeedsAKeyOrAClick() throws {
        for wakes in [true, false] {
            let data = Self.data(suggestion: nil)
            let host = Host(data: data, gracePeriod: Self.lock)
            let suggestions = SpeakerNameSuggestions(source: "a", revision: data.revision, state: .names(["SPEAKER_00": "Alex"]))
            let dialog = SpeakerNamingView.answering(data: data, suggestions: suggestions, gracePeriod: Self.lock) { [host] result in
                host.answer(result)
            }
            host.marked = (data.jobID, dialog)
            let window = present(Root(host: host, openedByUser: false))
            waitForUnlock(host, window)
            try click(in: window)
            try dialog.inspect().find(viewWithAccessibilityIdentifier: A11yID.useSuggestedNames).button().tap()
            try click(in: window, count: 2)

            try pressReturn(in: window)
            XCTAssertEqual(host.confirmed, [])

            if wakes { try press("\u{F702}", code: 123, in: window) } else { try click(in: window) }
            try pressReturn(in: window)
            XCTAssertEqual(host.confirmed, [["SPEAKER_00": "Alex"]])
        }
    }
}
