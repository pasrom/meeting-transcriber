import AppKit
import SwiftUI

/// A recording prompt that may not be seen, with the way to fix it.
struct ConsentWarningBox: View {
    let headline: String
    let message: String
    let messageID: String
    let buttonID: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(headline)
                    .font(.callout.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(messageID)
                Button("Open Notification Settings") {
                    NSWorkspace.shared.open(Self.notificationSettingsURL)
                }
                .buttonStyle(.link)
                .font(.caption)
                .accessibilityIdentifier(buttonID)
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
        .padding(8)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
    }

    /// Deep link to System Settings > Notifications. Verified to land on the
    /// Notifications pane rather than merely opening the app.
    private static let notificationSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.notifications",
    )!
}
