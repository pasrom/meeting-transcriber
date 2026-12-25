import Core
import SwiftUI

/// A section's title, with a "?" badge when it has a help text.
///
/// Never put an accessibility identifier on the `Section` itself: SwiftUI
/// reports it on every control inside, in place of the control's own (measured
/// on macOS 27.2 through the Accessibility API). Tests find a section by its
/// `SettingsSection`.
struct SettingsSectionHeader: View {
    let section: SettingsSection
    var help: String?

    var body: some View {
        if let help {
            HStack(spacing: 4) {
                Text(section.title)
                HelpBadge(text: help, systemImage: "questionmark.circle")
            }
        } else {
            Text(section.title)
        }
    }
}

extension Section where Parent == SettingsSectionHeader, Content: View, Footer == EmptyView {
    init(_ section: SettingsSection, help: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(content: content) {
            SettingsSectionHeader(section: section, help: help)
        }
    }
}
