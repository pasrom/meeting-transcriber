import Core
import SpeechProcessing
import SwiftUI

/// The Parakeet rows of Settings → Transcription: which checkpoint loads
/// (`ParakeetModelSetting`) and the language hint. Shown only while Parakeet is
/// the engine.
struct ParakeetPickers: View {
    @Bindable var settings: AppSettings
    let engine: ParakeetEngine

    var body: some View {
        Picker("Model", selection: $settings.parakeetModel) {
            ForEach(ParakeetModelSetting.allCases, id: \.self) { model in
                Text(model.label).tag(model)
            }
        }
        .accessibilityIdentifier(A11yID.parakeetModelPicker)
        .help(
            "Parakeet Ultra is a post-training of v3 with the same languages. FluidAudio's "
                + "benchmarks put its word error rate below v3's at about the same speed. "
                + "About 630 MB (v3: 480 MB), downloaded the first time it is used. A change waits "
                + "until recordings, queued jobs and captions are done.",
        )

        if engine.modelVersion != settings.parakeetModel {
            Text(
                "\(engine.modelVersion.label) stays in use until recordings, queued jobs and "
                    + "captions are done.",
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(A11yID.parakeetModelPending)
        }

        Picker("Language", selection: $settings.parakeetLanguage) {
            ForEach(PickerLanguages.parakeet, id: \.code) { lang in
                Text(lang.label).tag(lang.code)
            }
        }
    }
}
