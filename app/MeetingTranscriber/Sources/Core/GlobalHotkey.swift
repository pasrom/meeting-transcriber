/// A key combination that works while another app is frontmost.
///
/// Only the stored shape, which `AppSettings` persists. Capturing one from a key
/// event, the conflict rules and the Carbon registration need AppKit and Carbon
/// and are in `GlobalHotkey+Keyboard.swift`.
package struct GlobalHotkey: Codable, Equatable {
    package let keyCode: UInt32
    package let carbonModifiers: UInt32
    /// As typed, for example "⌃⌥M". Stored because a key code alone cannot be
    /// named without the keyboard layout that produced it.
    package let displayName: String

    package init(keyCode: UInt32, carbonModifiers: UInt32, displayName: String) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.displayName = displayName
    }
}
