import Core
import Observation

/// What is typed into the search field of the Settings window, and which of
/// the results the arrow keys are on. The results are the caller's, since they
/// follow the settings.
@Observable
@MainActor
final class SettingsSearchState {
    var query = "" {
        didSet { if query != oldValue { chosen = nil } }
    }

    /// Counts the presses of Command-F.
    private(set) var focusRequest = 0

    /// Counts how often the focus went back to the list of panes.
    private(set) var paneListRequest = 0

    /// Nil until an arrow key is used: Return then opens the best match.
    private var chosen: SettingID?

    var isSearching: Bool {
        query.contains { !$0.isWhitespace }
    }

    func focus() {
        focusRequest += 1
    }

    /// The window is only hidden when it closes, so nothing else would end the
    /// search: it opens again on the panes, as if new.
    func close() {
        query = ""
        paneListRequest += 1
    }

    func highlighted(in groups: [SettingsSearchGroup]) -> SettingsSearchHit? {
        let hits = groups.flatMap(\.hits)
        return hits.first { $0.setting == chosen } ?? hits.first
    }

    /// Up or down by rows, stopping at both ends.
    func moveHighlight(by rows: Int, in groups: [SettingsSearchGroup]) {
        let hits = groups.flatMap(\.hits)
        guard let current = highlighted(in: groups), let index = hits.firstIndex(of: current) else { return }
        chosen = hits[min(max(index + rows, 0), hits.count - 1)].setting
    }

    func highlight(_ hit: SettingsSearchHit) {
        chosen = hit.setting
    }
}
