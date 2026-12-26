import AppKit
import SwiftUI

/// Behind the sidebar: gives the list of panes the keyboard when the window
/// opens, and again for every new `request`.
///
/// Left alone, AppKit takes the first view that accepts it, which is the search
/// field or a text field of the pane, depending on the pane. SwiftUI's
/// `defaultFocus` on the list changed nothing about that on macOS 27.3.
struct FocusesPaneList: NSViewRepresentable {
    let request: Int

    func makeNSView(context _: Context) -> Anchor {
        Anchor()
    }

    func updateNSView(_ anchor: Anchor, context _: Context) {
        anchor.focusList(for: request)
    }

    final class Anchor: NSView {
        private var handled: Int?
        private var hasOpened = false

        /// The first request is the opening, which waits for the window. A later
        /// one without a window is dropped: made up for, it could take the
        /// keyboard from the search field.
        func focusList(for request: Int) {
            defer { handled = request }
            guard let handled, handled != request, window != nil else { return }
            focusList()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !hasOpened else { return }
            hasOpened = true
            focusList()
        }

        private func focusList() {
            // On the next pass: the list may be coming back in this one, in
            // place of the results of a search.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, let list = paneList else { return }
                window.makeFirstResponder(list)
            }
        }

        /// Looked for on this side of the split only: a pane can have lists too.
        private var paneList: NSTableView? {
            sequence(first: self as NSView, next: \.superview).lazy
                .prefix { !($0 is NSSplitView) }
                .compactMap(Self.list).first
        }

        private static func list(in view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap(list).first
        }
    }
}
