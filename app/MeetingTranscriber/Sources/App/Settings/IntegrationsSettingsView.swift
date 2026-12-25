import Core
import SwiftUI

/// Settings → Integrations: where results go besides the output folder, and
/// what may drive the app from outside.
struct IntegrationsSettingsView: View {
    @Bindable var settings: AppSettings

    #if !APPSTORE
        /// The user's hooks; nil leaves the section out, which is what tests of
        /// other rows get.
        private(set) var hooksModel: HooksSettingsModel?
    #endif

    var body: some View {
        Form {
            RecordOnlyHint(settings: settings, tab: .integrations)

            NotionExportSettingsView(settings: settings)
            #if !APPSTORE
                if let hooksModel { HooksSettingsSection(model: hooksModel) }
                automationSection
            #endif
        }
        .formStyle(.grouped)
    }

    #if !APPSTORE
        /// Apart from `init`, whose parameters cannot differ by build variant.
        func hooks(_ model: HooksSettingsModel?) -> Self {
            var view = self
            view.hooksModel = model
            return view
        }

        private var automationSection: some View {
            Section(.automation) {
                SettingToggle(.automationAPI, isOn: $settings.debugRPCEnabled)
                Text(
                    "Exposes the local automation API + pipeline state on"
                        + " 127.0.0.1:9876 (POST /v1/transcribe, /v1/jobs, and"
                        + " /v1/watch to start/stop watching from a hotkey or"
                        + " Stream Deck; also `mt-cli`). Localhost-only,"
                        + " bearer-token auth. Off by default; enable for"
                        + " headless automation or shell-driven inspection.",
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    #endif
}
