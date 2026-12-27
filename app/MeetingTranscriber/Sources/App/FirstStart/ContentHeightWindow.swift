import AppKit
import SwiftUI

extension View {
    /// Makes the window as tall as this view wants to be, now and when its content
    /// changes, up to the room of the screen. Above that the view gets less, so it
    /// needs a part that scrolls. For a window with `.windowResizability(.contentSize)`.
    ///
    /// A grouped `Form` takes any height, and SwiftUI then opens the window at its
    /// default of 450 points, whatever the form holds.
    func windowAsTallAsContent() -> some View {
        modifier(ContentHeightWindow())
    }
}

/// The part of its screen a window may use, without the menu bar and the Dock.
struct ScreenRoom {
    var visibleFrame: @MainActor (NSWindow) -> NSRect? = { $0.screen?.visibleFrame }
    var allVisibleFrames: @MainActor () -> [NSRect] = { NSScreen.screens.map(\.visibleFrame) }
}

extension EnvironmentValues {
    @Entry var screenRoom = ScreenRoom()
}

/// How tall the window may be and where it has to be for that.
enum WindowRoom {
    /// What SwiftUI gives a window whose content names no height. A form that reports
    /// next to nothing must not leave a window nobody can enlarge.
    static let least: CGFloat = 450

    /// Rounded up, since the window takes whole points only and the page would
    /// otherwise scroll by the rest.
    ///
    /// - Parameters:
    ///   - visible: height of the screen without the menu bar and the Dock.
    ///   - titleBar: the part of it that the content does not get.
    static func contentHeight(ideal: CGFloat, visible: CGFloat, titleBar: CGFloat) -> CGFloat {
        min(max(ideal.rounded(.up), least), max(0, visible - titleBar))
    }

    /// The title bar stays where it is unless the bottom would leave the screen;
    /// then the window goes up by just that much. A window still too tall for the
    /// screen keeps its title bar in sight.
    static func originY(of frame: NSRect, in visible: NSRect) -> CGFloat {
        min(max(frame.minY, visible.minY), visible.maxY - frame.height)
    }
}

private struct ContentHeightWindow: ViewModifier {
    /// Nil until the window is known.
    @State private var space: Space?
    @Environment(\.screenRoom)
    private var room

    func body(content: Content) -> some View {
        IdealHeight(space: space ?? .beforeTheWindow(in: room)) { content }
            .background(ReadsSpace(space: $space))
    }

    struct Space: Equatable {
        var visible: CGFloat
        var titleBar: CGFloat

        /// For the first layout: the smallest screen, so that the window can only
        /// grow once its own is known.
        @MainActor
        static func beforeTheWindow(in room: ScreenRoom) -> Self {
            let titled = NSWindow.frameRect(forContentRect: .zero, styleMask: .titled)
            return Self(visible: room.allVisibleFrames().map(\.height).min() ?? .infinity, titleBar: titled.height)
        }
    }
}

/// Reports its ideal height for every proposal. Minimum and maximum are then the
/// same, and the window has no other height to take, a saved one included.
private struct IdealHeight: Layout {
    let space: ContentHeightWindow.Space

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let ideal = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let height = WindowRoom.contentHeight(ideal: ideal.height, visible: space.visible, titleBar: space.titleBar)
        return CGSize(width: ideal.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

private struct ReadsSpace: NSViewRepresentable {
    @Binding var space: ContentHeightWindow.Space?

    func makeNSView(context: Context) -> Reader {
        Reader(room: context.environment.screenRoom) { space = $0 }
    }

    func updateNSView(_: Reader, context _: Context) {}

    final class Reader: NSView {
        private let room: ScreenRoom
        private let onChange: (ContentHeightWindow.Space) -> Void
        private var isMoving = false

        init(room: ScreenRoom, onChange: @escaping (ContentHeightWindow.Space) -> Void) {
            self.room = room
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("not from a nib")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            center.addObserver(self, selector: #selector(stayOnScreen), name: NSWindow.didResizeNotification, object: window)
            center.addObserver(self, selector: #selector(read), name: NSWindow.didChangeScreenNotification, object: window)
            center.addObserver(
                self, selector: #selector(read), name: NSApplication.didChangeScreenParametersNotification, object: nil,
            )
            // On the next pass: this one is still building the view that takes it.
            DispatchQueue.main.async { [weak self] in self?.read() }
        }

        @objc
        private func read() {
            guard let window, let visible = room.visibleFrame(window) else { return }
            let titleBar = window.frame.height - window.contentLayoutRect.height
            onChange(.init(visible: visible.height, titleBar: titleBar))
            stayOnScreen()
        }

        /// In the same pass as the resize, so the window is never drawn outside. The
        /// move can make another screen the window's, which calls `read` before it
        /// returns. Answered with a move back, that would never end.
        @objc
        private func stayOnScreen() {
            guard !isMoving, let window, let visible = room.visibleFrame(window) else { return }
            let y = WindowRoom.originY(of: window.frame, in: visible)
            guard y != window.frame.minY else { return }
            isMoving = true
            defer { isMoving = false }
            window.setFrameOrigin(NSPoint(x: window.frame.minX, y: y))
        }
    }
}
