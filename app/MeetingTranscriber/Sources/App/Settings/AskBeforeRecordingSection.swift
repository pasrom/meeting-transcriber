import Core
import Detection
import SwiftUI

/// Ask Before Recording in the Meetings pane: one switch per watched native app.
struct AskBeforeRecordingSection: View {
    let settings: AppSettings
    /// See `MeetingsSettingsView.notificationVisibility`.
    let notificationVisibility: NotificationVisibility?

    /// As Apps to Watch calls it, where that is not the app's name.
    static func title(of app: AppMeetingPattern) -> String {
        app == .faceTime ? SettingID.watchFaceTime.name : app.appName
    }

    var body: some View {
        if settings.watchesNativeApps {
            Section(.askBeforeRecording) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(.askBeforeRecordingApps)
                        // Not on the section: every switch in it would report it.
                        .accessibilityIdentifier(A11yID.askBeforeRecordingApps)
                    Text("Watched apps are recorded without asking, except those switched on here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .settingRow(.askBeforeRecordingApps)
                ForEach(Array(settings.askFirstRows.enumerated()), id: \.element.first?.identity) { index, row in
                    Toggle(row.first.map(Self.title(of:)) ?? "", isOn: Binding(
                        get: { settings.asksFirst(row) }, set: { settings.setAsksFirst($0, for: row) },
                    ))
                    .accessibilityIdentifier(A11yID.askBeforeRecordingToggle(index))
                }
                warning
            }
        }
    }

    @ViewBuilder private var warning: some View {
        if let notificationVisibility,
           settings.askFirstRows.contains(where: settings.asksFirst),
           BrowserConsentReadiness.verdict(for: notificationVisibility) != .ready {
            ConsentWarningBox(
                headline: "Calls that ask first can be missed.",
                message: "The \"record this call?\" notification may not reach you. Allow notifications, "
                    + "banners and Time Sensitive alerts for Meeting Transcriber in System Settings.",
                messageID: A11yID.askBeforeRecordingWarning,
                buttonID: A11yID.askBeforeRecordingNotificationSettingsButton,
            )
        }
    }
}
