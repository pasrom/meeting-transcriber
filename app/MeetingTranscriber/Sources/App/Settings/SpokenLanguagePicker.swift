import Core
import SwiftUI

/// The language spoken in the meetings, for the engine in use. In Settings and
/// in the welcome window.
struct SpokenLanguagePicker: View {
    @Bindable var settings: AppSettings

    var body: some View {
        switch settings.transcriptionEngine {
        case .whisperKit:
            SettingPicker(.whisperKitLanguage, selection: $settings.whisperLanguage) {
                Self.options(PickerLanguages.whisperKit)
            }

        case .parakeet:
            SettingPicker(.parakeetLanguage, selection: $settings.parakeetLanguage) {
                Self.options(PickerLanguages.parakeet)
            }

        case .cohere:
            SettingPicker(.cohereLanguage, selection: $settings.cohereLanguage) {
                Self.options(PickerLanguages.cohere)
                // Without a matching tag the picker shows nothing for a stale code;
                // naming it keeps the row honest about what is stored.
                if case let .unsupported(code) = settings.cohereLanguageSelection {
                    Text("\(code) (not supported)").tag(code)
                }
            }
        }
    }

    private static func options(_ languages: [(code: String, label: String)]) -> some View {
        ForEach(languages, id: \.code) { language in
            Text(language.label).tag(language.code)
        }
    }
}
