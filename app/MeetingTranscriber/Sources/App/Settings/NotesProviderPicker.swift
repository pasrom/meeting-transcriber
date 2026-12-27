import Core
import SwiftUI

/// Who writes the notes, and where the transcript goes for it. In Settings and
/// in the welcome window.
struct NotesProviderPicker: View {
    @Bindable var settings: AppSettings

    var body: some View {
        SettingPicker(.notesProvider, selection: $settings.protocolProvider) {
            ForEach(ProtocolProvider.allCases, id: \.self) { provider in
                Text(provider.label).tag(provider)
            }
        }
        TranscriptDestinationNote(settings: settings)
    }
}
