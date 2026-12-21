import Core
import Detection
import SwiftUI

/// Ask Before Recording in the Meetings pane: one switch per watched native app.
struct AskBeforeRecordingSection: View {
    let settings: AppSettings
    /// See `MeetingsSettingsView.notificationVisibility`.
    let notificationVisibility: NotificationVisibility?

    /// Watched native apps, by the name their detection carries. Browser
    /// meetings always ask, so they are not listed.
    var askableApps: [String] {
        let builtIn = settings.watchApps.filter { $0 != AppMeetingPattern.browserMeetings.appName }
        let added = settings.watchCustomApps.map(MicInputDetector.appDisplayName(bundleID:))
        // An added app can carry a built-in's name (added before its toggle).
        return (builtIn + added).reduce(into: []) { names, name in
            if !names.contains(name) { names.append(name) }
        }
    }

    var body: some View {
        if settings.watchesNativeApps {
            Section(.askBeforeRecording) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(.askBeforeRecordingApps)
                        // Not on the section: every switch in it would report it.
                        .accessibilityIdentifier(A11yID.askBeforeRecordingApps)
                    Text("A call in a switched-on app is recorded only once you say so, in the notification or the menu bar.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .settingRow(.askBeforeRecordingApps)
                ForEach(Array(askableApps.enumerated()), id: \.element) { index, app in
                    Toggle(app, isOn: asksBeforeRecording(app))
                        .accessibilityIdentifier(A11yID.askBeforeRecordingToggle(index))
                }
                warning
            }
        }
    }

    private func asksBeforeRecording(_ app: String) -> Binding<Bool> {
        Binding(
            get: { settings.askBeforeRecordingApps.contains(app) },
            set: { ask in
                settings.askBeforeRecordingApps.removeAll { $0 == app }
                if ask { settings.askBeforeRecordingApps.append(app) }
            },
        )
    }

    @ViewBuilder private var warning: some View {
        if let notificationVisibility,
           askableApps.contains(where: settings.askBeforeRecordingApps.contains),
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
