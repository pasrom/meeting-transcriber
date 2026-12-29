import CoreGraphics

/// The way from a permission row to its page in System Settings.
///
/// macOS lists the app on the page of Screen Recording only once it was asked
/// for the permission, so the first click of a session asks, for Accessibility
/// too. If macOS then raises its dialog, that is all: the page would open in
/// front of the dialog and hide it (measured on macOS 27.2), and the dialog has a
/// button to the page. Otherwise, and on every later click, the page opens.
///
/// Asking does not tell whether a dialog came up: the answer is "not granted"
/// for a new question and for one refused long ago. So this looks for a new
/// window of the process that shows these dialogs, whose name can be read
/// without any permission. If macOS ever names it differently, the page opens as
/// well and no click is without effect.
///
/// One click is worked on at a time and the newest wins: another click on the
/// same row changes nothing while this looks, one on another row takes over.
@MainActor
final class PermissionPageOpener {
    /// One for the session, as the Settings window may be closed in between.
    static let shared = PermissionPageOpener()

    private let hooks: PermissionHooks
    private let dialogs: () -> Set<Int>
    private let pause: () async -> Void
    private let open: (SystemSettingsPane) -> Void
    private var asked: Set<SystemSettingsPane> = []
    private var latestClick = 0
    /// The page whose click is looking for a dialog.
    private var waiting: SystemSettingsPane?

    init(
        hooks: PermissionHooks = .production,
        dialogs: @escaping () -> Set<Int> = PermissionPageOpener.dialogsOnScreen,
        pause: @escaping () async -> Void = { try? await Task.sleep(for: .milliseconds(100)) },
        open: @escaping (SystemSettingsPane) -> Void = { $0.open() },
    ) {
        self.hooks = hooks
        self.dialogs = dialogs
        self.pause = pause
        self.open = open
    }

    func lead(to pane: SystemSettingsPane) async {
        guard pane != waiting else { return }
        latestClick += 1
        let click = latestClick
        waiting = nil
        let before = dialogs()
        if !asked.contains(pane), ask(about: pane) {
            asked.insert(pane)
            waiting = pane
            // Up to two seconds, as the dialog belongs to another process.
            for _ in 0 ..< 20 {
                await pause()
                guard click == latestClick else { return }
                if !dialogs().isSubset(of: before) {
                    waiting = nil
                    return
                }
            }
            waiting = nil
        }
        open(pane)
    }

    /// Whether macOS was asked: not when the permission is granted, nor again for
    /// Screen Recording in a session that has asked, such as at a start of watching.
    private func ask(about pane: SystemSettingsPane) -> Bool {
        switch pane {
        case .screenCapture: hooks.requestScreenRecording()
        case .accessibility: hooks.requestAccessibility()
        default: false
        }
    }

    nonisolated private static func dialogsOnScreen() -> Set<Int> {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(windows.compactMap { window in
            guard window[kCGWindowOwnerName as String] as? String == "universalAccessAuthWarn" else { return nil }
            return window[kCGWindowNumber as String] as? Int
        })
    }
}
