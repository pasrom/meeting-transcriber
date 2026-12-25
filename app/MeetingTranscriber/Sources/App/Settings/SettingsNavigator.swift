import Core
import Observation
import SwiftUI

/// Where the Settings window stands besides the pane: which groups of rare
/// settings are open, and which setting it was just led to. Held by the app, so
/// it outlives the window, and for the session only: a restart opens every
/// group closed, as the panes are meant to be read.
///
/// A pane drawn without one shows every group open, which is what a view test
/// of a single pane gets.
@Observable
@MainActor
final class SettingsNavigator {
    private var openFolds: Set<SettingsFold> = []
    /// Set when the user opens a group, until its rows have scrolled into view.
    private(set) var foldToScrollTo: SettingsFold?

    /// The setting to light up, for a moment after `reveal`.
    private(set) var marked: SettingID?
    /// Counts the calls of `reveal`, so that asking for the same setting twice
    /// scrolls to it twice.
    private(set) var markRequest = 0
    @ObservationIgnored private var unmark: Task<Void, Never>?
    private let markDuration: Duration
    private let announce: (String) -> Void

    /// `announce` speaks through VoiceOver.
    init(
        markDuration: Duration = .seconds(2),
        announce: @escaping (String) -> Void = { AccessibilityNotification.Announcement($0).post() },
    ) {
        self.markDuration = markDuration
        self.announce = announce
    }

    /// Shows a setting: its pane, its group opened, its row in view and marked.
    func reveal(_ setting: SettingID, in settings: AppSettings) {
        settings.settingsPane = setting.tab
        if let fold = setting.entry.fold { open(fold) }
        marked = setting
        markRequest += 1
        announce("\(setting.name), \(setting.entry.section.location)")
        unmark?.cancel()
        unmark = Task { [weak self, markDuration] in
            try? await Task.sleep(for: markDuration)
            if !Task.isCancelled { self?.marked = nil }
        }
    }

    func isOpen(_ fold: SettingsFold) -> Bool {
        openFolds.contains(fold)
    }

    /// Opens a group for its own sake, not for somebody who wants to read on
    /// below it, so nothing scrolls.
    func open(_ fold: SettingsFold) {
        openFolds.insert(fold)
    }

    func toggle(_ fold: SettingsFold) {
        if openFolds.remove(fold) == nil {
            openFolds.insert(fold)
            foldToScrollTo = fold
        } else {
            foldToScrollTo = nil
        }
    }

    func foldScrolled() {
        foldToScrollTo = nil
    }
}
