import Core
import Detection
import SwiftUI

/// Ask Before Recording in the Meetings pane: one switch per watched native app.
struct AskBeforeRecordingSection: View {
    let settings: AppSettings
    /// See `MeetingsSettingsView.notificationVisibility`.
    let notificationVisibility: NotificationVisibility?

    /// Watched native apps. Browser meetings always ask, so they are not
    /// listed. An added app that is a built-in's own has one row, not two.
    var askableApps: [AppMeetingPattern] {
        let builtIn = settings.watchApps
            .filter { $0 != AppMeetingPattern.browserMeetings.appName }
            .compactMap(AppMeetingPattern.forAppName)
        let added = settings.watchCustomApps.map(MicInputDetector.meetingPattern(ofAddedApp:))
        return (builtIn + added).reduce(into: []) { apps, app in
            if !apps.contains(where: app.isSameApp(as:)) { apps.append(app) }
        }
    }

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
                    Text("A call in a switched-on app is recorded only once you say so, in the notification or the menu bar.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .settingRow(.askBeforeRecordingApps)
                ForEach(Array(askableApps.enumerated()), id: \.element.identity) { index, app in
                    Toggle(Self.title(of: app), isOn: asksBeforeRecording(app))
                        .accessibilityIdentifier(A11yID.askBeforeRecordingToggle(index))
                }
                warning
            }
        }
    }

    private func asksBeforeRecording(_ app: AppMeetingPattern) -> Binding<Bool> {
        Binding(
            get: { asksFirst(app) },
            set: { ask in
                settings.askBeforeRecordingApps.removeAll { app.isMeant(byAskFirstEntry: $0) }
                if ask { settings.askBeforeRecordingApps.append(app.identity) }
            },
        )
    }

    private func asksFirst(_ app: AppMeetingPattern) -> Bool {
        settings.askBeforeRecordingApps.contains { app.isMeant(byAskFirstEntry: $0) }
    }

    @ViewBuilder private var warning: some View {
        if let notificationVisibility,
           askableApps.contains(where: asksFirst),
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
