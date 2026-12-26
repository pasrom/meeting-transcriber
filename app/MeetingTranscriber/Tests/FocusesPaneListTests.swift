import AppKit
@testable import MeetingTranscriber
import XCTest

/// Which list `FocusesPaneList` gives the keyboard, and when, without SwiftUI.
/// The Settings window around it is `SettingsSearchFieldTests`.
@MainActor
final class FocusesPaneListTests: XCTestCase {
    /// Asked for while the view is in no window, the list must not take the
    /// keyboard later, from whatever has it by then.
    func testARequestWithoutAWindowIsNotMadeUpFor() {
        let (anchor, sidebar, list) = (FocusesPaneList.Anchor(), NSView(), PlainList())
        [anchor, list].forEach(sidebar.addSubview)
        let (window, field) = plainWindow([sidebar])
        anchor.focusList(for: 0)
        pump { window.firstResponder === list }
        XCTAssertIdentical(window.firstResponder, list, "the window opened")

        anchor.removeFromSuperview()
        anchor.focusList(for: 1)
        window.makeFirstResponder(field)
        sidebar.addSubview(anchor)
        anchor.focusList(for: 1)
        pump(timeout: 0.2) { false }
        XCTAssertNotIdentical(window.firstResponder, list)

        anchor.focusList(for: 2)
        pump { window.firstResponder === list }
        XCTAssertIdentical(window.firstResponder, list, "a new request")
    }

    /// While results stand in for the panes, the next list is one of the pane's.
    func testAListOfThePaneIsNeverFocused() {
        let (anchor, sidebar, pane, list) = (FocusesPaneList.Anchor(), NSView(), NSView(), PlainList())
        sidebar.addSubview(anchor)
        pane.addSubview(list)
        let split = NSSplitView()
        [sidebar, pane].forEach(split.addArrangedSubview)
        let (window, _) = plainWindow([split])
        anchor.focusList(for: 0)
        anchor.focusList(for: 1)
        pump(timeout: 0.2) { false }
        XCTAssertNotIdentical(window.firstResponder, list)
    }

    /// Without SwiftUI, with a field that can have the keyboard.
    private func plainWindow(_ views: [NSView]) -> (NSWindow, NSTextField) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in window.close() }
        let field = NSTextField(string: "")
        (views + [field]).forEach { window.contentView?.addSubview($0) }
        return (window, field)
    }
}

/// A table without columns declines the keyboard; this one never does.
private final class PlainList: NSTableView {
    override var acceptsFirstResponder: Bool {
        true
    }
}
