@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

/// Reading an API key can make macOS ask the user, and the read returns only
/// once they answered. So the notes step and the Notion export read theirs off
/// the main thread, and once per run: every further read can ask again.
@MainActor
final class NotesKeychainReadTests: XCTestCase {
    private func makeController(
        _ keychain: StandInKeychain, configure: (AppSettings) -> Void,
    ) throws -> PipelineController {
        let settings = try makeIsolatedSettings(keychain: keychain)
        settings.diarize = false
        configure(settings)
        let controller = try PipelineController(
            settings: settings, notifier: SilentNotifier(), queueEnvironment: makeIsolatedPipelineEnvironment(),
        )
        let engine = MockEngine()
        engine.segmentsToReturn = [TimestampedSegment(start: 0, end: 5, text: "Hello world")]
        controller.activate { engine }
        controller.rebuild()
        return controller
    }

    private func enqueue(in controller: PipelineController) throws {
        try controller.queue.enqueue(PipelineJob(
            meetingTitle: "Weekly Sync", appName: "File",
            mixPath: createTestAudioFile(in: makeTempDirectory(prefix: "NotesKeychainRead")),
            appPath: nil, micPath: nil, micDelay: 0,
        ))
    }

    /// Nothing listens on port 1, so the request fails at once and locally.
    private func useLocalServer(_ settings: AppSettings) {
        settings.protocolProvider = .openAICompatible
        settings.openAIEndpoint = "http://127.0.0.1:1/v1/chat/completions"
    }

    func testANotesRunReadsTheKeyOnceAndOffTheMainThread() async throws {
        for refuses in [false, true] {
            let keychain = StandInKeychain()
            let controller = try makeController(keychain, configure: useLocalServer)
            let account = controller.settings.storedOpenAIKey.account
            keychain[account] = "test-key"
            keychain.refuse(reads: refuses)

            try enqueue(in: controller)
            await controller.queue.awaitProcessing()

            XCTAssertEqual(controller.queue.jobs.first?.state, .done)
            XCTAssertEqual(keychain.count(.read, account), 1, "refused: \(refuses)")
            XCTAssertFalse(keychain.calls.contains(where: \.onMainThread), "refused: \(refuses)")
        }
    }

    /// Retry and accepted names only ask whether there is a provider.
    func testAskingForTheProviderReadsNothing() throws {
        for provider in ProtocolProvider.allCases where provider != .none {
            let keychain = StandInKeychain()
            let controller = try makeController(keychain) { $0.protocolProvider = provider }
            XCTAssertNotNil(controller.makeProtocolGenerator(), "\(provider)")
            XCTAssertEqual(keychain.calls.count, 0, "\(provider)")
        }
    }

    func testTheNotionExportReadsItsTokenOnceAndOffTheMainThread() async throws {
        let keychain = StandInKeychain()
        let controller = try makeController(keychain) { settings in
            settings.protocolProvider = .none
            settings.notionExportEnabled = true
            settings.notionDatabaseID = "database-1"
        }
        let account = controller.settings.storedNotionKey.account
        keychain[account] = "test-key"
        keychain.refuse(reads: true)

        try enqueue(in: controller)
        await controller.queue.awaitProcessing()

        XCTAssertEqual(controller.queue.jobs.first?.state, .done)
        XCTAssertEqual(keychain.count(.read, account), 1)
        XCTAssertFalse(keychain.calls.contains(where: \.onMainThread))
    }
}
