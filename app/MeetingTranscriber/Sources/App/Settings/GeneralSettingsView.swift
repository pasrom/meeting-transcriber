import AppKit
import Core
import Pipeline
import SwiftUI

/// Settings → General: how the app starts, what it does with a meeting, where
/// files go and what macOS lets it do.
struct GeneralSettingsView: View {
    @Bindable var settings: AppSettings

    /// Backs the Launch at Login toggle. Nil hides the row.
    let loginItem: LoginItemController?

    /// Reads what macOS grants right now; tests count the calls.
    let readPermissions: () -> PermissionsStatus

    @State private var permissions = PermissionsStatus()
    @State private var folderChange: OutputFolderChange

    /// `recordingsDeleted`: see `OutputFolderChange.Count`. Not handed in, it is
    /// unknown, and a change of the folder asks.
    init(
        settings: AppSettings, loginItem: LoginItemController? = nil,
        readPermissions: @escaping () -> PermissionsStatus = { .current() },
        recordingsDeleted: @escaping OutputFolderChange.Count = { _ in nil },
    ) {
        self.settings = settings
        self.loginItem = loginItem
        self.readPermissions = readPermissions
        _folderChange = State(initialValue: OutputFolderChange(countDeleted: recordingsDeleted))
    }

    var body: some View {
        Form {
            Section(.startup) {
                if let loginItem {
                    launchAtLogin(loginItem)
                }
                SettingToggle(.autoWatch, isOn: $settings.autoWatch)
                SettingButton(.showWelcomeWindow) {
                    NotificationCenter.default.post(name: .showFirstStart, object: nil)
                }
            }

            Section(.mode) {
                SettingToggle(.recordOnly, isOn: $settings.recordOnly)
                if settings.recordOnly {
                    recordOnlyBanner
                }
            }

            OutputFolderSection(settings: settings, change: folderChange)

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
                    "New recordings are saved to \(display) without a transcript or meeting notes. "
                        + "A _meta.json file next to each one describes it, for processing it elsewhere.",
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
