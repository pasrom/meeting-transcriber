import Foundation

/// Stands in for a stored provider this build does not have
/// (`AppSettings.isStoredProviderUnknown`). Sends nothing: the notes fail, unlike
/// with None, because the user asked for them. So the job says why it has none and
/// keeps them on offer until a provider is chosen.
package struct UnavailableProviderGenerator: ProtocolGenerating {
    package init() {}

    package func generate(
        transcript _: String, title _: String?, diarized _: Bool, meetingStartTime _: Date?, instructions _: ProtocolInstructions,
    ) throws -> String {
        throw ProtocolError.providerUnavailable
    }
}
