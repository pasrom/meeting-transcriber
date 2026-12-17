import SwiftUI

/// The Parakeet rows of Settings → Transcription: which checkpoint loads
/// (`ParakeetModelSetting`) and the language hint. Shown only while Parakeet is
/// the engine.
struct ParakeetPickers: View {
    @Bindable var settings: AppSettings

    var body: some View {
        if settings.transcriptionEngine == .parakeet {
            Picker("Model", selection: $settings.parakeetModel) {
                ForEach(ParakeetModelSetting.allCases, id: \.self) { model in
                    Text(model.label).tag(model)
                }
            }
            .accessibilityIdentifier(A11yID.parakeetModelPicker)
            .help(
                "Parakeet Ultra is a post-training of v3 with the same languages. FluidAudio's "
                    + "benchmarks put its word error rate below v3's at about the same speed. "
                    + "About 630 MB, downloaded the first time it is used.",
            )

            Picker("Language", selection: $settings.parakeetLanguage) {
                ForEach(PickerLanguages.parakeet, id: \.code) { lang in
                    Text(lang.label).tag(lang.code)
                }
            }
        }
    }
}
