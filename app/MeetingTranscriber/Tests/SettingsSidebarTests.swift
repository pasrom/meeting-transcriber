import AppKit
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import SwiftUI
import ViewInspector
import XCTest

@MainActor
final class SettingsSidebarTests: XCTestCase {
    private func makeView(_ settings: AppSettings) -> SettingsView {
        SettingsView(
            settings: settings, whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
            cohereEngine: CohereEngine(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
        )
    }

    /// Every pane has a row, each group is named above its own, and General
    /// comes first without one.
    func testTheSidebarListsEveryPaneUnderItsGroup() throws {
        let list = try makeView(makeIsolatedSettings()).inspect().find(ViewType.List.self)
        let rows = SettingsTab.allCases.map(A11yID.settingsTab)
        XCTAssertEqual(list.findAll(ViewType.Label.self).compactMap { try? $0.accessibilityIdentifier() }, rows)

        let groups = try list.findAll(ViewType.Section.self).map { section in
            try [section.header().find(ViewType.Text.self).string()]
                + section.findAll(ViewType.Label.self).map { try $0.title().text().string() }
        }
        XCTAssertEqual(groups, [
            ["Capture", "Meetings", "Audio"],
            ["Transcript", "Transcription", "Captions", "Speakers"],
            ["Results", "Recordings", "Meeting Notes", "Integrations"],
            ["App", "Diagnostics", "About"],
        ])
    }

    func testTheWindowShowsThePaneItWasLeftOn() throws {
        let settings = try makeIsolatedSettings()
        settings.settingsPane = .diagnostics
        XCTAssertNoThrow(try makeView(settings).inspect().find(DiagnosticsSettingsView.self))
    }

    /// The window has the name of the pane it shows, as System Settings does.
    func testChoosingARowShowsAndKeepsThePane() throws {
        let settings = try makeIsolatedSettings()
        let window = makeWindow(settings)
        let sidebar = try XCTUnwrap(window.contentView.flatMap(Self.sidebar))
        // General, the Capture header, Meetings, Audio.
        sidebar.selectRowIndexes([3], byExtendingSelection: false)
        XCTAssertEqual(title(of: window, awaiting: "Audio"), "Audio")
        XCTAssertEqual(settings.settingsPane, .audio)
    }

    private func makeWindow(_ settings: AppSettings) -> NSWindow {
        let host = NSHostingController(rootView: makeView(settings))
        host.sceneBridgingOptions = .title
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in window.close() }
        window.layoutIfNeeded()
        return window
    }

    /// SwiftUI sets the title on a later turn of the run loop.
    private func title(of window: NSWindow, awaiting expected: String) -> String {
        let deadline = Date(timeIntervalSinceNow: 5)
        while window.title != expected, Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        return window.title
    }

    private static func sidebar(in view: NSView) -> NSTableView? {
        (view as? NSTableView) ?? view.subviews.lazy.compactMap(sidebar).first
    }

    /// A value this build does not know, as a later version may leave behind,
    /// opens General and is not an empty window.
    func testThePaneSurvivesARestartAndAnUnknownOneIsGeneral() throws {
        let name = "settings-pane-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(name) }
        let defaults = try XCTUnwrap(DefaultsSuite.open(name))
        XCTAssertEqual(AppSettings(defaults: defaults).settingsPane, .general)

        AppSettings(defaults: defaults).settingsPane = .recordings
        XCTAssertEqual(AppSettings(defaults: defaults).settingsPane, .recordings)

        for unknown in ["output", "advanced", ""] {
            defaults.set(unknown, forKey: "settingsPane")
            XCTAssertEqual(AppSettings(defaults: defaults).settingsPane, .general, unknown)
        }
    }
}
