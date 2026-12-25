import Core
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector

extension InspectableView {
    /// The Settings section drawn for `section`, to look for a control inside it.
    func find(section: SettingsSection) throws -> InspectableView<ViewType.Section> {
        try find(SettingsSectionHeader.self) { try $0.actualView().section == section }
            .find(ViewType.Section.self, relation: .parent)
    }
}
