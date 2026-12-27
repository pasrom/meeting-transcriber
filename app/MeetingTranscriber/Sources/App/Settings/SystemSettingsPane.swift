import AppKit

/// A pane of System Settings the app can open.
enum SystemSettingsPane: String {
    /// Screen Recording and Audio Recording share one pane.
    case screenCapture = "com.apple.preference.security?Privacy_ScreenCapture"
    case microphone = "com.apple.preference.security?Privacy_Microphone"
    case accessibility = "com.apple.preference.security?Privacy_Accessibility"
    case sound = "com.apple.Sound-Settings.extension"

    var url: String {
        "x-apple.systempreferences:\(rawValue)"
    }

    @MainActor
    func open() {
        guard let url = URL(string: url) else { return }
        NSWorkspace.shared.open(url)
    }
}
