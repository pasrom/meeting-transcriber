import Core
import Pipeline
import SwiftUI

/// Above the voices in the naming window: what the program that suggests names is
/// doing, and the button that takes what it suggests.
struct SuggestedNamesBar: View {
    let suggestions: SpeakerNameSuggestions
    /// Whether the button would fill a field.
    let canFill: Bool
    let fill: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            // Names and a file name are other people's text, never Markdown.
            Text(verbatim: Self.status(suggestions))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(A11yID.suggestedNamesStatus)
            if !suggestions.names.isEmpty {
                Button("Use Suggested Names", action: fill)
                    .controlSize(.small)
                    .disabled(!canFill)
                    .help("Fills the empty fields. A known speaker is left for you to choose.")
                    .accessibilityIdentifier(A11yID.useSuggestedNames)
            }
        }
    }

    static func status(_ suggestions: SpeakerNameSuggestions) -> String {
        let source = suggestions.source
        switch suggestions.state {
        case .asking: return "Asking \(source) for names\u{2026}"

        case let .names(names, people):
            let named = names.count == 1 ? "suggested 1 name" : "suggested \(names.count) names"
            let listed = people.count == 1 ? "listed 1 person" : "listed \(people.count) people"
            return switch (names.isEmpty, people.isEmpty) {
            case (true, true): "\(source) suggested no names."
            case (false, true): "\(source) \(named)."
            case (true, false): "\(source) \(listed)."
            case (false, false): "\(source) \(named) and \(listed)."
            }

        case .failed: return "\(source) gave no usable answer. See the hook in Settings."
        }
    }
}
