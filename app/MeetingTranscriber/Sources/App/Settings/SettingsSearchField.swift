import AppKit
import Core
import SwiftUI

/// The system's search field, with the keys that belong to a result list.
///
/// Not `.searchable`: measured on macOS 27.3, Command-F did not bring the focus
/// back to it once something was typed, Return did not reach `onSubmit`, the
/// down arrow left the field, and it takes no accessibility identifier.
struct SettingsSearchField: NSViewRepresentable {
    enum Key {
        case up, down, open
    }

    @Binding var text: String
    /// The field takes the focus each time this changes.
    let focusRequest: Int
    let onKey: (Key) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search"
        field.setAccessibilityLabel("Search settings")
        field.setAccessibilityIdentifier(A11yID.settingsSearchField)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        let coordinator = context.coordinator
        coordinator.view = self
        if field.stringValue != text { field.stringValue = text }
        guard coordinator.handledRequest != focusRequest else { return }
        coordinator.handledRequest = focusRequest
        // Not from inside the update: taking the focus ends an edit elsewhere,
        // which writes a setting. Selects what was typed before.
        DispatchQueue.main.async { [weak field] in
            field?.selectText(nil)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var view: SettingsSearchField
        var handledRequest: Int

        init(_ view: SettingsSearchField) {
            self.view = view
            handledRequest = view.focusRequest
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            view.text = field.stringValue
        }

        /// The field's own clear button.
        func searchFieldDidEndSearching(_ field: NSSearchField) {
            view.text = field.stringValue
        }

        /// False leaves the key to the field: with nothing typed there is no
        /// result it could be for.
        func control(_: NSControl, textView _: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !view.text.isEmpty else { return false }
            switch command {
            case #selector(NSResponder.moveUp): view.onKey(.up)
            case #selector(NSResponder.moveDown): view.onKey(.down)
            case #selector(NSResponder.insertNewline): view.onKey(.open)
            case #selector(NSResponder.cancelOperation): view.text = ""
            default: return false
            }
            return true
        }
    }
}
