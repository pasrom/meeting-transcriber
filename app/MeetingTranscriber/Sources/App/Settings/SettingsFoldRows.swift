import Core
import SwiftUI

/// A group of rare settings in a section: a row that opens it, and its rows
/// while it is open. Closed, the row says which of them were changed.
///
/// Plain rows rather than a `DisclosureGroup`, whose nested rows lose the
/// form's row padding and separators.
struct SettingsFoldRows<Rows: View>: View {
    let fold: SettingsFold
    let settings: AppSettings
    /// Something in the group is wrong or running. It is shown then, and stays
    /// open afterwards, so it does not close under the cursor of whoever fixed it.
    var needsAttention = false
    /// Built only while open: the statistics read their log for it.
    @ViewBuilder let rows: () -> Rows

    @Environment(SettingsNavigator.self)
    private var navigator: SettingsNavigator?
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
    @State private var hovering = false

    private var isOpen: Bool {
        needsAttention || navigator?.isOpen(fold) != false
    }

    var body: some View {
        header
        if isOpen {
            Group { rows() }
                .padding(.leading, 18)
        }
    }

    /// The whole row toggles, and highlights under the pointer so it reads as clickable.
    private var header: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .accessibilityHidden(true)
                Text(fold.title)
                Spacer()
                if !isOpen, let summary = settings.foldSummary(fold) {
                    Text(summary)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                }
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(hovering ? Color.primary.opacity(0.08) : .clear),
            )
            .padding(.horizontal, -6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        .accessibilityIdentifier(A11yID.settingsFold(fold))
        .background(scrolling)
        .onChange(of: needsAttention, initial: true) { _, needsAttention in
            if needsAttention { navigator?.open(fold) }
        }
    }

    private var scrolling: some View {
        ScrollsOpenedRowsIntoView(pending: navigator?.foldToScrollTo == fold, animated: !reduceMotion) {
            navigator?.foldScrolled()
        }
    }

    private func toggle() {
        // Nothing to close while something in it needs to be seen.
        guard let navigator, !needsAttention else { return }
        // Rows appear at once, so the page has its final height before it
        // scrolls; only closing animates.
        if isOpen, !reduceMotion {
            withAnimation(.easeInOut(duration: 0.15)) { navigator.toggle(fold) }
        } else {
            navigator.toggle(fold)
        }
    }
}
