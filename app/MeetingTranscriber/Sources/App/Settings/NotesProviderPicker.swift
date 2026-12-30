import Core
import SwiftUI

/// Who writes the notes, and where the transcript goes for it. In Settings and
/// in the welcome window.
struct NotesProviderPicker: View {
    @Bindable var settings: AppSettings

    var body: some View {
        SettingPicker(.notesProvider, selection: $settings.chosenProtocolProvider) {
            if settings.isStoredProviderUnknown {
                Text("Not Available").tag(ProtocolProvider?.none)
            }
            ForEach(ProtocolProvider.allCases, id: \.self) { provider in
                Text(provider.label).tag(ProtocolProvider?.some(provider))
            }
        }
        if settings.isStoredProviderUnknown {
            Text("The provider chosen before is not available in this version of the app. No meeting notes are made until you choose another.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(A11yID.unknownNotesProviderNote)
        }
        if settings.isNotesProviderUnavailable, !settings.isStoredProviderUnknown {
            Text("The selected connection cannot be read. No meeting notes are made until you select or add one.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(A11yID.unreadableConnectionNote)
        } else {
            TranscriptDestinationNote(settings: settings)
        }
    }
}
