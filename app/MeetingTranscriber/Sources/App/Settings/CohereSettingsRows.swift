import Core
import SwiftUI

/// The Cohere Transcribe rows of Settings → Transcription: the variant with
/// its measured hint, and the language, limited to the 14 Cohere knows.
struct CohereSettingsRows: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Picker("Model", selection: $settings.cohereModel) {
            ForEach(CohereModelVariant.allCases, id: \.self) { variant in
                Text(variant.label).tag(variant)
            }
        }
        .accessibilityIdentifier(A11yID.cohereModelPicker)
        caption(settings.cohereModel.hint)
        caption(
            "Beta. Cohere Transcribe 2.0 knows 14 languages; for any other language use WhisperKit. "
                + "The model downloads the first time it is needed.",
        )

        Picker("Language", selection: $settings.cohereLanguage) {
            ForEach(PickerLanguages.cohere, id: \.code) { lang in
                Text(lang.label).tag(lang.code)
            }
            // Without a matching tag the picker shows nothing for a stale code;
            // naming it keeps the row honest about what is stored.
            if case let .unsupported(code) = settings.cohereLanguageSelection {
                Text("\(code) (not supported)").tag(code)
            }
        }
        .accessibilityIdentifier(A11yID.cohereLanguagePicker)

        if case let .unsupported(code) = settings.cohereLanguageSelection {
            Text(Self.unsupportedLanguageWarning(code))
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(A11yID.cohereLanguageWarning)
        }
    }

    private static func unsupportedLanguageWarning(_ code: String) -> String {
        "The stored language \"\(code)\" is not one Cohere Transcribe knows, so it detects the language instead. "
            + "Pick a language here, or use WhisperKit for this one."
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
