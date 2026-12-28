import Core
import os.log
import WhisperKit

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WhisperKitEngine")

extension WhisperKitEngine {
    /// `language` as the loaded model can take it, nil for detection.
    ///
    /// WhisperKit does not refuse a code the model has no token for; it decodes
    /// with a wrong token in the language's place. Cantonese has a token in the
    /// large-v3 family only, and the models before it learned it as Chinese.
    /// Any other code the model does not know is left to its detection.
    func modelLanguage(_ language: String?, for client: any WhisperDecodingClient) -> String? {
        // An English-only model takes no language token.
        guard let language, client.isMultilingual, let tokenizer = client.tokenizer else { return language }
        let known = (language == "yue" ? ["yue", "zh"] : [language]).first { code in
            let token = "<|\(code)|>"
            // An unknown name resolves to the unknown token's id, so only an
            // id that maps back to the same name counts.
            return tokenizer.convertTokenToId(token).flatMap(tokenizer.convertIdToToken) == token
        }
        if known != language, isNewLanguageGap(language) {
            logger.warning(
                "whisper_language_not_in_model language=\(language, privacy: .public) using=\(known ?? "detection", privacy: .public)",
            )
        }
        return known
    }

    /// True once per model and code. Live captions decode many short pieces,
    /// and each would log the same again.
    func isNewLanguageGap(_ language: String) -> Bool {
        reportedLanguageGaps.insert([modelVariant, language]).inserted
    }
}
