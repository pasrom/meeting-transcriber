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
                    "Lets a hotkey, a Stream Deck or a script on this Mac start and stop recordings, transcribe files "
                        + "and read the results. Off by default. Any program on this Mac that has the access token can use it, "
                        + "also to see what the app is doing and to operate its Settings window.",
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    #endif
}
