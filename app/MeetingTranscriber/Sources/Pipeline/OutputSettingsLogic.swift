import Foundation

/// Pure derivations used by the panes of what the app writes. Extracted so the wrapping
/// logic can be unit-tested without instantiating a SwiftUI host.
package enum OutputSettingsLogic {
    /// Abbreviate `url` for display by replacing the home-directory prefix
    /// with `~` so paths inside the user's home stay compact. Falls back to
    /// the full path when `url` is outside `home`. Matches at the path-
    /// component boundary so `home="/Users/alice"` doesn't abbreviate
    /// `/Users/alicebob/...` to `~bob/...`.
    package static func displayPath(for url: URL, home: URL) -> String {
        let path = url.path
        let homePath = home.path
        if path == homePath { return "~" }
        let prefixed = homePath.hasSuffix("/") ? homePath : homePath + "/"
        guard path.hasPrefix(prefixed) else { return path }
        return "~/" + path.dropFirst(prefixed.count)
    }

    /// Merge the currently-selected value into a picker list so the user's
    /// choice survives even when the list doesn't contain it: a model that
    /// `/models` doesn't echo back (custom Ollama tags, in-flight rename,
    /// offline cache), or a protocol language stored by an older build or set
    /// outside the app. Returns `available` unchanged when `selected` is empty
    /// or already present.
    package static func mergePickerOptions(available: [String], selected: String) -> [String] {
        guard !selected.isEmpty, !available.contains(selected) else { return available }
        return [selected] + available
    }

    /// Why the FLAC toggle is disabled, or nil while it may be used. Only a
    /// probe that found no FLAC disables it; one still running does not.
    package static func flacUnavailableReason(_ status: KeptRecordingCodecStatus) -> String? {
        status.unavailableReason.map { "FLAC cannot be written on this Mac (\($0)), so recordings stay WAV." }
    }

    /// The retention period as the Settings row shows it. Zero is spelled out,
    /// since "0 days" alone reads like "never".
    package static func retentionDaysLabel(_ days: Int) -> String {
        switch days {
        case ...0: "0 days (right away)"
        case 1: "1 day"
        default: "\(days) days"
        }
    }
}
