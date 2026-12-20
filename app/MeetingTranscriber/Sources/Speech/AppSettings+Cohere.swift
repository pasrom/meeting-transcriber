import Core
import FluidAudio
import Foundation

extension AppSettings {
    /// Whether Cohere Transcribe was trained on the ISO 639-1 code. Reaches the
    /// settings' Cohere language selection through `SpeechSettingsSupport.live`.
    static func cohereSupports(_ code: String) -> Bool {
        CohereAsrConfig.Language(rawValue: code) != nil
    }
}
