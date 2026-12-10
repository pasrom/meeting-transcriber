import SwiftUI

/// Colour preset of the caption bar (Settings → Captions → Colors). Raw values
/// are the `UserDefaults` wire format (`AppSettings.liveCaptionsTheme`).
package enum LiveCaptionsTheme: String, CaseIterable {
    case whiteOnDark
    case yellowOnDark
    case darkOnLight

    package var label: String {
        switch self {
        case .whiteOnDark: "White on dark"
        case .yellowOnDark: "Yellow on dark"
        case .darkOnLight: "Dark on light"
        }
    }

    package var text: Color {
        switch self {
        case .whiteOnDark: .white
        case .yellowOnDark: Color(red: 1, green: 0.86, blue: 0.2)
        case .darkOnLight: .black
        }
    }

    /// Speaker names, the language-detection note and (fainter) the engine label.
    package var secondary: Color {
        self == .darkOnLight ? .black.opacity(0.75) : .white.opacity(0.85)
    }

    /// Black needs 0.55 to reach 4.5:1 over the white backing (0.45 measured 3.35:1); white keeps its shipped 0.45.
    package var faint: Color {
        self == .darkOnLight ? .black.opacity(0.55) : .white.opacity(0.45)
    }

    package var backing: Color {
        self == .darkOnLight ? .white : .black
    }

    /// Pins the blur material under the backing to the one its text needs: a dark-mode material
    /// swallows dark text, and a light-mode one left yellow at 2.3:1 at 0.45. White
    /// on dark keeps the system appearance, as the bar did before themes existed.
    package var pinnedColorScheme: ColorScheme? {
        switch self {
        case .whiteOnDark: nil
        case .yellowOnDark: .dark
        case .darkOnLight: .light
        }
    }
}

/// Typeface of the caption bar. Raw values are the `UserDefaults` wire format
/// (`AppSettings.liveCaptionsFontDesign`).
package enum LiveCaptionsFontDesign: String, CaseIterable {
    case rounded
    case standard
    case serif
    case monospaced

    package var label: String {
        switch self {
        case .rounded: "Rounded"
        case .standard: "Default"
        case .serif: "Serif"
        case .monospaced: "Monospaced"
        }
    }

    package var design: Font.Design {
        switch self {
        case .rounded: .rounded
        case .standard: .default
        case .serif: .serif
        case .monospaced: .monospaced
        }
    }
}

/// Everything about the bar's look except its size, which also sizes the panel
/// and so travels separately through `LiveCaptionsWindowController`.
package struct LiveCaptionsStyle: Equatable {
    package var theme: LiveCaptionsTheme
    package var fontDesign: LiveCaptionsFontDesign
    package var backgroundOpacity: Double
    package var showsSpeakerNames: Bool
    package var showsEngine: Bool

    package static let defaultBackgroundOpacity = 0.55
    package static let backgroundOpacityRange: ClosedRange<Double> = 0 ... 1

    package init(
        theme: LiveCaptionsTheme = .whiteOnDark,
        fontDesign: LiveCaptionsFontDesign = .rounded,
        backgroundOpacity: Double = Self.defaultBackgroundOpacity,
        showsSpeakerNames: Bool = true,
        showsEngine: Bool = true,
    ) {
        self.theme = theme
        self.fontDesign = fontDesign
        self.backgroundOpacity = backgroundOpacity
        self.showsSpeakerNames = showsSpeakerNames
        self.showsEngine = showsEngine
    }

    /// A NaN (only a hand-edited plist holds one) would survive `min`/`max` and draw no backing.
    package static func clampedOpacity(_ value: Double) -> Double {
        guard !value.isNaN else { return defaultBackgroundOpacity }
        return min(max(value, backgroundOpacityRange.lowerBound), backgroundOpacityRange.upperBound)
    }
}
