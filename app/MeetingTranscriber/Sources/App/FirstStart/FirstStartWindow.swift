import AppKit
import Core
import Foundation

/// When the welcome window is open: by itself on a new install until it was
/// closed once, and later when Settings asks for it.
///
/// Whether an install is new is known at its first launch only, so
/// `FirstLaunch` leaves the mark this reads. An existing user never gets one.
@MainActor
final class FirstStartWindow {
    static let id = "first-start"
    nonisolated static let pendingKey = "firstStartPending"

    private let defaults: UserDefaults
    private let endTest: () -> Void
    private var isRequested = false
    private var isQuitting = false

    /// - Parameter endTest: ends the test recording of the window and clears its result.
    init(defaults: UserDefaults = .standard, endTest: @escaping () -> Void) {
        self.defaults = defaults
        self.endTest = endTest
    }

    var opensAtLaunch: Bool {
        defaults.bool(forKey: Self.pendingKey)
    }

    /// False for a window macOS restored from the last session, which nobody asked for.
    var mayStayOpen: Bool {
        opensAtLaunch || isRequested
    }

    func request() {
        isRequested = true
    }

    /// Whoever quits with the window open has not finished with it. Above all that
    /// is macOS, which can offer to quit and reopen the app once audio recording is
    /// allowed, in the middle of the test. The test ends here and not when the window
    /// closes, which may come too late to stop its sound and remove the file.
    func appWillQuit() {
        isQuitting = true
        endTest()
    }

    /// Any way of closing it counts as having seen it, the red button too, but not
    /// a quit.
    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow)?.identifier?.rawValue == Self.id else { return }
        if !isQuitting { defaults.removeObject(forKey: Self.pendingKey) }
        isRequested = false
        endTest()
    }
}

extension Notification.Name {
    /// Posted by Settings → General to open the welcome window again.
    static let showFirstStart = Notification.Name("showFirstStart")
    /// Posted as soon as the app is asked to quit, before a window closes for it.
    static let appWillQuit = Notification.Name("appWillQuit")
}
