import Core
import Pipeline
import SwiftUI

/// Settings → Recordings: how recordings are stored and when they are deleted.
///
/// In record-only mode the meetings recorded without it are still swept, and
/// what is recorded with it is never registered, so the settings cannot reach it.
struct RecordingsSettingsView: View {
    @Bindable var settings: AppSettings

    /// What the launch probe found; the FLAC toggle is disabled, with the
    /// reason, when this Mac cannot write FLAC.
    var keptRecordingCodec: KeptRecordingCodecStatus = .unknown
    /// The "Compress Existing Recordings" rows; nil leaves them out, which is
    /// what tests of other rows get.
    var compressExisting: CompressExistingRecordingsState?

    /// The pipeline's export; nil hides "Export Combined Recording".
    var combinedRecordingExport: CombinedRecordingExport?
    var combinedRecordingExportPanels: any CombinedRecordingExportPanels = SystemCombinedRecordingExportPanels()

    var body: some View {
        Form {
            RecordOnlyHint(settings: settings, tab: .recordings)

            // Storage first: retention deletes what storage keeps.
            recordingStorageSection
            recordingRetentionSection
            if let compressExisting {
                Section(.olderRecordings) {
                    // In view while it runs, with its progress and Cancel.
                    SettingsFoldRows(fold: .olderRecordings, settings: settings, needsAttention: compressExisting.isBusy) {
                        CompressExistingRecordingsRows(state: compressExisting)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var recordingStorageSection: some View {
        let unavailable = OutputSettingsLogic.flacUnavailableReason(keptRecordingCodec)
        return Section(.recordingStorage) {
            HelpfulToggle(.compressKeptRecordings, help: SettingsHelp.compressKeptRecordings, isOn: $settings.compressKeptRecordings)
                // Still switchable off when it was on before FLAC went away.
                .rowDisabled(unavailable != nil && !settings.compressKeptRecordings)

            if let reason = unavailable {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(A11yID.compressKeptRecordingsUnavailable)
            }

            caption("Smaller files with exactly the same audio, for meetings processed from now on.")

            keepCombinedRecordingRow
            exportCombinedRecordingRow
        }
    }

    private var recordingRetentionSection: some View {
        Section(.recordingRetention) {
            HelpfulToggle(.recordingRetention, help: SettingsHelp.recordingRetention, isOn: $settings.recordingRetentionEnabled)

            HStack {
                Text(.recordingRetentionDays)
                Spacer()
                Text(OutputSettingsLogic.retentionDaysLabel(settings.recordingRetentionDays))
                    .foregroundStyle(.secondary)
                Stepper("", value: $settings.recordingRetentionDays, in: 0 ... 3650)
                    .labelsHidden()
                    .accessibilityIdentifier(A11yID.recordingRetentionDaysStepper)
            }
            .settingRow(.recordingRetentionDays)
            .rowDisabled(!settings.recordingRetentionEnabled)

            // In view rather than in the help: it is what deletes recordings.
            caption("Switching this on, or shortening the period, deletes the recordings already past it.")

            RecordingStorageLimitRows(settings: settings)
        }
    }

    func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
