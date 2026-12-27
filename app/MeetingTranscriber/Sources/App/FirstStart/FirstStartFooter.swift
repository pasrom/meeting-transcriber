import Core
import Pipeline
import SwiftUI

/// Watching as the welcome window sees it.
struct FirstStartWatching {
    var isOn: Bool
    /// False while a recording started by hand owns the watch loop, which then
    /// refuses a start without a word.
    var canStart: Bool
    var start: () -> Void
}

extension WatchingController {
    var forFirstStart: FirstStartWatching {
        FirstStartWatching(isOn: isWatching, canStart: !isManualRecording) { [weak self] in
            // Toggling would stop what began by itself since the button was drawn.
            guard let self, !isWatching else { return }
            toggleWatching()
        }
    }
}

/// The end of the welcome window: the app is switched on, or knowingly not.
struct FirstStartFooter: View {
    @Bindable var settings: AppSettings
    let watching: FirstStartWatching
    let onStart: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(nsImage: MenuBarIcon.image(badge: .inactive))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    if watching.isOn {
                        Text("The app is watching for calls. You find it in the menu bar.")
                    } else {
                        Text("The app lives in the menu bar. It notices calls only while it is watching.")
                    }
                    Text("Choose the apps in \(SettingID.watchTeams.tab.location).")
                }
            }
            SettingToggle(.autoWatch, isOn: $settings.autoWatch)
                .toggleStyle(.checkbox)
            if !watching.isOn {
                Text(prompts)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                buttons
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding()
    }

    @ViewBuilder private var buttons: some View {
        if watching.isOn {
            Button("Done", action: onDone)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier(A11yID.firstStartDoneButton)
                .background { escape }
        } else {
            Button("Not Now", action: onDone)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(A11yID.firstStartDoneButton)
            Button("Start Watching", action: onStart)
                .keyboardShortcut(.defaultAction)
                .disabled(!watching.canStart)
                .accessibilityIdentifier(A11yID.firstStartWatchButton)
        }
    }

    /// Escape closes here too; a button has one key only.
    private var escape: some View {
        Button("", action: onDone)
            .keyboardShortcut(.cancelAction)
            .opacity(0)
            .accessibilityHidden(true)
    }

    /// What a start by hand asks for (`WatchingController.requestStartPermissions`).
    private var prompts: String {
        if PermissionHealthCheck.accessibilityApplies, settings.watchTeams {
            "macOS may ask for the microphone, Screen Recording (meeting titles) and Accessibility (names in Teams)."
        } else {
            "macOS may ask for the microphone and Screen Recording (meeting titles)."
        }
    }
}
