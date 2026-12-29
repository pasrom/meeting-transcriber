import AppKit
import Core

/// The answer to Generate Meeting Notes from Transcript while the provider is
/// None or one this build does not have. An alert and not a notification, which
/// somebody may have refused: a click that does nothing visible looks broken.
enum MissingNotesProviderAlert {
    /// Whether to open the setting.
    @MainActor
    static func ask(isProviderUnknown: Bool) -> Bool {
        // The menu of the menu bar item leaves the app in the background.
        NSApp.activate(ignoringOtherApps: true)
        return make(isProviderUnknown: isProviderUnknown).runModal() == .alertFirstButtonReturn
    }

    @MainActor
    static func make(isProviderUnknown: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = isProviderUnknown ? "No meeting notes provider is available" : "No provider for meeting notes is chosen"
        alert.informativeText = "Choose one in \(SettingID.notesProvider.tab.location), then generate the notes again."
        alert.addButton(withTitle: "Open Meeting Notes Settings\u{2026}")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return alert
    }
}
