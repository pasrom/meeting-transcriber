import AppKit
@testable import Core
@testable import MeetingTranscriber
import SwiftUI
import XCTest

/// A grant is changed in System Settings, so General reads it again whenever
/// somebody comes back to look at it.
@MainActor
final class PermissionsRefreshTests: XCTestCase {
    func testPermissionsAreReadOnAppearAndAgainOnActivation() throws {
        var reads = 0
        let view = try GeneralSettingsView(settings: makeIsolatedSettings()) {
            reads += 1
            return PermissionsStatus()
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.layoutIfNeeded()
        pump { reads > 0 }
        XCTAssertGreaterThan(reads, 0, "on appear")

        let before = reads
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        pump { reads > before }
        XCTAssertGreaterThan(reads, before, "on activation")
    }
}
