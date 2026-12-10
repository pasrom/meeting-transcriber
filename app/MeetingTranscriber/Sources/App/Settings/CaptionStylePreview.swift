import Core
import SwiftUI

/// Settings → Captions: a sample caption bar in the chosen size and style, so
/// a change shows without running captions. Drawn over a light-to-dark backdrop
/// because the backing opacity only shows against what lies behind the bar.
struct CaptionStylePreview: View {
    let size: LiveCaptionsSize
    let style: LiveCaptionsStyle

    static let sampleRows = [
        LiveCaptionsOverlay.Row(channel: .app, speaker: "Speaker A", text: "Shall we go through the launch checklist?"),
        LiveCaptionsOverlay.Row(channel: .mic, speaker: "Me", text: "Yes, the docs are ready."),
    ]
    static let sampleEngine = "Parakeet EOU · EN"

    var body: some View {
        LiveCaptionsBar(rows: Self.sampleRows, backend: Self.sampleEngine, size: size, style: style)
            .padding(16)
            .frame(maxWidth: .infinity)
            .background(
                LinearGradient(colors: [.white, .gray, .black], startPoint: .leading, endPoint: .trailing),
                in: RoundedRectangle(cornerRadius: 8),
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Caption preview")
    }
}
