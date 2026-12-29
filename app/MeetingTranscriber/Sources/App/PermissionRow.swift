import SwiftUI

/// A permission with its state as a colored icon, a help popover and, while it is
/// missing, a link to its page in System Settings, which the help offers too.
struct PermissionRow: View {
    let label: String
    let detail: String
    var granted: Bool
    var warning: Bool = false
    var optional: Bool = false
    var help: String = ""
    /// Opens the page in System Settings; nil where nobody could change it there,
    /// or not yet, as the page does not list the app before macOS has asked.
    var openPage: (() -> Void)?
    /// Goes on the label: on the row, everything inside would report it.
    var identifier: String = ""
    @State private var showingHelp = false

    private var icon: String {
        if granted { return "checkmark.circle.fill" }
        if warning || optional { return "exclamationmark.triangle.fill" }
        return "xmark.circle.fill"
    }

    private var linksToPage: Bool {
        !granted && openPage != nil
    }

    private var iconColor: Color {
        if granted { return .green }
        if warning || optional { return .orange }
        return .red
    }

    var body: some View {
        HStack {
            Image(systemName: icon)
                .foregroundStyle(iconColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .accessibilityIdentifier(identifier)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if linksToPage {
                    openButton
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            Spacer()
            if !help.isEmpty {
                Button {
                    showingHelp.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Help for \(label)")
                .popover(isPresented: $showingHelp) {
                    helpContent
                }
            }
        }
    }

    var helpContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(help)
                .font(.callout)
            if openPage != nil {
                openButton
            }
        }
        .padding()
    }

    private var openButton: some View {
        Button("Open System Settings\u{2026}") {
            openPage?()
            showingHelp = false
        }
    }
}
