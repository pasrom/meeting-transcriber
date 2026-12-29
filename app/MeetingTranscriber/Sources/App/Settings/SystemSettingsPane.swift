import AppKit

/// A pane of System Settings the app can open.
enum SystemSettingsPane: String {
    /// Screen Recording and Audio Recording share one pane.
    case screenCapture = "com.apple.preference.security?Privacy_ScreenCapture"
    case microphone = "com.apple.preference.security?Privacy_Microphone"
    case accessibility = "com.apple.preference.security?Privacy_Accessibility"
    case sound = "com.apple.Sound-Settings.extension"
    case focus = "com.apple.Focus-Settings.extension"

    var url: String {
        "x-apple.systempreferences:\(rawValue)"
    }

    var buttonTitle: String {
        switch self {
        case .screenCapture: "Open Audio Permissions\u{2026}"
        case .microphone: "Open Microphone Settings\u{2026}"
        case .accessibility: "Open Accessibility Settings\u{2026}"
        case .sound: "Open Sound Settings\u{2026}"
        case .focus: "Open Focus Settings\u{2026}"
        }
    }

    @MainActor
    func open() {
        guard let url = URL(string: url) else { return }
        NSWorkspace.shared.open(url)
    }
}
