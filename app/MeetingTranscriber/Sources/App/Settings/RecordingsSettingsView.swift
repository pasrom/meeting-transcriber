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
                    CompressExistingRecordingsRows(state: compressExisting)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var recordingStorageSection: some View {
        let unavailable = OutputSettingsLogic.flacUnavailableReason(keptRecordingCodec)
        return Section(.recordingStorage) {
            SettingToggle(.compressKeptRecordings, isOn: $settings.compressKeptRecordings)
                // Still switchable off when it was on before FLAC went away.
                .rowDisabled(unavailable != nil && !settings.compressKeptRecordings)

            if let reason = unavailable {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(A11yID.compressKeptRecordingsUnavailable)
            }

            Text(
                "After a meeting is processed, its recording in the output folder's recordings folder is converted "
                    + "to FLAC: _mix.flac, _app.flac and _mic.flac instead of the .wav files, smaller and with "
                    + "exactly the same audio. Each file is checked against its WAV before the "
                    + "WAV is removed. Recordings made before this was switched on, imported files and "
                    + "record-only recordings stay as they are. Older versions of the app do not pair FLAC "
                    + "tracks when they are imported again.",
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            keepCombinedRecordingRow
            exportCombinedRecordingRow
        }
    }

    private var recordingRetentionSection: some View {
        Section(.recordingRetention) {
            SettingToggle(.recordingRetention, isOn: $settings.recordingRetentionEnabled)

            HStack {
                Text(.recordingRetentionDays)
                Spacer()
                Text(OutputSettingsLogic.retentionDaysLabel(settings.recordingRetentionDays))
                    .foregroundStyle(.secondary)
                Stepper("", value: $settings.recordingRetentionDays, in: 0 ... 3650)
                    .labelsHidden()
                    .accessibilityIdentifier(A11yID.recordingRetentionDaysStepper)
            }
            .rowDisabled(!settings.recordingRetentionEnabled)

            Text(
                "Counted from the recording date. A recording is deleted only after its meeting notes were saved, "
                    + "or its transcript when no LLM provider is set. A recording waiting for speaker names is kept "
                    + "until they are given or skipped, or the naming wait set under \(SettingID.staleNamingTimeout.tab.label) runs out. "
                    + "Only audio this app recorded and moved into "
                    + "the output folder is affected: imported files, record-only recordings and recordings "
                    + "processed by earlier versions are never deleted. Switching this on, or shortening the "
                    + "period, deletes the recordings already past it.",
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            RecordingStorageLimitRows(settings: settings)
        }
    }
}
