import Core
import SwiftUI

/// The row of an API key for the meeting notes: its name, the field, and why the
/// field is empty when a saved key could not be shown.
struct APIKeyRow: View {
    let setting: SettingID
    let identifier: String
    @Bindable var key: APIKeyDraft

    var body: some View {
        HStack {
            Text(setting)
            Spacer()
            DraftTextField("", value: key.saved, draft: $key.text, prompt: prompt, secure: true) { _ in
                key.commit()
            }
            .frame(width: MeetingNotesSettingsView.fieldWidth)
            .accessibilityLabel(setting)
            .accessibilityHint(key.notice ?? "")
            .accessibilityIdentifier(identifier)
        }
        .settingRow(setting)
        APIKeyNotice(key: key)
    }

    /// An empty field has no border until it is clicked, and this is what shows it.
    private var prompt: Text {
        key.state == .reading ? APIKeyNotice.readingPrompt : Text("Enter key (optional)")
    }
}

struct APIKeyNotice: View {
    static let readingPrompt = Text("Reading the saved key\u{2026}")

    let key: APIKeyDraft

    var body: some View {
        if let notice = key.notice {
            Label(notice, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .accessibilityIdentifier(A11yID.apiKeyNotice)
        }
    }
}
