import AppKit
import Core
import SwiftUI

/// Behind a setting's row: lights up and scrolls to it when the search leads
/// there. `SettingToggle` and its siblings carry it; a row built by hand takes
/// it with `settingRow(_:)`. `SettingsCatalogTests` finds a row without one.
struct SettingRowMark: View {
    let setting: SettingID

    @Environment(SettingsNavigator.self)
    private var navigator: SettingsNavigator?
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion

    var body: some View {
        if let navigator {
            let isMarked = navigator.marked == setting
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.accentColor.opacity(isMarked ? 0.25 : 0))
                .padding(.horizontal, -6)
                .padding(.vertical, -4)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: isMarked)
                .background(ScrollsRowToCentre(
                    setting: setting, request: isMarked ? navigator.markRequest : nil, animated: !reduceMotion,
                ))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

extension View {
    func settingRow(_ setting: SettingID) -> some View {
        background(SettingRowMark(setting: setting))
    }
}

/// Where a setting's row is in the window. Scrolls to it once it has a place
/// there: in a pane just opened it is created before it is part of the page.
final class SettingRowAnchor: NSView {
    let setting: SettingID
    private var handled: Int?
    private var pending: Scroll?

    private enum Scroll {
        case animated, atOnce
    }

    init(setting: SettingID) {
        self.setting = setting
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("not built from a nib")
    }

    /// Scrolls once for each request.
    func scroll(for request: Int, animated: Bool) {
        guard handled != request else { return }
        handled = request
        pending = animated ? .animated : .atOnce
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard pending != nil, !bounds.isEmpty, enclosingScrollView != nil else { return }
        // On the next pass, not from inside the layout of the page it moves.
        DispatchQueue.main.async { [weak self] in
            guard let self, let scroll = pending else { return }
            pending = nil
            PaneScrolling.centre(self, animated: scroll == .animated)
        }
    }
}

private struct ScrollsRowToCentre: NSViewRepresentable {
    let setting: SettingID
    let request: Int?
    let animated: Bool

    func makeNSView(context _: Context) -> SettingRowAnchor {
        SettingRowAnchor(setting: setting)
    }

    func updateNSView(_ row: SettingRowAnchor, context _: Context) {
        if let request { row.scroll(for: request, animated: animated) }
    }
}
