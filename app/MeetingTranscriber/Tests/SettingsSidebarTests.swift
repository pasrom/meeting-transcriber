import AppKit
@testable import Automation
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
            settings: settings, navigator: SettingsNavigator(), whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
            cohereEngine: CohereEngine(), readPermissions: { PermissionsStatus() },
            recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
            recordingsDeleted: { _ in nil },
            recordingsDeletedByFolder: { _ in nil },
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

    /// Record-only mode acts on new recordings alone. Imported files and
    /// meetings recorded before still go through every step, so their settings
    /// must stay usable while it is on.
    func testRecordOnlyModeDisablesNoSetting() throws {
        for tab in SettingsTab.allCases {
            let settings = try makeIsolatedSettings()
            let disabled = try [false, true].map { recordOnly in
                settings.recordOnly = recordOnly
                return try SettingsCatalogPane(tab, makeView(settings).detailView(for: tab)).disabledIdentifiers
            }
            XCTAssertEqual(disabled[1], disabled[0], "\(tab)")
        }
    }

    /// On every pane whose settings a new recording does not go through.
    func testThePanesSayWhatRecordOnlyModeLeavesOut() throws {
        let settings = try makeIsolatedSettings()
        for recordOnly in [true, false] {
            settings.recordOnly = recordOnly
            let panes = try SettingsTab.allCases.filter { tab in
                let pane = try AnyView(makeView(settings).detailView(for: tab)).inspect()
                return (try? pane.find(viewWithAccessibilityIdentifier: A11yID.recordOnlyHintButton)) != nil
            }
            XCTAssertEqual(
                panes, recordOnly ? [.audio, .transcription, .captions, .speakers, .recordings, .meetingNotes, .integrations] : [],
            )
        }
    }

    #if !APPSTORE
        /// The recording is the result there, and nothing makes notes of it.
        func testIntegrationsSaysWhichHooksRunInRecordOnlyMode() throws {
            let recording = " Hooks for finished recordings are still started."
            let notes = " Hooks for meeting notes are started for imported files, not for new recordings."
            let transcript = " Hooks for transcripts are started for imported files, not for new recordings."
            let transcriptEvent = HookPayload.Event.transcriptFinished.rawValue
            let (recordingEvent, notesEvent) = (HookPayload.Event.recordingFinished.rawValue, HookPayload.Event.notesFinished.rawValue)
            let cases: [(String, [HookConfiguration], String)] = [
                ("no hook", [], ""),
                ("no event", [.init(path: "/a", isEnabled: true, events: [])], ""),
                ("an event of another version", [.init(path: "/a", isEnabled: true, events: ["other"])], ""),
                ("switched off", [.init(path: "/a", isEnabled: false, events: [recordingEvent, notesEvent])], ""),
                ("recording", [.init(path: "/a", isEnabled: true, events: [recordingEvent])], recording),
                ("notes", [.init(path: "/a", isEnabled: true, events: [notesEvent])], notes),
                ("transcript", [.init(path: "/a", isEnabled: true, events: [transcriptEvent])], transcript),
                ("one with both", [.init(path: "/a", isEnabled: true, events: [recordingEvent, notesEvent])], recording + notes),
                ("one for each", [
                    .init(path: "/a", isEnabled: true, events: [notesEvent]),
                    .init(path: "/b", isEnabled: true, events: [recordingEvent]),
                ], recording + notes),
                ("only one of them on", [
                    .init(path: "/a", isEnabled: false, events: [recordingEvent]),
                    .init(path: "/b", isEnabled: true, events: [notesEvent]),
                ], notes),
            ]
            let settings = try makeIsolatedSettings()
            settings.recordOnly = true
            for (name, hooks, expected) in cases {
                settings.hooks = hooks
                XCTAssertEqual(
                    try recordOnlyHint(.integrations, settings),
                    "Record-only mode is on. New recordings get no meeting notes to export." + expected, name,
                )
            }
            // Nothing makes notes then, not even of an imported file.
            settings.protocolProvider = .none
            for (hooks, expected) in [([notesEvent], ""), ([recordingEvent, notesEvent], recording), ([transcriptEvent], transcript)] {
                settings.hooks = [.init(path: "/a", isEnabled: true, events: Set(hooks))]
                XCTAssertEqual(
                    try recordOnlyHint(.integrations, settings),
                    "Record-only mode is on. New recordings get no meeting notes to export." + expected,
                )
            }
            XCTAssertFalse(try recordOnlyHint(.meetingNotes, settings).contains("Hooks"))
        }

        func testIntegrationsKnowsTheReadyMadeHooksInRecordOnlyMode() async throws {
            let settings = try makeIsolatedSettings()
            settings.recordOnly = true
            settings.protocolProvider = .openAICompatible
            try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: ["notes.finished"])
            XCTAssertTrue(try recordOnlyHint(.integrations, settings).hasSuffix(
                " Hooks for meeting notes are started for imported files, not for new recordings.",
            ))
        }

        /// The list of hooks is on the same pane.
        func testTheRecordOnlyHintFollowsTheHooks() throws {
            let settings = try makeIsolatedSettings()
            settings.recordOnly = true
            settings.addHook(at: "/hooks/a")
            let id = try XCTUnwrap(settings.hooks.first?.id)
            let isDrawnAgain = expectation(description: "the hint is drawn again")
            withObservationTracking {
                _ = try? RecordOnlyHint(settings: settings, tab: .integrations).inspect().find(ViewType.Label.self)
            } onChange: {
                isDrawnAgain.fulfill()
            }
            settings.setHook(id, gets: HookPayload.Event.recordingFinished.rawValue, true)
            wait(for: [isDrawnAgain], timeout: 1)
        }
    #else
        func testIntegrationsSaysNothingOfHooksInThisBuild() throws {
            let settings = try makeIsolatedSettings()
            settings.recordOnly = true
            XCTAssertEqual(
                try recordOnlyHint(.integrations, settings), "Record-only mode is on. New recordings get no meeting notes to export.",
            )
        }
    #endif

    private func recordOnlyHint(_ tab: SettingsTab, _ settings: AppSettings) throws -> String {
        try AnyView(makeView(settings).detailView(for: tab)).inspect()
            .find(RecordOnlyHint.self).find(ViewType.Label.self).title().text().string()
    }

    /// It says so only while there are notes to export and an export that can take them.
    func testIntegrationsSaysThatNotesOfImportedFilesAreExported() throws {
        let settings = try makeIsolatedSettings()
        settings.recordOnly = true
        settings.notionExportEnabled = true
        let navigator = SettingsNavigator()
        for (exports, provider, isSaid) in [
            (true, ProtocolProvider.openAICompatible, true), (false, .openAICompatible, false), (true, .none, false),
        ] {
            navigator.canExportToNotion = exports
            settings.protocolProvider = provider
            let hint = try RecordOnlyHint(settings: settings, tab: .integrations).environment(navigator).inspect()
                .find(ViewType.Label.self).title().text().string()
            XCTAssertEqual(
                hint.contains(" Notes of imported files are still exported."), isSaid,
                "export: \(exports), provider: \(provider)",
            )
        }
    }

    func testCaptionsPromiseNoTranscriptInRecordOnlyMode() throws {
        let settings = try makeIsolatedSettings()
        for recordOnly in [true, false] {
            settings.recordOnly = recordOnly
            let promise = try? AnyView(makeView(settings).detailView(for: .captions)).inspect()
                .find(text: CaptionsSettingsView.fullTranscriptNote)
            XCTAssertEqual(promise == nil, recordOnly)
        }
    }

    func testTheRecordOnlyHintLeadsToGeneral() throws {
        let settings = try makeIsolatedSettings()
        settings.recordOnly = true
        settings.settingsPane = .meetingNotes
        try makeView(settings).inspect().find(viewWithAccessibilityIdentifier: A11yID.recordOnlyHintButton).button().tap()
        XCTAssertEqual(settings.settingsPane, .general)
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
    func testThePaneSurvivesARestartAndAnUnknownOneIsGeneral() {
        let defaults = InMemoryDefaults()
        XCTAssertEqual(AppSettings(defaults: defaults).settingsPane, .general)

        AppSettings(defaults: defaults).settingsPane = .recordings
        XCTAssertEqual(AppSettings(defaults: defaults).settingsPane, .recordings)

        for unknown in ["output", "advanced", ""] {
            defaults.set(unknown, forKey: "settingsPane")
            XCTAssertEqual(AppSettings(defaults: defaults).settingsPane, .general, unknown)
        }
    }
}
