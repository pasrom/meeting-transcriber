import Core
import SwiftUI

/// Settings → Captions → Caption overlay: the bar's colours, typeface, backing
/// opacity and labels, with a sample bar showing them. Disabled with the overlay
/// toggle, like the size picker.
struct CaptionStyleSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Group {
            Picker("Colors", selection: $settings.liveCaptionsTheme) {
                ForEach(LiveCaptionsTheme.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .accessibilityIdentifier(A11yID.liveCaptionsThemePicker)
            Picker("Font", selection: $settings.liveCaptionsFontDesign) {
                ForEach(LiveCaptionsFontDesign.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .accessibilityIdentifier(A11yID.liveCaptionsFontPicker)
            Slider(value: $settings.liveCaptionsBackgroundOpacity, in: LiveCaptionsStyle.backgroundOpacityRange) {
                Text("Background opacity")
            }
            .accessibilityIdentifier(A11yID.liveCaptionsOpacitySlider)
            Toggle("Show speaker names", isOn: $settings.liveCaptionsShowsSpeakerNames)
                .accessibilityIdentifier(A11yID.liveCaptionsSpeakerNamesToggle)
            Toggle("Show caption engine", isOn: $settings.liveCaptionsShowsEngine)
                .help("The model name shown above the captions, such as Parakeet EOU · EN.")
                .accessibilityIdentifier(A11yID.liveCaptionsEngineToggle)
        }
        .disabled(!settings.liveCaptionsOverlayEnabled)
        // A hidden bar has nothing to preview.
        if settings.liveCaptionsOverlayEnabled {
            CaptionStylePreview(size: settings.liveCaptionsSize, style: settings.liveCaptionsStyle)
        }
    }
}
