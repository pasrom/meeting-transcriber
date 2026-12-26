import Core
import SwiftUI

/// Who gets the transcripts with the chosen AI provider, in Settings → Meeting
/// Notes → AI Provider. In view rather than in the help: it leaves the Mac.
struct TranscriptDestinationNote: View {
    let settings: AppSettings

    var body: some View {
        if let destination {
            Text("Meeting transcripts are sent to \(destination).")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(A11yID.transcriptDestinationNote)
        }
    }

    private var destination: String? {
        switch settings.protocolProvider {
        #if !APPSTORE
            // Not simply Anthropic: the CLI can be set up for another cloud.
            case .claudeCLI: "the AI service the Claude CLI is set up for, normally Anthropic"
        #endif

        case .openAICompatible:
            // The same address the request uses, so an unusable entry names the default.
            switch settings.usedOpenAIEndpoint.host() {
            case let host? where Self.thisMac.contains(host.lowercased()): "\(host), a server on this Mac"
            case let host? where !host.isEmpty: host
            default: "the server set as Endpoint"
            }

        case .none: nil
        }
    }

    private static let thisMac: Set = ["localhost", "127.0.0.1", "::1"]
}
