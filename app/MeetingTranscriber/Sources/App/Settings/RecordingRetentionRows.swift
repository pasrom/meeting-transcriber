import AppKit
import Core
import Pipeline
import SwiftUI

/// "Delete old recordings" and its period in Settings → Recordings → Recording
/// Retention.
///
/// A second after a change, every recording past the period is deleted for
/// good. So the period can be set while the switch is off, and typed, and a
/// change that deletes recordings asks first (`RecordingRetentionPeriodDraft`).
struct RecordingRetentionRows: View {
    @Bindable var settings: AppSettings
    @State private var draft: RecordingRetentionPeriodDraft

    init(
        settings: AppSettings, draft: RecordingRetentionPeriodDraft? = nil,
        recordingsDeleted: @escaping RecordingRetentionPeriodDraft.Count = { _ in nil },
    ) {
        self.settings = settings
        _draft = State(initialValue: draft ?? RecordingRetentionPeriodDraft(settings: settings, countDeleted: recordingsDeleted))
    }

    var body: some View {
        HelpfulToggle(.recordingRetention, help: SettingsHelp.recordingRetention, isOn: Binding(
            get: { settings.recordingRetentionEnabled },
            set: { draft.switchDeletion(on: $0, in: settings) },
        ))
        .background(RecordingRetentionQuestionAlert(question: draft.question) { question, deletes in
            if deletes { draft.confirm(question, in: settings) } else { draft.cancel(settings) }
        })

        HStack {
            Text(.recordingRetentionDays)
            Spacer()
            DraftTextField(
                "", value: String(settings.recordingRetentionDays), draft: $draft.text,
                leave: { _ in draft.leave(to: settings) },
                commit: { _ in draft.submit(to: settings) },
            )
            .frame(width: 60)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel(.recordingRetentionDays)
            .accessibilityIdentifier(A11yID.recordingRetentionDaysField)
            Stepper("", value: steppedDays, in: RecordingRetentionPeriodDraft.allowedDays)
                .labelsHidden()
                .accessibilityLabel(.recordingRetentionDays)
                .accessibilityIdentifier(A11yID.recordingRetentionDaysStepper)
            Text(OutputSettingsLogic.retentionDaysUnit(draft.days(settings)))
                .foregroundStyle(.secondary)
        }
        .settingRow(.recordingRetentionDays)
        // Neither takes the focus from the field: closing only hides the window,
        // and it stays the window's first responder while another window or app
        // has the keyboard.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if notification.isFromSettingsWindow { draft.windowClosed(settings) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if notification.isFromSettingsWindow { draft.leave(to: settings) }
        }

        if let refusal = draft.refusal {
            Label(refusal.text(days: settings.recordingRetentionDays), systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .accessibilityIdentifier(A11yID.recordingRetentionRefusal)
        }

        // In view rather than in the help: it is what deletes recordings.
        Text("Switching this on, or shortening the period, deletes the recordings already past it.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var steppedDays: Binding<Int> {
        Binding(get: { draft.days(settings) }, set: { draft.step(to: $0, in: settings) })
    }
}
