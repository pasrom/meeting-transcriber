import Core
import Foundation

extension SpeechSettingsSupport {
    /// The engines' real checks: the folder check the WhisperKit load uses, and
    /// the languages FluidAudio's Cohere model lists.
    static let live = SpeechSettingsSupport(
        checkWhisperKitModelFolder: WhisperKitLocalSnapshot.checkModelFolder,
        cohereSupports: AppSettings.cohereSupports,
    )
}

package extension AppSettings {
    /// What every caller outside the settings layer uses: the designated init
    /// with the engines' checks (`SpeechSettingsSupport.live`) passed in.
    convenience init(
        defaults: UserDefaults = .standard,
        apiKeyAccount: String = "openAIAPIKey",
        claudeAPIKeyAccount: String = "claudeAPIKey",
        notionAPIKeyAccount: String = "notionAPIKey",
        keychain: KeychainAccess = .live,
        defaultOutputDir: URL = AppPaths.downloadsProtocolsDir,
    ) {
        self.init(
            speechSupport: .live,
            defaults: defaults,
            apiKeyAccount: apiKeyAccount,
            claudeAPIKeyAccount: claudeAPIKeyAccount,
            notionAPIKeyAccount: notionAPIKeyAccount,
            keychain: keychain,
            defaultOutputDir: defaultOutputDir,
        )
    }
}
