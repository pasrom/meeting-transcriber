import Core
import SwiftUI

/// The "Keep combined recording" row of Recording Storage.
extension RecordingsSettingsView {
    @ViewBuilder
    var keepCombinedRecordingRow: some View { // swiftlint:disable:this attributes
        HelpfulToggle(.keepCombinedRecording, help: SettingsHelp.keepCombinedRecording, isOn: $settings.keepCombinedRecording)

        caption(
            "One file to play, next to the separate app and microphone tracks. "
                + "When off, it is deleted after processing; Export Combined Recording can rebuild it.",
        )
    }
}
