import SwiftUI

/// Colour preset of the caption bar (Settings → Captions → Colors). Raw values
/// are the `UserDefaults` wire format (`AppSettings.liveCaptionsTheme`).
enum LiveCaptionsTheme: String, CaseIterable {
    case whiteOnDark
    case yellowOnDark
    case darkOnLight

    var label: String {
        switch self {
        case .whiteOnDark: "White on dark"
        case .yellowOnDark: "Yellow on dark"
        case .darkOnLight: "Dark on light"
        }
    }

    var text: Color {
        switch self {
        case .whiteOnDark: .white
        case .yellowOnDark: Color(red: 1, green: 0.86, blue: 0.2)
        case .darkOnLight: .black
        }
    }

    /// Speaker names, the language-detection note and (fainter) the engine label.
    var secondary: Color {
        self == .darkOnLight ? .black.opacity(0.75) : .white.opacity(0.85)
    }

    /// Black needs 0.55 to reach 4.5:1 over the white backing (0.45 measured 3.35:1); white keeps its shipped 0.45.
    var faint: Color {
        self == .darkOnLight ? .black.opacity(0.55) : .white.opacity(0.45)
    }

    var backing: Color {
        self == .darkOnLight ? .white : .black
    }

    /// Pins the blur material under the backing to the one its text needs: a dark-mode material
    /// swallows dark text, and a light-mode one left yellow at 2.3:1 at the opacity floor. White
    /// on dark keeps the system appearance, as the bar did before themes existed.
    var pinnedColorScheme: ColorScheme? {
        switch self {
        case .whiteOnDark: nil
        case .yellowOnDark: .dark
        case .darkOnLight: .light
        }
    }
}

/// Typeface of the caption bar. Raw values are the `UserDefaults` wire format
/// (`AppSettings.liveCaptionsFontDesign`).
enum LiveCaptionsFontDesign: String, CaseIterable {
    case rounded
    case standard
    case serif
    case monospaced

    var label: String {
        switch self {
        case .rounded: "Rounded"
        case .standard: "Default"
        case .serif: "Serif"
        case .monospaced: "Monospaced"
        }
    }

    var design: Font.Design {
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
struct LiveCaptionsStyle: Equatable {
    var theme: LiveCaptionsTheme = .whiteOnDark
    var fontDesign: LiveCaptionsFontDesign = .rounded
    var backgroundOpacity: Double = Self.defaultBackgroundOpacity
    var showsSpeakerNames = true
    var showsEngine = true

    static let defaultBackgroundOpacity = 0.55
    /// The floor only binds White on dark in light mode, the one theme on a light material: there
    /// white text measures 3.1:1 at 0.45 (the WCAG large-text minimum is 3:1) and 2.7:1 at 0.4.
    /// The 16 pt small preset is not large text and wants 4.5:1, which even the shipped 0.55
    /// (4.2:1) misses. Every other theme and mode is above 14:1 at any allowed opacity.
    /// Measured rendered over a blank backdrop.
    static let backgroundOpacityRange: ClosedRange<Double> = 0.45 ... 1

    /// A NaN (only a hand-edited plist holds one) would survive `min`/`max` and draw no backing.
    static func clampedOpacity(_ value: Double) -> Double {
        guard !value.isNaN else { return defaultBackgroundOpacity }
        return min(max(value, backgroundOpacityRange.lowerBound), backgroundOpacityRange.upperBound)
    }
}
