import Foundation

/// The two answers `AppSettings` needs from the speech engines to validate its
/// own fields: whether a picked WhisperKit model folder is complete, and which
/// languages Cohere Transcribe was trained on. Both depend on the engine
/// packages, which the settings layer may not import, so the engine layer
/// passes them in through `AppSettings.init` (its `live` value), and every
/// settings instance carries the pair it was built with. Passed per instance
/// rather than set once in a static, so a settings object never exists without
/// them: `init` already uses both (the validation line and the first-launch
/// Cohere language).
package struct SpeechSettingsSupport: Sendable {
    /// Why a picked model folder cannot be loaded, or nil when it can.
    let checkWhisperKitModelFolder: @Sendable (URL) -> WhisperKitModelError?
    /// Whether Cohere Transcribe supports the ISO 639-1 code.
    let cohereSupports: @Sendable (String) -> Bool

    package init(
        checkWhisperKitModelFolder: @escaping @Sendable (URL) -> WhisperKitModelError?,
        cohereSupports: @escaping @Sendable (String) -> Bool,
    ) {
        self.checkWhisperKitModelFolder = checkWhisperKitModelFolder
        self.cohereSupports = cohereSupports
    }
}
