import Core
import Pipeline
import SwiftUI

/// The language of the notes, in Settings and in the welcome window.
struct NotesLanguagePicker: View {
    @Bindable var settings: AppSettings

    var body: some View {
        SettingPicker(.notesLanguage, selection: $settings.protocolLanguage) {
            ForEach(options, id: \.self) { language in
                Text(language).tag(language)
            }
        }
    }

    private var options: [String] {
        OutputSettingsLogic.mergePickerOptions(available: AppSettings.protocolLanguages, selected: settings.protocolLanguage)
    }
}
