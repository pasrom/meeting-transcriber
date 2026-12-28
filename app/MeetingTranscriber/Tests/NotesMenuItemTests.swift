@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// What the menu item Generate Meeting Notes from Transcript does before there is
/// a job; the jobs are in `NotesFromTranscriptTests`.
@MainActor
final class NotesMenuItemTests: XCTestCase {
    private var dir = URL(fileURLWithPath: "/")

    override func setUp() async throws {
        try await super.setUp()
        dir = try makeTempDirectory(prefix: "notes_menu_item")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        try await super.tearDown()
    }

    private func makeController(provider: ProtocolProvider, notifier: RecordingNotifier) throws -> PipelineController {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = provider
        return PipelineController(
            settings: settings, notifier: notifier, queueEnvironment: IsolatedQueueEnvironment.make(logDir: dir),
        )
    }

    /// The answer to a click, so it does not depend on notifications being allowed,
    /// and it comes before the file panel, not after somebody picked files in it.
    func testWithoutANotesProviderTheMenuItemLeadsToTheSetting() throws {
        let notifier = RecordingNotifier()
        let controller = try makeController(provider: .none, notifier: notifier)
        var asked = false
        let opened = expectation(forNotification: .showSettings, object: nil)

        controller.generateNotes(
            choosing: { asked = true; return [] }, offersProviderSettings: { true }, askToMakeAgain: { _, _ in false },
        )

        wait(for: [opened], timeout: 1)
        XCTAssertEqual(controller.settings.settingsPane, .meetingNotes)
        XCTAssertFalse(asked)
        XCTAssertTrue(notifier.calls.isEmpty)
    }

    func testCancelLeavesSettingsClosed() throws {
        let controller = try makeController(provider: .none, notifier: RecordingNotifier())
        let opened = expectation(forNotification: .showSettings, object: nil)
        opened.isInverted = true

        controller.generateNotes(choosing: { [] }, offersProviderSettings: { false }, askToMakeAgain: { _, _ in false })

        wait(for: [opened], timeout: 0.05)
        XCTAssertEqual(controller.settings.settingsPane, .general)
    }

    func testTheAlertSaysWhatIsMissingAndWhereToChooseIt() {
        let alert = MissingNotesProviderAlert.make()
        XCTAssertTrue(alert.informativeText.contains(SettingID.notesProvider.tab.location), alert.informativeText)
        XCTAssertEqual(alert.buttons.map(\.title), ["Open Meeting Notes Settings\u{2026}", "Cancel"])
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["\r", "\u{1b}"])
    }

    func testTheChosenTranscriptsGetNotes() throws {
        let controller = try makeController(provider: .openAICompatible, notifier: RecordingNotifier())
        let url = dir.appendingPathComponent("20261030_0900_standup.txt")
        try "[Me] Hello".write(to: url, atomically: true, encoding: .utf8)
        func choose(_ urls: [URL]) {
            controller.generateNotes(
                choosing: { urls },
                offersProviderSettings: { XCTFail("a provider is there"); return false },
                askToMakeAgain: { _, _ in false },
            )
        }

        choose([])
        XCTAssertTrue(controller.queue.jobs.isEmpty)
        choose([url])
        XCTAssertEqual(controller.queue.jobs.map(\.transcriptPath), [url])
    }
}
