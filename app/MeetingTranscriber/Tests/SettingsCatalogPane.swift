import Core
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector

/// One drawn Settings pane, or a part of one, as `SettingsCatalogTests` reads it.
@MainActor
struct SettingsCatalogPane {
    /// Something the user operates.
    struct Control: CustomStringConvertible {
        let kind: String
        let section: SettingsSection?
        /// Its own identifier, or that of a wrapper `identifier(ofTheWrapperOf:)` lists.
        let identifier: String?

        var description: String {
            "\(kind) in \(section?.title ?? "no section")"
        }
    }

    let tab: SettingsTab
    let root: InspectableView<ViewType.ClassifiedView>

    init(_ tab: SettingsTab, _ view: some View) throws {
        self.tab = tab
        root = try AnyView(view).inspect()
    }

    var controls: [Control] {
        controls(ViewType.Toggle.self) + controls(ViewType.Picker.self) + controls(ViewType.Slider.self)
            + controls(ViewType.Stepper.self) + controls(ViewType.TextField.self) + controls(ViewType.SecureField.self)
            + controls(ViewType.TextEditor.self) + controls(ViewType.Menu.self)
            // The help buttons and the record-only hint explain settings and are
            // none, and so is the row that opens a group.
            + controls(ViewType.Button.self) { button in
                (try? button.find(HelpBadge.self, relation: .parent)) == nil
                    && (try? button.find(PermissionRow.self, relation: .parent)) == nil
                    && (try? button.find(RecordOnlyHint.self, relation: .parent)) == nil
                    && (try? button.accessibilityIdentifier().hasPrefix("settings-fold-")) != true
            }
    }

    var identifiers: [String] {
        root.findAll { (try? $0.accessibilityIdentifier()) != nil }.compactMap { try? $0.accessibilityIdentifier() }
    }

    /// The controls that cannot be used.
    var disabledIdentifiers: [String] {
        root.findAll { (try? $0.accessibilityIdentifier()) != nil && $0.isDisabled() }.compactMap { try? $0.accessibilityIdentifier() }
    }

    /// The texts each section shows.
    var texts: [SettingsSection: Set<String>] {
        root.findAll(ViewType.Section.self).reduce(into: [:]) { texts, view in
            guard let section = Self.section(of: view) else { return }
            texts[section, default: []].formUnion(view.findAll(ViewType.Text.self).compactMap { try? $0.string() })
        }
    }

    /// The catalog's sections from top to bottom.
    var sections: [SettingsSection] {
        root.findAll(ViewType.Section.self).compactMap(Self.section(of:))
    }

    /// The catalog's section a `Section` is drawn for.
    static func section(of view: InspectableView<ViewType.Section>) -> SettingsSection? {
        try? view.header().find(SettingsSectionHeader.self).actualView().section
    }

    /// The fields and steppers without a name, neither of their own nor from
    /// `accessibilityLabel`, by identifier.
    var unlabelledFields: [String] {
        unlabelled(ViewType.TextField.self) { try $0.labelView().text().string() }
            + unlabelled(ViewType.SecureField.self) { try $0.labelView().text().string() }
            + unlabelled(ViewType.Stepper.self) { try $0.labelView().text().string() }
    }

    private func unlabelled<T: BaseViewType>(_ type: T.Type, title: (InspectableView<T>) throws -> String) -> [String] {
        root.findAll(type).filter { control in
            let draft = try? control.find(DraftTextField.self, relation: .parent)
            let names = [try? title(control), try? control.accessibilityLabel().string(), try? draft?.accessibilityLabel().string()]
            return names.allSatisfy { $0?.isEmpty != false }
        }
        .map { (try? $0.accessibilityIdentifier()) ?? Self.identifier(ofTheWrapperOf: $0) ?? "\(type)" }
    }

    private func controls<T: BaseViewType>(
        _ type: T.Type, where isControl: (InspectableView<T>) -> Bool = { _ in true },
    ) -> [Control] {
        root.findAll(type).filter(isControl).map { control in
            Control(
                kind: "\(type)",
                section: (try? control.find(ViewType.Section.self, relation: .parent)).flatMap(Self.section),
                identifier: (try? control.accessibilityIdentifier()) ?? Self.identifier(ofTheWrapperOf: control),
            )
        }
    }

    /// The controls that carry no identifier of their own on purpose. Any other
    /// identifier around a control names more than that control, so it does not count.
    private static func identifier(ofTheWrapperOf control: InspectableView<some BaseViewType>) -> String? {
        // Views that are one control and get their identifier where they are used.
        if let field = try? control.find(DraftTextField.self, relation: .parent) {
            return try? field.accessibilityIdentifier()
        }
        if let picker = try? control.find(SpeakerBoundPicker.self, relation: .parent) {
            return try? picker.accessibilityIdentifier()
        }
        // A value's field and stepper, in one accessibility container.
        if let row = try? control.find(ViewType.HStack.self, relation: .parent).accessibilityIdentifier(),
           [A11yID.openAITemperatureValue, A11yID.openAITopPValue].contains(row) {
            return row
        }
        // A submenu ("Open With") belongs to its menu.
        return try? control.find(ViewType.Menu.self, relation: .parent).accessibilityIdentifier()
    }
}
