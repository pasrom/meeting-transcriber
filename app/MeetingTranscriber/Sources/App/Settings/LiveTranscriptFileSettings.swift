import AppKit
import Core
import SwiftUI

/// Settings → Captions rows for the live transcript file (`LiveTranscriptFile`):
/// the toggle, what writing it means on hover, and a button that opens the folder.
/// Applies to recordings and standalone captions alike.
struct LiveTranscriptFileSettings: View {
    @Bindable var settings: AppSettings
    var directory: URL = AppPaths.liveTranscriptsDir
    /// Opens the folder in Finder. View tests replace it, so a tap opens no Finder window.
    var reveal: @MainActor (URL) -> Void = { _ = NSWorkspace.shared.open($0) }

    static let help =
        "Finalized captions are written as plain text to a new JSON Lines file per recording or "
            + "caption session, so a local tool can follow along. " + readersNote
            + " They are not deleted automatically."

    /// The App Store build keeps the files in its sandbox container, where macOS may
    /// ask before another app reads them; that prompt was not checked.
    #if APPSTORE
        private static let readersNote = "Other apps running under your user account may be able to read these files."
    #else
        private static let readersNote = "Any app running under your user account can read these files."
    #endif

    var body: some View {
        Toggle("Save captions to a file", isOn: $settings.liveTranscriptFileEnabled)
            .help(Self.help)
            .accessibilityIdentifier(A11yID.liveTranscriptFileToggle)
        // The folder appears with the first file; creating it here means the
        // button opens the folder even before that.
        Button("Open Captions Folder") {
            if LiveTranscriptFile.createDirectory(directory) { reveal(directory) }
        }
        .accessibilityIdentifier(A11yID.liveTranscriptFolderButton)
    }
}
