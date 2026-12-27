import AppKit
@testable import Core
@testable import MeetingTranscriber
import SwiftUI
import XCTest

/// What an open Settings window says about a chosen output folder that is
/// away, once its drive is connected. No setting changes then.
@MainActor
final class OutputFolderAwayNotesTests: XCTestCase {
    func testTheNoteThatNothingIsDeletedGoesWhenTheDriveIsBack() throws {
        try assertTheNoteGoesWithAMount { RecordingsSettingsView(settings: $0) }
    }

    func testTheNoteAtTheFolderGoesWhenTheDriveIsBack() throws {
        try assertTheNoteGoesWithAMount { settings in
            Form { OutputFolderSection(settings: settings, change: OutputFolderChange { _ in 0 }) }.formStyle(.grouped)
        }
    }

    /// The form's content is higher by the note. The text itself cannot be read
    /// from a hosted view in a test process.
    private func assertTheNoteGoesWithAMount(of pane: (AppSettings) -> some View) throws {
        let settings = try makeIsolatedSettings()
        settings.recordingRetentionEnabled = true
        let chosen = try makeTempDirectory(prefix: "OutputFolderAwayNotes").appendingPathComponent("chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        settings.setCustomOutputDir(chosen)
        let without = try contentHeight(of: pane(settings))
        let expected = without()
        try FileManager.default.removeItem(at: chosen)
        let height = try contentHeight(of: pane(settings))
        XCTAssertGreaterThan(height(), expected, "test premise: the note is shown")

        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didMountNotification, object: NSWorkspace.shared)
        pump { height() == expected }

        XCTAssertEqual(height(), expected)
    }

    private func contentHeight(of pane: some View) throws -> () -> CGFloat {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: pane)
        addTeardownBlock { @MainActor in window.close() }
        let height = { window.contentView?.descendants(of: NSScrollView.self).first?.documentView?.frame.height ?? 0 }
        // Laid out once it stops changing.
        var last: CGFloat = -1
        var same = 0
        pump {
            same = height() > 0 && height() == last ? same + 1 : 0
            last = height()
            return same > 10
        }
        _ = try XCTUnwrap(height() > 0 ? true : nil, "no form")
        return height
    }
}
