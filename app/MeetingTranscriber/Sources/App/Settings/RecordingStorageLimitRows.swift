import Core
import SwiftUI

/// The storage-limit rows of Settings → Recordings → Recording Retention.
struct RecordingStorageLimitRows: View {
    @Bindable var settings: AppSettings

    var body: some View {
        HelpfulToggle(.recordingStorageLimit, help: SettingsHelp.recordingStorageLimit, isOn: $settings.recordingStorageLimitEnabled)

        HStack {
            Text(.recordingStorageLimitSize)
            Spacer()
            Text("\(settings.recordingStorageLimitGB) GB")
                .foregroundStyle(.secondary)
            Stepper("", value: $settings.recordingStorageLimitGB, in: 1 ... 10000)
                .labelsHidden()
                .accessibilityLabel(.recordingStorageLimitSize)
                .accessibilityIdentifier(A11yID.recordingStorageLimitStepper)
        }
        .settingRow(.recordingStorageLimitSize)
        .rowDisabled(!settings.recordingStorageLimitEnabled)

        if settings.recordingStorageLimitEnabled, let status = settings.recordingStorageStatus {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Self.statusLines(status, now: Date()), id: \.self) { Text($0) }
            }
            .font(.caption)
            .accessibilityIdentifier(A11yID.recordingStorageStatus)
        }

        // In view rather than in the help: it is what deletes recordings.
        Text("Over the limit, you get a notification. 24 hours later, the oldest recordings are deleted until they fit.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    /// The usage line, and the pending deletion while a warning is stored.
    static func statusLines(_ status: RecordingStorageStatus, now: Date) -> [String] {
        let size = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .decimal) }
        var usage = "Recordings use \(size(status.totalBytes))"
        if status.keptBytes > 0 { usage += ", \(size(status.keptBytes)) of it cannot be deleted yet" }
        guard let warning = status.warning else { return [usage + "."] }
        let date = { (instant: Date) in instant.formatted(date: .abbreviated, time: .shortened) }
        let deletion = now >= warning.deletesFrom
            ? "are being deleted, oldest first, until they fit."
            : "are deleted from \(date(warning.deletesFrom)), oldest first, until they fit."
        return [
            usage + ".",
            "Over the limit since \(date(warning.since)). Recordings fully processed by then " + deletion,
        ]
    }
}
