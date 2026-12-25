import AppKit
import Core
import Pipeline
import SwiftUI

/// Settings → General: how the app starts, what it does with a meeting, where
/// files go and what macOS lets it do.
struct GeneralSettingsView: View {
    @Bindable var settings: AppSettings

    /// Backs the Launch at Login toggle. Nil hides the row.
    var loginItem: LoginItemController?

    /// Reads what macOS grants right now; tests count the calls.
    var readPermissions: () -> PermissionsStatus = { .current() }

    @State private var permissions = PermissionsStatus()

    var body: some View {
        Form {
            Section(.startup) {
                if let loginItem {
                    launchAtLogin(loginItem)
                }
                SettingToggle(.autoWatch, isOn: $settings.autoWatch)
            }

            Section(.mode) {
                SettingToggle(.recordOnly, isOn: $settings.recordOnly)
                if settings.recordOnly {
                    recordOnlyBanner
                }
            }

            OutputFolderSection(settings: settings)

            PermissionsSection(status: $permissions)
        }
        .formStyle(.grouped)
        // macOS owns the login-item status and the permissions, and the user can
        // change both in System Settings at any time, including while this
        // window stays open (the hint and the rows send them there), so re-read
        // them on appear and whenever the app comes back to the front.
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        loginItem?.refresh()
        permissions = readPermissions()
    }

    private func launchAtLogin(_ loginItem: LoginItemController) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingToggle(.launchAtLogin, isOn: Binding(
                get: { loginItem.isOn },
                set: { loginItem.setEnabled($0) },
            ))
            if let hint = loginItem.hint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier(A11yID.launchAtLoginHint)
            }
        }
    }

    private var recordOnlyBanner: some View {
        let display = OutputSettingsLogic.displayPath(
            for: settings.effectiveOutputDir.appendingPathComponent("recordings"),
            home: FileManager.default.homeDirectoryForCurrentUser,
        )
        return Label {
            VStack(alignment: .leading, spacing: 4) {
                Text("Record-only mode is active.")
                    .font(.callout.weight(.semibold))
                Text(
                    "Files land in `\(display)`. Each recording gets a `<timestamp>_meta.json` " +
                        "sidecar next to its WAVs. No transcription, diarization, or meeting notes " +
                        "generation runs on this device.",
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.blue)
        }
        .padding(8)
        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier(A11yID.recordOnlyBanner)
    }
}
