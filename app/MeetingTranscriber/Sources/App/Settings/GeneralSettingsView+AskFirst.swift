import Core
import Detection
import SwiftUI

/// Settings → General → Ask Before Recording: one switch per watched native app.
extension GeneralSettingsView {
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

    @ViewBuilder var askBeforeRecordingSection: some View {
        if !askableApps.isEmpty {
            Section("Ask Before Recording") {
                ForEach(Array(askableApps.enumerated()), id: \.element) { index, app in
                    Toggle(app, isOn: asksBeforeRecording(app))
                        .accessibilityIdentifier(A11yID.askBeforeRecordingToggle(index))
                }
                Text("A call in a switched-on app is recorded only once you say so, in the notification or the menu bar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                askBeforeRecordingWarning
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

    @ViewBuilder private var askBeforeRecordingWarning: some View {
        if let notificationVisibility,
           askableApps.contains(where: settings.askBeforeRecordingApps.contains),
           BrowserConsentReadiness.verdict(for: notificationVisibility) != .ready {
            consentWarningBox(
                headline: "Calls that ask first can be missed.",
                message: "The \"record this call?\" notification may not reach you. Allow notifications, "
                    + "banners and Time Sensitive alerts for Meeting Transcriber in System Settings.",
                identifier: A11yID.askBeforeRecordingWarning,
            )
        }
    }
}
