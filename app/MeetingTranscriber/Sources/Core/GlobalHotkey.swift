/// A key combination that works while another app is frontmost.
///
/// Only the stored shape, which `AppSettings` persists. Capturing one from a key
/// event, the conflict rules and the Carbon registration need AppKit and Carbon
/// and are in `GlobalHotkey+Keyboard.swift`.
struct GlobalHotkey: Codable, Equatable {
    let keyCode: UInt32
    let carbonModifiers: UInt32
    /// As typed, for example "⌃⌥M". Stored because a key code alone cannot be
    /// named without the keyboard layout that produced it.
    let displayName: String
}
