import SwiftUI

/// The Parakeet rows of Settings → Transcription, shown only while Parakeet is
/// the engine.
struct ParakeetPickers: View {
    @Bindable var settings: AppSettings

    var body: some View {
        if settings.transcriptionEngine == .parakeet {
            Picker("Language", selection: $settings.parakeetLanguage) {
                ForEach(PickerLanguages.parakeet, id: \.code) { lang in
                    Text(lang.label).tag(lang.code)
                }
            }
        }
    }
}
