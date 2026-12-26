import AppKit
import Core
import SwiftUI

/// Settings row that captures the shortcut toggling the mic mute during a recording.
struct MicMuteHotkeyRow: View {
    @Binding var hotkey: GlobalHotkey?
    /// Read at each capture, so a shortcut turned off in System Settings meanwhile is allowed.
    let systemShortcuts: () -> [SystemShortcut]
    @State private var capture: MicMuteHotkeyCapture
    @Environment(\.isEnabled)
    private var isEnabled

    init(
        hotkey: Binding<GlobalHotkey?>,
        capture: MicMuteHotkeyCapture? = nil,
        systemShortcuts: @escaping () -> [SystemShortcut] = GlobalHotkey.enabledSystemShortcuts,
    ) {
        _hotkey = hotkey
        self.systemShortcuts = systemShortcuts
        _capture = State(initialValue: capture ?? MicMuteHotkeyCapture())
    }

    private var buttonTitle: String {
        if capture.isCapturing { return "Type Shortcut…" }
        return hotkey?.displayName ?? "Set Shortcut"
    }

    var body: some View {
        Group {
            LabeledContent(SettingID.micMuteHotkey.name) {
                HStack {
                    Button(buttonTitle) {
                        capture.isCapturing ? capture.stop() : startCapturing()
                    }
                    .accessibilityIdentifier(A11yID.micMuteHotkeyButton)

                    if hotkey != nil, !capture.isCapturing {
                        Button("Clear") {
                            hotkey = nil
                            capture.conflict = nil
                        }
                        .accessibilityIdentifier(A11yID.micMuteHotkeyClearButton)
                    }
                }
            }
            .settingRow(.micMuteHotkey)
            if let conflict = capture.conflict {
                Label(conflict, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier(A11yID.micMuteHotkeyConflict)
            }
        }
        .help(
            "Works from any app while a recording runs. Needs two of ⌘, ⌃ and ⌥, one with a function key, or F13 to F20 alone; "
                + "common app and macOS shortcuts are refused. Applies from the next recording.",
        )
        .onDisappear { capture.stop() }
        .onChange(of: isEnabled) { _, isEnabled in
            if !isEnabled { capture.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if notification.isFromSettingsWindow { capture.stop() }
        }
        // What is typed in another window of the app is not meant for this one.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if notification.isFromSettingsWindow { capture.stop() }
        }
    }

    private func startCapturing() {
        capture.start { event in
            switch Self.capture(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags,
                // Without Shift, so ⇧⌘4 is named by its key and not by "$".
                characters: event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers,
                systemShortcuts: systemShortcuts,
            ) {
            case .keepListening: return nil
            case .cancel: break
            case let .refuse(reason): capture.conflict = reason
            case let .accept(captured): hotkey = captured
            }
            capture.stop()
            return nil
        }
    }

    enum CaptureOutcome: Equatable {
        case keepListening, cancel
        case refuse(String)
        case accept(GlobalHotkey)
    }

    /// What one key press does while capturing, apart from the event monitor so a test can drive it.
    static func capture(
        keyCode: UInt16, modifiers: NSEvent.ModifierFlags, characters: String?,
        systemShortcuts: () -> [SystemShortcut],
    ) -> CaptureOutcome {
        // Escape cancels. A combination with no modifier is ignored, so keep
        // listening rather than letting it type into the window.
        if keyCode == 53 { return .cancel }
        guard let captured = GlobalHotkey(keyCode: keyCode, modifiers: modifiers, characters: characters) else {
            return .keepListening
        }

        if let reason = captured.conflict(with: systemShortcuts()) { return .refuse(reason) }
        return .accept(captured)
    }
}

/// The wait for a shortcut. An object, so that a test can start one and see it
/// end, and what installs the monitor can be replaced: the real one takes every
/// key the app gets until it is removed.
@MainActor
@Observable
final class MicMuteHotkeyCapture {
    typealias Handler = (NSEvent) -> NSEvent?

    private(set) var isCapturing = false
    /// Why the last typed combination was refused; the previous shortcut stays.
    var conflict: String?
    @ObservationIgnored private var monitor: Any?
    private let install: (@escaping Handler) -> Any?
    private let remove: (Any) -> Void

    init(
        install: @escaping (@escaping Handler) -> Any? = { NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: $0) },
        remove: @escaping (Any) -> Void = NSEvent.removeMonitor,
    ) {
        self.install = install
        self.remove = remove
    }

    func start(_ handler: @escaping Handler) {
        stop()
        isCapturing = true
        conflict = nil
        monitor = install(handler)
    }

    func stop() {
        if isCapturing { isCapturing = false }
        if let monitor { remove(monitor) }
        monitor = nil
    }
}
