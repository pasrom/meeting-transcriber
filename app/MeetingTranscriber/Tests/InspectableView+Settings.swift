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

    /// The help text beside a setting's switch (`HelpfulToggle`).
    func helpText(of setting: SettingID) throws -> String {
        try find(HelpfulToggle.self) { try $0.actualView().setting == setting }.actualView().help
    }

    /// The hover help of a setting's row. It sits on the row (`SettingToggle`,
    /// `SettingPicker`), and the identifier on the control inside. Only a view
    /// that holds no other identified view counts as the row, so the help of a
    /// group around it is not taken for its own.
    func tooltip(of setting: SettingID) throws -> String {
        try find(viewWithAccessibilityIdentifier: setting.id)
            .find(relation: .parent) { around in
                try around.help().string().isEmpty == false
                    && around.findAll { (try? $0.accessibilityIdentifier()) != nil }.count == 1
            }
            .help().string()
    }
}
