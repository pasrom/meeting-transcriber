import AppKit
import Core
import SwiftUI

/// Settings → Captions "Live Captions Source": what live captions without a
/// recording hear. A recording captions its own audio instead.
struct StandaloneCaptionsSourceSettings: View {
    @Bindable var settings: AppSettings
    /// Regular apps running now, offered as sources. Tests replace it.
    var runningApps: @MainActor () -> [CaptionSourceApp] = { CaptionSourceApp.running() }

    static let note = "With \(SettingID.captionMode.name) set to \(CaptionMode.always.label), this app is captioned while nothing is recording, "
        + "so \(CaptionMode.always.label) needs one. During a recording, the recorded app is captioned instead."
    static let micHelp = "Bluetooth earbuds that are also your microphone switch to call-quality sound while it is on."

    var body: some View {
        SettingPicker(.standaloneCaptionsSource, selection: $settings.standaloneCaptionsAppBundleID) {
            Text("None").tag(String?.none)
            ForEach(sourceApps) { app in
                Text(app.name).tag(Optional(app.bundleID))
            }
        }
        SettingToggle(.standaloneCaptionsMicrophone, isOn: $settings.standaloneCaptionsIncludeMic)
            .rowDisabled(settings.noMic)
            .help(settings.noMic ? "Off while \(SettingID.noMicrophone.tab.label) uses No microphone" : Self.micHelp)
        CaptionsSettingsView.footnote(Self.note)
    }

    /// The running apps, plus the chosen one when it is not running, so the picker
    /// still shows it.
    private var sourceApps: [CaptionSourceApp] {
        var apps = runningApps()
        if let chosen = settings.standaloneCaptionsAppBundleIDOrNil, !apps.contains(where: { $0.bundleID == chosen }) {
            apps.append(CaptionSourceApp(bundleID: chosen, name: StandaloneCaptionsController.appName(bundleID: chosen)))
        }
        return apps
    }
}

/// An app standalone captions can hear, by bundle ID.
struct CaptionSourceApp: Identifiable, Equatable {
    let bundleID: String
    let name: String

    var id: String {
        bundleID
    }

    /// Regular (Dock) apps running now, this one excluded, sorted by name.
    @MainActor
    static func running() -> [Self] {
        let own = Bundle.main.bundleIdentifier
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> Self? in
            guard app.activationPolicy == .regular, let bundleID = app.bundleIdentifier, bundleID != own else { return nil }
            return Self(bundleID: bundleID, name: app.localizedName ?? bundleID)
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
