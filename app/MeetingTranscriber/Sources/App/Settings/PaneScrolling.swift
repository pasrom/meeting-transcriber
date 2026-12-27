import AppKit
import SwiftUI

/// Scrolls a grouped `Form` to a row. `ScrollViewReader.scrollTo` left the
/// grouped `Form` unscrolled on macOS 27, so this drives AppKit directly.
@MainActor
enum PaneScrolling {
    /// By the least amount that brings `rect`, in the row's coordinates, into
    /// view. Its top stays in view when it is taller than the pane.
    static func reveal(_ rect: NSRect, of row: NSView, animated: Bool) {
        scroll(row, to: rect, animated: animated) { rect, visible in
            let below = rect.maxY - visible.maxY
            let above = rect.minY - visible.minY
            return visible.minY + (above < 0 ? above : max(0, min(below, above)))
        }
    }

    /// To the middle of the pane, as far as the page reaches.
    static func centre(_ row: NSView, animated: Bool) {
        row.enclosingScrollView?.documentView?.layoutSubtreeIfNeeded()
        scroll(row, to: row.bounds, animated: animated) { rect, visible in rect.midY - visible.height / 2 }
    }

    /// The new top is worked out as if y grew downwards, which AppKit leaves to
    /// the view.
    private static func scroll(
        _ row: NSView, to rect: NSRect, animated: Bool, top: (_ rect: NSRect, _ visible: NSRect) -> CGFloat,
    ) {
        guard let scrollView = row.enclosingScrollView, let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let down: (NSRect) -> NSRect = { rect in
            document.isFlipped ? rect : NSRect(x: rect.minX, y: -rect.maxY, width: rect.width, height: rect.height)
        }
        let visible = clip.bounds
        let newTop = top(down(document.convert(rect, from: row)), down(visible))
        let y = document.isFlipped ? newTop : -newTop - visible.height
        let target = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: visible.minX, y: y), size: visible.size)).origin
        guard target != visible.origin else { return }
        guard animated else {
            clip.setBoundsOrigin(target)
            scrollView.reflectScrolledClipView(clip)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.3
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            clip.animator().setBoundsOrigin(target)
            scrollView.reflectScrolledClipView(clip)
        }
    }
}

/// Behind the row that opens a group: brings the rows it opened into view, as
/// far as the row itself stays there. While `pending`, the rows are what the
/// page has grown by.
struct ScrollsOpenedRowsIntoView: NSViewRepresentable {
    let pending: Bool
    let animated: Bool
    let onScrolled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ row: NSView, context: Context) {
        guard pending, !context.coordinator.scheduled else { return }
        context.coordinator.scheduled = true
        let heightBefore = row.enclosingScrollView?.documentView?.frame.height
        // On the next pass, after the new rows are laid out.
        DispatchQueue.main.async { [weak row, animated, onScrolled, coordinator = context.coordinator] in
            if let row, let heightBefore, let document = row.enclosingScrollView?.documentView {
                document.layoutSubtreeIfNeeded()
                let grown = max(0, document.frame.height - heightBefore)
                var rect = row.bounds
                rect.size.height += grown
                if !row.isFlipped { rect.origin.y -= grown }
                PaneScrolling.reveal(rect, of: row, animated: animated)
            }
            coordinator.scheduled = false
            onScrolled()
        }
    }

    final class Coordinator {
        var scheduled = false
    }
}

/// Behind a row: brings the whole row into view while `isPending`, then reports
/// that it has.
///
/// The owner keeps the request, not the row's view: a `Form` can give a row whose
/// content changes a new view, and the one that was asked is out of the page by the
/// time it would scroll (measured on macOS 27).
struct ScrollsRowIntoView: NSViewRepresentable {
    let isPending: Bool
    let animated: Bool
    let onScrolled: () -> Void

    func makeNSView(context _: Context) -> Row {
        Row()
    }

    func updateNSView(_ row: Row, context _: Context) {
        row.request = isPending ? self : nil
    }

    final class Row: NSView {
        var request: ScrollsRowIntoView? {
            didSet { scrollSoon() }
        }

        private var isScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scrollSoon()
        }

        /// On the next pass, after the row has its new height.
        private func scrollSoon() {
            guard request != nil, !isScheduled else { return }
            isScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                isScheduled = false
                guard let request, let document = enclosingScrollView?.documentView else { return }
                self.request = nil
                document.layoutSubtreeIfNeeded()
                PaneScrolling.reveal(bounds, of: self, animated: request.animated)
                request.onScrolled()
            }
        }
    }
}
