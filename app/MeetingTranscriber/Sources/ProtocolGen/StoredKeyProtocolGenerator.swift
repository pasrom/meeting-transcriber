import Core
import Foundation

/// Writes notes with a provider whose API key is in the Keychain. The key is
/// read when notes are due, and once for all requests they take: macOS may ask
/// the user about each read, also after a Deny, and the read returns only once
/// they answered. So asking whether there is a provider reads nothing, and the
/// wait holds up no thread the app draws on.
package struct StoredKeyProtocolGenerator: ProtocolGenerating {
    let key: StoredAPIKey
    /// The provider with its key, nil when there is none or it cannot be read.
    let generator: @Sendable (_ apiKey: String?) -> any ProtocolGenerating

    package init(key: StoredAPIKey, generator: @escaping @Sendable (_ apiKey: String?) -> any ProtocolGenerating) {
        self.key = key
        self.generator = generator
    }

    package func generate(
        transcript: String, title: String?, diarized: Bool, meetingStartTime: Date?, instructions: ProtocolInstructions,
    ) async throws -> String {
        let value = await key.read().value
        return try await generator(value?.isEmpty == false ? value : nil).generate(
            transcript: transcript, title: title, diarized: diarized,
            meetingStartTime: meetingStartTime, instructions: instructions,
        )
    }
}
