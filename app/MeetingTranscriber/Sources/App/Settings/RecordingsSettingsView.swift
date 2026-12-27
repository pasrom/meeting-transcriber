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

    /// See `SettingsView.recordingsDeleted`. Not handed in, it is unknown, and
    /// the pane asks all the same.
    var recordingsDeleted: RecordingRetentionPeriodDraft.Count = { _ in nil }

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
            RecordingRetentionRows(settings: settings, recordingsDeleted: recordingsDeleted)
            RecordingStorageLimitRows(settings: settings)
            if deletionIsPaused {
                Text(
                    "The chosen output folder cannot be reached, so old recordings are not deleted right now, "
                        + "not even in the default folder that new ones go to. "
                        + "If the chosen folder is gone for good, choose another one in \(SettingsSection.outputFolder.location).",
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(A11yID.recordingRetentionPausedNote)
            }
        }
    }

    /// Either rule is on, and the default folder only stands in for the chosen one.
    private var deletionIsPaused: Bool {
        guard settings.recordingRetentionEnabled || settings.recordingStorageLimitEnabled,
              case .fallback = settings.outputDirectoryResolution else { return false }
        return true
    }

    func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
