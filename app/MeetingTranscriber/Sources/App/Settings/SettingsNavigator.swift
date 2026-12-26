import Core
import Observation

/// Where the Settings window stands besides the pane: which groups of rare
/// settings are open. Held by the app, so it outlives the window, and for the
/// session only: a restart opens every group closed, as the panes are meant to
/// be read.
///
/// A pane drawn without one shows every group open, which is what a view test
/// of a single pane gets.
@Observable
@MainActor
final class SettingsNavigator {
    private var openFolds: Set<SettingsFold> = []
    /// Set when the user opens a group, until its rows have scrolled into view.
    private(set) var foldToScrollTo: SettingsFold?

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
