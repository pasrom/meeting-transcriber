import AppKit
import Core
import Detection
import SwiftUI

/// Apps to Watch in the Meetings pane: one row per app with its choice, and the
/// button that adds one.
struct AppsToWatchSection<AddApp: View>: View {
    let settings: AppSettings
    let rows: [WatchedAppRow]
    let anAppAsksFirst: Bool
    let showsFocusHint: Bool
    /// See `MeetingsSettingsView.notificationVisibility`.
    let notificationVisibility: NotificationVisibility?
    @ViewBuilder let addApp: AddApp

    var body: some View {
        Section(.appsToWatch) {
            explanation
            if anAppAsksFirst { warning }
            if showsFocusHint { FocusHint() }
            ForEach(rows) { row in
                if let builtIn = row.builtIn {
                    builtInRow(builtIn, row)
                } else {
                    ForEach(row.added, id: \.bundleID) { addedRow($0, row) }
                }
            }
            addApp
        }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(.askBeforeRecordingApps)
                // Not on the section: every control in it would report it.
                .accessibilityIdentifier(A11yID.askBeforeRecordingApps)
            Text("\"\(WatchChoice.askFirst.name)\" sends a notification when a call starts. Without an answer, nothing is recorded.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if PowerAssertionDetector.checksWhoSigned {
                Text("Teams, Zoom and Webex also ask when set to \"\(WatchChoice.automatic.name)\", if the app is not signed by its maker.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .settingRow(.askBeforeRecordingApps)
    }

    /// With a line for each added app that is the same one, so that it can still
    /// be removed.
    private func builtInRow(_ builtIn: BuiltInCallApp, _ row: WatchedAppRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingPicker(builtIn.setting, selection: choice(for: row)) { options }
            ForEach(row.added, id: \.bundleID) { app in
                HStack {
                    Text("Also added with \(SettingID.watchCustomApps.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    removeButton(app)
                }
            }
        }
    }

    private func addedRow(_ app: AddedCallApp, _ row: WatchedAppRow) -> some View {
        HStack {
            Image(nsImage: Self.icon(bundleID: app.bundleID))
                .resizable()
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            Picker(app.name, selection: choice(for: row)) { options }
                .accessibilityIdentifier(A11yID.watchCustomAppChoice(index(of: app)))
            removeButton(app)
        }
    }

    private var options: some View {
        ForEach(WatchChoice.allCases, id: \.self) { Text($0.name) }
    }

    private func choice(for row: WatchedAppRow) -> Binding<WatchChoice> {
        Binding(get: { settings.watchChoice(for: row) }, set: { settings.setWatchChoice($0, for: row) })
    }

    private func removeButton(_ app: AddedCallApp) -> some View {
        Button("Remove") { settings.removeAddedApp(app.bundleID) }
            .accessibilityLabel("Remove \(app.name)")
            .accessibilityIdentifier(A11yID.watchCustomAppRemove(index(of: app)))
    }

    /// Among the added apps, whichever row they are in.
    private func index(of app: AddedCallApp) -> Int {
        settings.addedCallApps.firstIndex { $0.bundleID == app.bundleID } ?? 0
    }

    private static func icon(bundleID: String) -> NSImage {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return NSWorkspace.shared.icon(for: .application)
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    @ViewBuilder private var warning: some View {
        if let notificationVisibility, BrowserConsentReadiness.verdict(for: notificationVisibility) != .ready {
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
