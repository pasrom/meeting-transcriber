import Core
import SwiftUI

/// Settings → Captions → Caption Overlay: the bar's colours, typeface, backing
/// opacity and labels, with a sample bar showing them. Disabled with the overlay
/// toggle, like the size picker.
struct CaptionStyleSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Group {
            SettingPicker(.captionColors, selection: $settings.liveCaptionsTheme) {
                ForEach(LiveCaptionsTheme.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            SettingPicker(.captionFont, selection: $settings.liveCaptionsFontDesign) {
                ForEach(LiveCaptionsFontDesign.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Slider(value: $settings.liveCaptionsBackgroundOpacity, in: LiveCaptionsStyle.backgroundOpacityRange) {
                Text(.captionOpacity)
            }
            .accessibilityIdentifier(A11yID.liveCaptionsOpacitySlider)
            SettingToggle(.captionSpeakerNames, isOn: $settings.liveCaptionsShowsSpeakerNames)
            SettingToggle(.captionEngine, isOn: $settings.liveCaptionsShowsEngine)
                .help("The model name shown above the captions, such as Parakeet EOU · EN.")
        }
        .rowDisabled(!settings.liveCaptionsOverlayEnabled)
        // A hidden bar has nothing to preview.
        if settings.liveCaptionsOverlayEnabled {
            CaptionStylePreview(size: settings.liveCaptionsSize, style: settings.liveCaptionsStyle)
        }
    }
}
