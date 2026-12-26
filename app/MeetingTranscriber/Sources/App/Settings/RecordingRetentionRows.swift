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
            set: { draft.switchDeletion(on: $0, in: settings) },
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
}

/// What is being typed as the retention period, kept out of `AppSettings` until
/// the field commits: the first digit of 90 is a period too, and a pause after it
/// would delete by it. An object for the reason given on `WhisperKitCustomModelDrafts`.
@MainActor
@Observable
final class RecordingRetentionPeriodDraft {
    nonisolated static let allowedDays = 0 ... 3650

    var text: String {
        didSet { if text != oldValue { refusal = nil } }
    }

    /// Why the last thing typed was not taken, until the next edit.
    private(set) var refusal: Refusal?

    enum Refusal {
        case noPeriod, notSwitchedOn

        func text(days: Int) -> String {
            let needed = "Enter a whole number of days from \(allowedDays.lowerBound) to \(allowedDays.upperBound)"
            return switch self {
            case .noPeriod: "Not changed. \(needed)."
            case .notSwitchedOn: "Not switched on. \(needed), or switch it on again to use \(days)."
            }
        }
    }

    init(settings: AppSettings) {
        text = String(settings.recordingRetentionDays)
    }

    /// Anything but a period puts the one that holds back into the field. "-30"
    /// too: the setting would take it for 0, which deletes everything.
    func commit(to settings: AppSettings) {
        // A note about the last attempt stays until something new is typed.
        guard text != String(settings.recordingRetentionDays) else { return }
        if let typed {
            take(typed, settings)
        } else {
            putBack(settings, .noPeriod)
        }
    }

    /// The period in view has to be the one that deletes, so what was typed is
    /// taken first. When it was no period, the old one is back in the field and
    /// nobody asked to delete by that, so the switch stays off once. That holds
    /// too when the click took the focus first and the field was put back by that.
    func switchDeletion(on isOn: Bool, in settings: AppSettings) {
        if isOn {
            guard refusal != .noPeriod, let typed else {
                putBack(settings, .notSwitchedOn)
                return
            }
            take(typed, settings)
        }
        settings.recordingRetentionEnabled = isOn
    }

    private var typed: Int? {
        Int(text.trimmingCharacters(in: .whitespaces)).flatMap { Self.allowedDays.contains($0) ? $0 : nil }
    }

    private func take(_ days: Int, _ settings: AppSettings) {
        if days != settings.recordingRetentionDays { settings.recordingRetentionDays = days }
        text = String(days)
        refusal = nil
    }

    private func putBack(_ settings: AppSettings, _ reason: Refusal) {
        text = String(settings.recordingRetentionDays)
        refusal = reason
    }
}
