import Core
import SwiftUI

/// Says at the top of a pane what record-only mode leaves out there, and leads
/// to the switch. Nothing is disabled: the mode acts on new recordings alone,
/// while live captions, imported files and meetings recorded before go through
/// the same steps as ever (`WatchLoop.stopAndEnqueue` is where it branches off).
struct RecordOnlyHint: View {
    let settings: AppSettings
    let tab: SettingsTab

    @Environment(SettingsNavigator.self)
    private var navigator: SettingsNavigator?

    var body: some View {
        if settings.recordOnly, let effect = Self.effect(on: tab) {
            Section {
                HStack {
                    Label("Record-only mode is on. \(effect)\(hooks)", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Show in \(SettingID.recordOnly.tab.label)") {
                        if let navigator {
                            navigator.reveal(.recordOnly, in: settings)
                        } else {
                            settings.settingsPane = SettingID.recordOnly.tab
                        }
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier(A11yID.recordOnlyHintButton)
                }
            }
        }
    }

    #if APPSTORE
        private let hooks = ""
    #else
        /// Hooks are on this pane too, but go by their events.
        private var hooks: String {
            tab == .integrations ? HookStatusText.inRecordOnlyMode(settings.hooks).map { " " + $0 }.joined() : ""
        }
    #endif

    /// Nil where a new recording goes by the settings as always.
    static func effect(on tab: SettingsTab) -> String? {
        switch tab {
        case .audio:
            "New recordings are not transcribed, so echo is removed only from imported files and, with \(EchoRemoval.microphoneAudio.label), from live captions."

        case .transcription:
            "New recordings are not transcribed. These settings apply to imported files, engine and language also to live captions."

        case .captions:
            "Live captions still run, but recordings get no transcript afterwards."

        case .speakers:
            "New recordings are not transcribed. These settings apply to imported files and meetings already waiting for names."

        case .recordings:
            "New recordings stay WAV files and are never deleted. These settings apply to meetings recorded without it."

        case .meetingNotes:
            "New recordings get no meeting notes. These settings apply to imported files."

        case .integrations:
            "New recordings get no meeting notes to export. Notes of imported files are still exported."

        case .general, .meetings, .diagnostics, .about:
            nil
        }
    }
}
