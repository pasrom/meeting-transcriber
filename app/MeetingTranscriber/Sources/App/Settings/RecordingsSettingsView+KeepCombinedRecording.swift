import Core
import SwiftUI

/// The "Keep combined recording" row of Recording Storage.
extension RecordingsSettingsView {
    @ViewBuilder
    var keepCombinedRecordingRow: some View { // swiftlint:disable:this attributes
        SettingToggle(.keepCombinedRecording, isOn: $settings.keepCombinedRecording)

        Text(
            "When off, a processed recording with two tracks loses its combined file (_mix) once its app and "
                + "microphone tracks and its _recording.json are checked to rebuild it exactly. Those three files "
                + "stay, and importing the two tracks again still works, but there is no single file to play until "
                + "Export Combined Recording rebuilds one. Keep "
                + "the _recording.json: it holds the offset between the tracks. Recordings with one track, "
                + "recordings processed while this was on, imported files and record-only recordings keep every file.",
        )
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
