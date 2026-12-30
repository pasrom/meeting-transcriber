import Foundation

/// Stands in for a stored provider this build does not have
/// (`AppSettings.isStoredProviderUnknown`), or for a selected connection that
/// cannot be read. Sends nothing: the notes fail, unlike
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

/// Stands in for a connection whose address is no http or https URL. Not the type
/// above, because there is a provider: the job says that the address is the reason.
package struct UnusableEndpointGenerator: ProtocolGenerating {
    package init() {}

    package func generate(
        transcript _: String, title _: String?, diarized _: Bool, meetingStartTime _: Date?, instructions _: ProtocolInstructions,
    ) throws -> String {
        throw ProtocolError.unusableEndpoint
    }
}
