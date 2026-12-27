/// Whether plain Return confirms the speaker-naming dialog.
///
/// The window takes the focus from whatever the user is typing in, and a
/// confirm cannot be taken back: it stores voices and starts the notes. So a
/// Return meant for a chat message or a terminal must not confirm. Neither a
/// changed name nor a second Return shows that the user means the dialog: the
/// text typed for the other window lands in a name field, and someone whose
/// Return seems to do nothing presses it again. A click in the dialog does.
///
/// The click counts only while the window keeps the focus. Another meeting
/// that becomes ready takes the focus again while the same one is shown, and
/// the click may be from before the user went back to the chat.
///
/// Command-Return is not decided here; it confirms as soon as the buttons are
/// live (`NamingGraceKey`).
package struct NamingReturnKeyGate: Equatable {
    private var wasClicked = false
    /// Whether to say how to confirm, after a Return that did not.
    package private(set) var showsHint = false

    package init() {}

    /// Returns whether this Return confirms. `locked` is the buttons' own lock,
    /// during which nothing confirms.
    package mutating func returnPressed(locked: Bool) -> Bool {
        answer(wasClicked && !locked)
    }

    /// The same in a window the user opened, which takes the focus from
    /// nobody. It needs no click, but a name: with none, Return would finish
    /// the step with nothing done.
    package mutating func returnPressedInOwnWindow(hasName: Bool) -> Bool {
        answer(hasName)
    }

    package mutating func clicked() {
        wasClicked = true
        showsHint = false
    }

    /// The window is no longer the key window.
    package mutating func focusLost() {
        self = Self()
    }

    private mutating func answer(_ confirms: Bool) -> Bool {
        showsHint = !confirms
        return confirms
    }
}
