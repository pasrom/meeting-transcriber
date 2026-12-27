import Core
import Foundation

/// The explanatory texts of the Transcription pane, kept apart from the view's
/// layout so the view file stays under the file-length limit. Static so tests
/// can check each text without building the view.
extension TranscriptionSettingsView {
    /// Engine-specific terminology behaviour is deliberately explained next to
    /// the shared file picker: the engines consume the same file but provide
    /// different levels of influence over recognition.
    static func vocabularyHelpText(for engine: TranscriptionEngineSetting) -> String {
        switch engine {
        case .parakeet:
            "Text file with one term per line. Parakeet uses CTC rescoring for saved transcription. "
                + "Live captions do not use CTC vocabulary rescoring. "
                + "The rescoring corrects words in Latin letters only; for others, such as Cyrillic or Greek, "
                + "use \(SettingID.terminologyRules.name) below."

        case .whisperKit:
            "Text file with one term per line. WhisperKit gets the terms as an experimental, "
                + "soft 32-token decoder hint; it is not a guaranteed correction. "
                + "Earlier terms have priority: put the ones that matter most first. "
                + "It applies to live captions only when they use "
                + "WhisperKit; language-specific live backends do not use it."

        case .cohere:
            "Cohere Transcribe has no way to take vocabulary hints, so the file is not used "
                + "while Cohere is selected. \(SettingID.terminologyRules.name) below still apply."
        }
    }
}
