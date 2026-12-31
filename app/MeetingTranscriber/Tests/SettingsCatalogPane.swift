import Core
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector

/// One drawn Settings pane, or a part of one, as `SettingsCatalogTests` reads it.
///
/// Each `findAll` walks every view of the pane, and that is nearly all a look at
/// it costs, so what more than one property goes by is looked for once.
@MainActor
final class SettingsCatalogPane {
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

    /// Every `Section`, the catalog's or not.
    private(set) lazy var sectionViews = root.findAll(ViewType.Section.self)
    private lazy var buttons = root.findAll(ViewType.Button.self)
    private lazy var steppers = root.findAll(ViewType.Stepper.self)
    private lazy var textFields = root.findAll(ViewType.TextField.self)
    private lazy var secureFields = root.findAll(ViewType.SecureField.self)
    private lazy var textEditors = root.findAll(ViewType.TextEditor.self)
    private lazy var identified = root.findAll { (try? $0.accessibilityIdentifier()) != nil }

    var controls: [Control] {
        controls(root.findAll(ViewType.Toggle.self)) + controls(root.findAll(ViewType.Picker.self))
            + controls(root.findAll(ViewType.Slider.self)) + controls(steppers) + controls(textFields) + controls(secureFields)
            + controls(textEditors) + controls(root.findAll(ViewType.Menu.self))
            // The help buttons and the record-only hint explain settings and are
            // none, and so is the row that opens a group.
            + controls(buttons.filter { button in
                (try? button.find(HelpBadge.self, relation: .parent)) == nil
                    && (try? button.find(PermissionRow.self, relation: .parent)) == nil
                    && (try? button.find(RecordOnlyHint.self, relation: .parent)) == nil
                    && (try? button.accessibilityIdentifier().hasPrefix("settings-fold-")) != true
            })
    }

    var identifiers: [String] {
        identified.compactMap { try? $0.accessibilityIdentifier() }
    }

    /// The controls that cannot be used.
    var disabledIdentifiers: [String] {
        identified.filter { $0.isDisabled() }.compactMap { try? $0.accessibilityIdentifier() }
    }

    /// The texts each section shows.
    var texts: [SettingsSection: Set<String>] {
        sectionViews.reduce(into: [:]) { texts, view in
            guard let section = Self.section(of: view) else { return }
            texts[section, default: []].formUnion(view.findAll(ViewType.Text.self).compactMap { try? $0.string() })
        }
    }

    /// The catalog's sections from top to bottom.
    var sections: [SettingsSection] {
        sectionViews.compactMap(Self.section(of:))
    }

    /// The catalog's section a `Section` is drawn for.
    static func section(of view: InspectableView<ViewType.Section>) -> SettingsSection? {
        try? view.header().find(SettingsSectionHeader.self).actualView().section
    }

    /// The texts inside the buttons, those that open a menu included.
    var buttonTexts: [String] {
        let menus = root.findAll(ViewType.Menu.self).compactMap { try? $0.labelView().text().string() }
        return menus + buttons.flatMap { $0.findAll(ViewType.Text.self) }.compactMap { try? $0.string() }
    }

    /// The fields, editors and steppers without a name, neither of their own nor
    /// from `accessibilityLabel`, by identifier. A title counts because the
    /// app shows these panes in a `Form`, which is not checked here: outside one
    /// the title of a text field names nothing.
    var unlabelledFields: [String] {
        unlabelled(textFields) { try $0.labelView().text().string() }
            + unlabelled(secureFields) { try $0.labelView().text().string() }
            + unlabelled(steppers) { try $0.labelView().text().string() }
            // One has no title that could name it.
            + unlabelled(textEditors) { _ in "" }
    }

    private func unlabelled<T: BaseViewType>(_ views: [InspectableView<T>], title: (InspectableView<T>) throws -> String) -> [String] {
        views.filter { control in
            let draft = try? control.find(DraftTextField.self, relation: .parent)
            let names = [try? title(control), try? control.accessibilityLabel().string(), try? draft?.accessibilityLabel().string()]
            return names.allSatisfy { $0?.isEmpty != false }
        }
        .map { (try? $0.accessibilityIdentifier()) ?? Self.identifier(ofTheWrapperOf: $0) ?? "\(T.self)" }
    }

    private func controls<T: BaseViewType>(_ views: [InspectableView<T>]) -> [Control] {
        views.map { control in
            Control(
                kind: "\(T.self)",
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
