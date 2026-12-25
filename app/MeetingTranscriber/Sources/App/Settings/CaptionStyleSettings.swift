import Core
import SwiftUI

/// Settings → Captions → Caption Overlay: the bar's size, colours, typeface,
/// backing opacity and labels, with a sample bar showing them. Disabled with
/// the overlay toggle: a hidden bar has no looks.
struct CaptionStyleSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        SettingsFoldRows(fold: .captionStyle, settings: settings) {
            // First, so that it is in view while the rows below change it. A
            // hidden bar has nothing to preview.
            if settings.liveCaptionsOverlayEnabled {
                CaptionStylePreview(size: settings.liveCaptionsSize, style: settings.liveCaptionsStyle)
            }
            Group { rows }
                .rowDisabled(!settings.liveCaptionsOverlayEnabled)
        }
    }

    @ViewBuilder private var rows: some View {
        // Segmented, since three named presets read better side by side than in a menu.
        SettingPicker(.captionSize, selection: $settings.liveCaptionsSize) {
            ForEach(LiveCaptionsSize.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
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
        .settingRow(.captionOpacity)
        SettingToggle(.captionSpeakerNames, isOn: $settings.liveCaptionsShowsSpeakerNames)
        SettingToggle(.captionEngine, isOn: $settings.liveCaptionsShowsEngine)
            .help("The model name shown above the captions, such as Parakeet EOU · EN.")
    }
}
