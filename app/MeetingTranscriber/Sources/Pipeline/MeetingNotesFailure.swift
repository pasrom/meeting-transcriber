import Core
import Foundation
import ProtocolGen

/// Why a job's meeting notes could not be generated, as a kind with a fixed
/// sentence. Decided in the catch of `PipelineQueue.generateProtocol`, where
/// the error case is still known; the provider's own message, which for an
/// HTTP error carries part of the server's response body, goes to the log only.
enum MeetingNotesFailure: String, Codable, Equatable {
    // The case names are what snapshots store, as on `JobState`.
    // swiftlint:disable raw_value_for_camel_cased_codable_enum
    /// The Claude CLI answered that it is not signed in.
    case claudeSignedOut
    case claudeNotFound
    case claudeFailed
    /// `--help` was read, did not list `--safe-mode`, and a managed MCP
    /// config refused `--strict-mcp-config`. Updating the CLI fixes it.
    case claudeCLINeedsUpdate
    case timedOut
    case empty
    case truncated
    /// The model's context window was too small: the server dropped part of the
    /// transcript, or the window was full before the notes were finished. Saved as `truncated`, see `encode(to:)`.
    case transcriptCut
    /// The Claude CLI's answer hit the model's limit. Unlike `truncated`, there
    /// is a setting for it. Saved as `truncated`.
    case claudeAnswerCut
    /// The model declined. Saved as `providerRejected`.
    case refused
    case providerRejected
    case providerUnreachable
    /// A notes-only run found no provider: switched to None while it waited. Or the
    /// provider chosen is one this build does not have (`UnavailableProviderGenerator`).
    case noProvider
    /// The address set for the provider is no http or https URL. Saved as `providerUnreachable`.
    case unusableEndpoint
    /// The connection was changed while its key was being read. Saved as `providerUnreachable`.
    case connectionChanged
    /// A notes-only run could not read its transcript.
    case transcriptUnreadable
    case other
    // swiftlint:enable raw_value_for_camel_cased_codable_enum

    init(_ error: any Error) { // swiftlint:disable:this cyclomatic_complexity
        guard let error = error as? ProtocolError else {
            self = .other
            return
        }
        switch error {
        #if !APPSTORE
            // The CLI ends every sign-in problem ("Not logged in", "Invalid API
            // key") with "Please run /login", and only the CLI's own error is
            // read for it, so no other provider's text can send a user there.
            case let .cliFailed(_, message): self = message.contains("/login") ? .claudeSignedOut : .claudeFailed

            case .cliNotFound: self = .claudeNotFound

            case .timeout: self = .timedOut

            case .cliAnswerCut: self = .claudeAnswerCut

            case .cliContextFull: self = .transcriptCut

            case .cliNeedsSafeModeUpdate: self = .claudeCLINeedsUpdate
        #endif

        case .generationTimedOut: self = .timedOut

        case .emptyProtocol: self = .empty

        case .protocolTruncated, .generationInterrupted: self = .truncated

        case .refused: self = .refused

        case .providerUnavailable: self = .noProvider

        case .unusableEndpoint: self = .unusableEndpoint

        case .connectionChanged: self = .connectionChanged

        case .promptCut: self = .transcriptCut

        case .httpError: self = .providerRejected

        case .connectionFailed: self = .providerUnreachable
        }
    }

    /// A kind this version does not know, from a later one, must not cost the
    /// whole saved queue.
    init(from decoder: any Decoder) throws {
        self = try Self(rawValue: decoder.singleValueContainer().decode(String.self)) ?? .other
    }

    /// 0.10 and 0.11 drop the whole saved queue over a value they do not know, so
    /// a kind added since is saved as the nearest one they do. After a relaunch
    /// the job reads as that one.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        let known: Self = switch self {
        case .transcriptCut, .claudeAnswerCut: .truncated
        case .refused: .providerRejected
        case .unusableEndpoint, .connectionChanged: .providerUnreachable
        case .claudeCLINeedsUpdate: .claudeFailed
        default: self
        }
        try container.encode(known.rawValue)
    }

    /// One sentence, without the final full stop.
    var summary: String {
        switch self {
        case .claudeSignedOut: "The Claude CLI is not signed in"
        case .claudeNotFound: "The Claude CLI was not found"
        case .claudeFailed: "The Claude CLI stopped with an error"
        case .claudeCLINeedsUpdate: "The Claude CLI is too old for the MCP settings an organization manages on this Mac"
        case .timedOut: "The notes provider took too long"
        case .empty: "The notes provider returned no text"
        case .truncated: "The notes were cut off before they were finished"
        case .transcriptCut: "The model's context window was too small for the transcript, so the notes were not saved"
        case .claudeAnswerCut: "The notes were cut off at the model's output limit, so they were not saved"
        case .refused: "The model declined to write the notes"
        case .providerRejected: "The notes provider refused the request"
        case .providerUnreachable: "The notes provider could not be reached"
        case .noProvider: "No meeting notes provider is available"
        case .unusableEndpoint: "The endpoint of the notes provider is not a usable http or https URL"
        case .connectionChanged: "The connection to the notes provider was changed before anything was sent"
        case .transcriptUnreadable: "The saved transcript could not be read"
        case .other: "Generating them failed"
        }
    }

    /// What the user can do about it, when there is one thing to do.
    var hint: String? {
        switch self {
        case .claudeSignedOut: "Run claude in Terminal and sign in with /login."

        case .claudeCLINeedsUpdate: "Update the Claude CLI, then retry."

        case .noProvider: "Choose one in \(SettingID.notesProvider.tab.location), then retry."

        case .unusableEndpoint: "Correct the endpoint in \(SettingID.openAIEndpoint.tab.location), then retry."

        case .connectionChanged: "Retry to use the connection selected now."

        case .transcriptCut: "Choose a model with a larger context window, or set a larger one (in Ollama OLLAMA_CONTEXT_LENGTH), then retry."

        case .claudeAnswerCut:
            "Ask for shorter notes in the template, or raise CLAUDE_CODE_MAX_OUTPUT_TOKENS in the env block of ~/.claude/settings.json, then retry."

        case .refused: "Choose another model or provider, or change the notes template, then retry."

        // Also reached when the program chosen under "Claude CLI" is gone while
        // another one is installed, so the text names both ways out.
        case .claudeNotFound:
            "Install Claude Code (the Claude CLI), or choose another Claude CLI or meeting notes provider in "
                + "\(SettingID.notesProvider.tab.location)."

        default: nil
        }
    }
}
