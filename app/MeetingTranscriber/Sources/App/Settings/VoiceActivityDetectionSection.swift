import Core
import SwiftUI

/// In Settings → Transcription: it decides what the engine gets to hear, not
/// what is recorded.
struct VoiceActivityDetectionSection: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Section(.voiceActivityDetection) {
            HelpfulToggle(
                .voiceActivityDetection,
                help: SettingsHelp.vad,
                isOn: $settings.vadEnabled,
            )

            if settings.vadEnabled {
                SettingsFoldRows(fold: .speechThreshold, settings: settings) {
                    HStack {
                        Text(.voiceActivityThreshold)
                        Slider(value: $settings.vadThreshold, in: 0.3 ... 0.9, step: 0.05)
                            .accessibilityIdentifier(A11yID.vadThresholdSlider)
                        Text(String(format: "%.2f", settings.vadThreshold))
                            .monospacedDigit()
                            .frame(width: 35)
                    }
                    .settingRow(.voiceActivityThreshold)
                }
            }
        }
    }
}
