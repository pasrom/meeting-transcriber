import Foundation

/// What the Cohere engine makes of the stored `AppSettings.cohereLanguage`.
package enum CohereLanguageSelection: Equatable {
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

/// Which languages Cohere supports comes from the engine, through
/// `speechSupport` (`AppSettings.cohereSupports` in `AppSettings+Cohere.swift`).
package extension AppSettings {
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

    /// The WhisperKit language to start with. The picker once stored Filipino
    /// as "fil", a code Whisper does not have.
    internal static func whisperLanguage(stored: String?) -> String {
        stored == "fil" ? "tl" : stored ?? "de"
    }

    /// Cohere's language before the user has set one: the WhisperKit language
    /// when Cohere supports it, so someone switching engines keeps the language
    /// they had, and detection otherwise rather than a language Cohere lacks.
    internal static func initialCohereLanguage(whisperLanguage: String, supportedBy cohereSupports: (String) -> Bool) -> String {
        cohereSupports(whisperLanguage) ? whisperLanguage : ""
    }
}
