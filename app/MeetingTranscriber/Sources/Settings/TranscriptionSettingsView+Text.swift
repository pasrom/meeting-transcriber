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
                + "Live captions do not use CTC vocabulary rescoring."

        case .whisperKit:
            "Text file with one term per line. WhisperKit gets the terms as an experimental, "
                + "soft 32-token decoder hint; it is not a guaranteed correction. "
                + "Earlier terms have priority: put the ones that matter most first. "
                + "It applies to live captions only when they use "
                + "WhisperKit; language-specific live backends do not use it."

        case .cohere:
            "Cohere Transcribe has no way to take vocabulary hints, so the file is not used "
                + "while Cohere is selected. Canonical terminology below still applies."
        }
    }

    /// Describes the backend `LiveCaptionsGate` selects for the current transcription
    /// language: English → Parakeet EOU, a language Nemotron was trained on → Nemotron
    /// streaming, any other language → the standard re-transcribe engine; auto-detect too, unless the engine detects English first.
    static func captionBackendFootnote(
        strategy: LiveCaptionsGate.Strategy,
        languageIsSet: Bool,
        detectsLanguage: Bool,
    ) -> String {
        switch strategy {
        case .englishStreaming:
            "Caption backend follows your transcription language. English uses the "
                + "low-latency Parakeet streaming model."

        case .nemotronStreaming:
            "Caption backend follows your transcription language. It uses the low-latency "
                + "Nemotron multilingual streaming model (~0.6-0.7 GB, downloads on first use)."

        // Only an engine without the re-transcribe hook (Cohere) gets here, with
        // auto-detect or a language that has no streaming caption model.
        case .none:
            "Caption backend follows your transcription language. Cohere Transcribe has no live caption "
                + "path of its own, so with auto-detect or this language there are no live captions. "
                + "English and the languages of the Nemotron streaming model still get captions."

        case .reTranscribe:
            if languageIsSet {
                "Caption backend follows your transcription language. This language has no "
                    + "low-latency streaming model, so captions use the standard re-transcribe engine."
            } else if detectsLanguage {
                "Caption backend follows your transcription language. Auto-detect listens to the first few seconds of speech: "
                    + "English then streams through the low-latency Parakeet model; other languages use the standard re-transcribe engine."
            } else {
                "Caption backend follows your transcription language. Auto-detect uses the "
                    + "standard re-transcribe engine; set a specific language for low-latency streaming captions."
            }
        }
    }
}
