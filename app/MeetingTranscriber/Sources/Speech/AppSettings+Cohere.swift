import FluidAudio
import Foundation

/// What the Cohere engine makes of the stored `AppSettings.cohereLanguage`.
enum CohereLanguageSelection: Equatable {
    /// Empty: the model detects the language.
    case detect
    /// One of the 14 languages Cohere Transcribe was trained on.
    case language(String)
    /// A stored code Cohere does not support, written by another build or by
    /// hand; the Settings picker cannot produce one. The engine detects the
    /// language instead, and Settings says so next to the picker, so the
    /// fallback is never silent.
    case unsupported(String)
}

extension AppSettings {
    var cohereLanguageSelection: CohereLanguageSelection {
        guard !cohereLanguage.isEmpty else { return .detect }
        guard speechSupport.cohereSupports(cohereLanguage) else { return .unsupported(cohereLanguage) }
        return .language(cohereLanguage)
    }

    /// The language the Cohere engine is told, nil for detection, which also
    /// covers an unsupported stored code (`CohereLanguageSelection.unsupported`).
    var cohereLanguageOrNil: String? {
        guard case let .language(code) = cohereLanguageSelection else { return nil }
        return code
    }

    /// Whether Cohere Transcribe was trained on the ISO 639-1 code. Reaches the
    /// settings' Cohere language selection through `SpeechSettingsSupport.live`.
    static func cohereSupports(_ code: String) -> Bool {
        CohereAsrConfig.Language(rawValue: code) != nil
    }

    /// Cohere's language before the user has set one: the WhisperKit language
    /// when Cohere supports it, so someone switching engines keeps the language
    /// they had, and detection otherwise rather than a language Cohere lacks.
    static func initialCohereLanguage(whisperLanguage: String, supportedBy cohereSupports: (String) -> Bool) -> String {
        cohereSupports(whisperLanguage) ? whisperLanguage : ""
    }
}
