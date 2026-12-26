import AppKit
import Core
import Pipeline
import SwiftUI

/// "Delete old recordings" and its period in Settings → Recordings → Recording
/// Retention.
///
/// A second after a change, every recording past the period is deleted for
/// good. So the period can be set while the switch is off, and typed: on the way
/// from 30 to 90 or to 7 the stepper passes every value between, and a pause at
/// one of them is a change like any other.
struct RecordingRetentionRows: View {
    @Bindable var settings: AppSettings
    @State private var draft: RecordingRetentionPeriodDraft

    init(settings: AppSettings, draft: RecordingRetentionPeriodDraft? = nil) {
        self.settings = settings
        _draft = State(initialValue: draft ?? RecordingRetentionPeriodDraft(settings: settings))
    }

    var body: some View {
        HelpfulToggle(.recordingRetention, help: SettingsHelp.recordingRetention, isOn: Binding(
            get: { settings.recordingRetentionEnabled },
            // A click on a switch leaves the focus in the field, and the period
            // in view has to be the one that deletes.
            set: { isOn in
                draft.commit(to: settings)
                settings.recordingRetentionEnabled = isOn
            },
        ))

        HStack {
            Text(.recordingRetentionDays)
            Spacer()
            DraftTextField("", value: String(settings.recordingRetentionDays), draft: $draft.text) { _ in
                draft.commit(to: settings)
            }
            .frame(width: 60)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel(.recordingRetentionDays)
            .accessibilityIdentifier(A11yID.recordingRetentionDaysField)
            Stepper("", value: $settings.recordingRetentionDays, in: RecordingRetentionPeriodDraft.allowedDays)
                .labelsHidden()
                .accessibilityLabel(.recordingRetentionDays)
                .accessibilityIdentifier(A11yID.recordingRetentionDaysStepper)
            Text(OutputSettingsLogic.retentionDaysUnit(settings.recordingRetentionDays))
                .foregroundStyle(.secondary)
        }
        .settingRow(.recordingRetentionDays)
        // Closing the window only hides it, which the field does not notice.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if notification.isFromSettingsWindow { draft.commit(to: settings) }
        }

        // In view rather than in the help: it is what deletes recordings.
        Text("Switching this on, or shortening the period, deletes the recordings already past it.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// What is being typed as the retention period, kept out of `AppSettings` until
/// the field commits: the first digit of 90 is a period too, and a pause after it
/// would delete by it. An object for the reason given on `WhisperKitCustomModelDrafts`.
@MainActor
@Observable
final class RecordingRetentionPeriodDraft {
    static let allowedDays = 0 ... 3650

    var text: String

    init(settings: AppSettings) {
        text = String(settings.recordingRetentionDays)
    }

    /// Anything but a period puts the one that holds back into the field. "-30"
    /// too: the setting would take it for 0, which deletes everything.
    func commit(to settings: AppSettings) {
        let typed = Int(text.trimmingCharacters(in: .whitespaces))
        if let typed, Self.allowedDays.contains(typed), typed != settings.recordingRetentionDays {
            settings.recordingRetentionDays = typed
        }
        text = String(settings.recordingRetentionDays)
    }
}
