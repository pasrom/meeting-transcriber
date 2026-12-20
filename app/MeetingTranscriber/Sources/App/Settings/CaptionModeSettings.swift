import Core
import SwiftUI

/// When live captions run, as one choice: never, during recordings
/// (`AppSettings.liveTranscriptionEnabled`), or always (standalone captions too).
/// "Always" is the runtime standalone toggle the menu also has, so it
/// reads "During recordings" again after a relaunch.
enum CaptionMode: CaseIterable {
    case off, recordings, always

    var label: String {
        switch self {
        case .off: "Off"
        case .recordings: "During recordings"
        case .always: "Always"
        }
    }

    init(captionRecordings: Bool, standalone: Bool) {
        self = standalone ? .always : captionRecordings ? .recordings : .off
    }
}

/// Settings → Captions "Show captions" picker. Leaving Off asks before the
/// first-use model download.
struct CaptionModeSettings: View {
    @Bindable var settings: AppSettings
    /// Whether turning captions on would start the first-use caption model download.
    var needsModelConsent = false
    /// Which caption backend runs, shown on hover.
    var help = ""
    /// Tests pass one; the app injects its controller into the environment.
    var controller: StandaloneCaptionsController?

    @Environment(StandaloneCaptionsController.self)
    private var environmentController: StandaloneCaptionsController?
    @State private var pendingMode: CaptionMode?

    static let modeHelp =
        "Always also captions the app chosen below while nothing is recording, "
            + "and goes back to During recordings when the app quits. "

    private var activeController: StandaloneCaptionsController? {
        controller ?? environmentController
    }

    private var mode: CaptionMode {
        CaptionMode(captionRecordings: settings.liveTranscriptionEnabled, standalone: activeController?.isEnabled == true)
    }

    var body: some View {
        Picker("Show captions", selection: Binding(get: { mode }, set: choose)) {
            ForEach(CaptionMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .help(Self.modeHelp + help)
        .accessibilityIdentifier(A11yID.captionModePicker)
        .alert(CaptionsSettingsView.captionModelAlertTitle, isPresented: Binding(
            get: { pendingMode != nil },
            set: { if !$0 { pendingMode = nil } },
        )) {
            Button("Cancel", role: .cancel) {}
            Button("Enable") { if let pendingMode { apply(pendingMode) } }
        } message: {
            Text(CaptionsSettingsView.captionModelAlertMessage)
        }
        if let failure = activeController?.failure {
            Text(failure)
                .font(.caption)
                .foregroundStyle(.red)
        }
        if activeController?.isPaused == true {
            Text(StandaloneCaptionsMenuItem.pausedLine)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let hint = activeController?.silenceHint {
            Text(hint)
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func choose(_ newMode: CaptionMode) {
        if refusesAlways(newMode) { return }
        if mode == .off, newMode != .off, needsModelConsent {
            pendingMode = newMode
        } else {
            apply(newMode)
        }
    }

    /// A refused Always leaves the mode as it was and shows why: turning on
    /// During recordings as a side effect would skip the download question the
    /// next time captions become available.
    private func refusesAlways(_ newMode: CaptionMode) -> Bool {
        guard newMode == .always else { return false }
        guard settings.standaloneCaptionsAppBundleIDOrNil == nil || activeController?.startRefusal != nil else { return false }
        activeController?.setEnabled(true)
        return true
    }

    /// The consent, when needed, was given before this runs.
    private func apply(_ newMode: CaptionMode) {
        settings.liveTranscriptionEnabled = newMode != .off
        activeController?.setEnabled(newMode == .always, downloadConsented: true)
    }
}
