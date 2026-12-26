import AppKit

extension Notification {
    /// The scene id the app opens the Settings window under.
    static let settingsWindowID = "settings"

    /// Whether the Settings window posted this, for the notifications every
    /// window posts. Closing it only hides it, so neither a focus change nor
    /// `onDisappear` reaches its fields, and the draft owners listen for
    /// `NSWindow.willCloseNotification` instead.
    var isFromSettingsWindow: Bool {
        (object as? NSWindow)?.identifier?.rawValue == Self.settingsWindowID
    }
}
