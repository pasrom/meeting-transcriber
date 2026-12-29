@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// `AppState`, `AppSettings` and `PipelineController` over this test's own
/// defaults suite and temp folders, the pattern `AppStateTests` uses. That
/// covers the settings and the pipeline's logs, snapshot and staging folder,
/// which the defaults would point at the real ones. It is not a full
/// sandbox: whatever else `AppState.init` touches at launch still resolves
/// against the real app paths, as it does in `AppStateTests`.
@MainActor
extension XCTestCase {
    /// Settings over a defaults suite of this test's own, removed again at
    /// teardown, and a Keychain in memory. The real one has no scratch home: a
    /// key saved under a default account replaces the user's, and leaves an entry
    /// the app may only read once macOS has asked.
    func makeIsolatedSettings(keychain: StandInKeychain = StandInKeychain()) throws -> AppSettings {
        let suite = "\(type(of: self))-\(getpid())-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
        let settings = try AppSettings(
            defaults: defaults,
            apiKeyAccount: "\(suite)-openAI",
            claudeAPIKeyAccount: "\(suite)-claude",
            notionAPIKeyAccount: "\(suite)-notion",
            keychain: keychain.access,
            defaultOutputDir: makeTempDirectory(prefix: "isolated_output"),
        )
        addTeardownBlock { @MainActor in DefaultsSuite.remove(suite) }
        return settings
    }

    /// A pipeline environment of temp folders with no staging recovery,
    /// starting with `initialQueue` when one is given.
    func makeIsolatedPipelineEnvironment(
        initialQueue: PipelineQueue? = nil,
    ) throws -> PipelineController.QueueEnvironment {
        try IsolatedQueueEnvironment.make(
            logDir: makeTempDirectory(prefix: "isolated_log"), initialQueue: initialQueue,
        )
    }

    /// A bare queue whose logs, snapshot and staging folder are temp folders,
    /// for a test that only needs somewhere to enqueue. A queue writes its
    /// snapshot in the background, so a test that enqueues into the app's own
    /// folder leaves a job there for the installed app to run.
    func makeIsolatedQueue() throws -> PipelineQueue {
        let environment = try makeIsolatedPipelineEnvironment()
        return PipelineQueue(logDir: environment.logDir, stagingDir: environment.stagingDir)
    }

    func makeIsolatedAppState(
        notifier: any AppNotifying = SilentNotifier(), initialQueue: PipelineQueue? = nil,
    ) throws -> AppState {
        try AppState(
            pipelineEnvironment: makeIsolatedPipelineEnvironment(initialQueue: initialQueue),
            settings: makeIsolatedSettings(),
            notifier: notifier,
            permissionHooks: .standIn(),
        )
    }

    /// A controller on isolated folders, activated with `engine`, with no
    /// meeting-notes provider and no diarization, so a job it runs never
    /// reaches a command-line tool.
    func makeActivatedPipelineController(engine: @escaping () -> MockEngine) throws -> PipelineController {
        let settings = try makeIsolatedSettings()
        settings.protocolProvider = .none
        settings.diarize = false
        let controller = try PipelineController(
            settings: settings, notifier: SilentNotifier(), queueEnvironment: makeIsolatedPipelineEnvironment(),
        )
        controller.activate(engineProvider: engine)
        return controller
    }

    func makeIsolatedPipelineController(initialQueue: PipelineQueue? = nil) throws -> PipelineController {
        try PipelineController(
            settings: makeIsolatedSettings(),
            notifier: SilentNotifier(),
            queueEnvironment: makeIsolatedPipelineEnvironment(initialQueue: initialQueue),
        )
    }
}
