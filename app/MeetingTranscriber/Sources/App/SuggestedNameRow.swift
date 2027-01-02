import Core
import SwiftUI

/// A name suggested for one voice, as a button under its field.
struct SuggestedNameRow: View {
    let label: String
    let name: String
    let source: String
    /// The saved speaker with this name, upper and lower case aside.
    let saved: String?
    let use: () -> Void

    /// A confirm looks for a profile of exactly this name.
    private var mark: String? {
        saved.map { $0 == name ? "known speaker" : "similar to known speaker \($0)" }
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: use) { Text(verbatim: name) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(.caption)
                .accessibilityLabel(Text(verbatim: "\(name), suggested for \(label) by \(source)\(mark.map { ", \($0)" } ?? "")"))
                .accessibilityIdentifier(A11yID.suggestedName(label))
            Text(verbatim: "suggested by \(source)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let mark {
                Text(verbatim: mark)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help(
                        saved == name
                            ? "Confirm can add this voice to the one saved under this name."
                            : "Confirm can save this voice as another speaker, since the names are not the same.",
                    )
                    .accessibilityHidden(true)
            }
        }
    }
}
