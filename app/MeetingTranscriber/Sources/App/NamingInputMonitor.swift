import AppKit
import SwiftUI

/// Reports plain Return, other keys and the clicks in the window this view sits
/// in, and when that window stops being the key window, for `NamingReturnKeyGate`.
/// Takes plain Return out of the event stream.
///
/// Return has to be taken before the window sees it: a text field answers one
/// by selecting its whole text, so the next stray letter would replace the
/// name in it. A local event monitor also sees what SwiftUI's own handlers do
/// not: `onKeyPress` needs the focus, and a tap gesture misses a click that a
/// button or a text field takes.
struct NamingInputMonitor: NSViewRepresentable {
    enum Input {
        case returnKey
        case otherKey
        case click
        case focusLost
    }

    let onInput: (Input) -> Void

    func makeNSView(context _: Context) -> MonitorView {
        MonitorView()
    }

    func updateNSView(_ view: MonitorView, context _: Context) {
        view.onInput = onInput
    }

    static func dismantleNSView(_ view: MonitorView, coordinator _: ()) {
        view.stop()
    }

    final class MonitorView: NSView {
        var onInput: ((Input) -> Void)?
        private var monitor: Any?
        /// Return and the keypad's Enter.
        private static let returnKeyCodes: Set<UInt16> = [36, 76]

        /// Called with no window too, when the view leaves its window.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
                MainActor.assumeIsolated { self?.takes(event) == true } ? nil : event
            }
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowResignedKey), name: NSWindow.didResignKeyNotification, object: window,
            )
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        }

        @objc
        private func windowResignedKey(_: Notification) {
            onInput?(.focusLost)
        }

        /// Reports `event` and returns whether it ends here.
        func takes(_ event: NSEvent) -> Bool {
            guard let window, event.window === window else { return false }
            if event.type == .leftMouseDown {
                // The second half of a double click is no new one: on the button that
                // fills in names it would stand for having looked at them.
                if event.clickCount <= 1 { onInput?(.click) }
                return false
            }
            guard isPlainReturn(event, in: window) else {
                if !Self.returnKeyCodes.contains(event.keyCode) { onInput?(.otherKey) }
                return false
            }
            // A held key is one press.
            if !event.isARepeat { onInput?(.returnKey) }
            return true
        }

        private func isPlainReturn(_ event: NSEvent, in window: NSWindow) -> Bool {
            guard Self.returnKeyCodes.contains(event.keyCode),
                  event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
            else { return false }
            // An input method still composing takes this Return to commit its text.
            return (window.firstResponder as? NSTextView)?.hasMarkedText() != true
        }
    }
}
