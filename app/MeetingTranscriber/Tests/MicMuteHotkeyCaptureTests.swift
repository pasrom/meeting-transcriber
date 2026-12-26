import AppKit
@testable import Core
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector
import XCTest

/// While the mute shortcut waits for a combination it takes every key the app
/// gets, so it must not outlive the row the user sees waiting.
@MainActor
final class MicMuteHotkeyCaptureTests: XCTestCase {
    private var installed = 0
    private var removed = 0

    private func makeCapture() -> MicMuteHotkeyCapture {
        MicMuteHotkeyCapture(
            install: { [weak self] _ in
                self?.installed += 1
                return "monitor"
            },
            remove: { [weak self] _ in self?.removed += 1 },
        )
    }

    /// The row as the Audio pane shows it, in a window, waiting for a shortcut.
    private func showWaiting(_ capture: MicMuteHotkeyCapture, _ settings: AppSettings) throws -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AudioSettingsView(settings: settings, shortcutCapture: capture))
        addTeardownBlock { @MainActor in window.close() }
        pump(timeout: 0.3) { false }
        try MicMuteHotkeyRow(hotkey: .constant(nil), capture: capture).inspect().find(button: "Set Shortcut").tap()
        pump(timeout: 0.2) { false }
        XCTAssertTrue(capture.isCapturing)
        XCTAssertEqual(installed, 1)
        XCTAssertEqual(removed, 0)
        return window
    }

    func testSwitchingTheMicrophoneOffEndsIt() throws {
        let settings = try makeIsolatedSettings()
        let capture = makeCapture()
        _ = try showWaiting(capture, settings)
        settings.noMic = true
        pump { !capture.isCapturing }
        XCTAssertFalse(capture.isCapturing)
        XCTAssertEqual(removed, 1)
    }

    /// Closing the window only hides it, so the row does not disappear.
    func testClosingTheWindowEndsIt() throws {
        let capture = makeCapture()
        let window = try showWaiting(capture, makeIsolatedSettings())
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertTrue(capture.isCapturing, "another window")
        window.identifier = NSUserInterfaceItemIdentifier(Notification.settingsWindowID)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertFalse(capture.isCapturing)
        XCTAssertEqual(removed, 1)
    }

    /// Names typed in the speaker naming window went to the shortcut.
    func testAnotherWindowTakingTheKeyboardEndsIt() throws {
        let capture = makeCapture()
        let window = try showWaiting(capture, makeIsolatedSettings())
        window.resignKey()
        XCTAssertTrue(capture.isCapturing, "another window")
        window.identifier = NSUserInterfaceItemIdentifier(Notification.settingsWindowID)
        window.resignKey()
        XCTAssertFalse(capture.isCapturing)
        XCTAssertEqual(removed, 1)
    }

    func testLeavingThePaneEndsIt() throws {
        let capture = makeCapture()
        let window = try showWaiting(capture, makeIsolatedSettings())
        window.contentView = NSView()
        pump { !capture.isCapturing }
        XCTAssertFalse(capture.isCapturing)
        XCTAssertEqual(removed, 1)
    }

    func testTheButtonEndsItToo() throws {
        let capture = makeCapture()
        let row = MicMuteHotkeyRow(hotkey: .constant(nil), capture: capture)
        try row.inspect().find(button: "Set Shortcut").tap()
        try row.inspect().find(button: "Type Shortcut\u{2026}").tap()
        XCTAssertFalse(capture.isCapturing)
        XCTAssertEqual([installed, removed], [1, 1])
    }
}
