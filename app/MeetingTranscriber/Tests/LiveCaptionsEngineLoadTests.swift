@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import WhisperKit
import XCTest

/// Captions that re-transcribe on the shared engine load its model only when it is
/// not there: `loadModel()` builds a second one beside a loaded one.
@MainActor
final class LiveCaptionsEngineLoadTests: XCTestCase {
    private var controllersBuilt = 0

    /// The streaming caption models of a language that has them fail to load.
    private func makeController(
        engine: (any StreamingTranscribingEngine)?,
        language: String?,
        captions: LiveCaptionsState = LiveCaptionsState(),
    ) -> LiveTranscriptionController {
        controllersBuilt += 1
        let eouFactory: LiveTranscriptionController.EouSessionFactory = { MockEouManager(loadError: URLError(.notConnectedToInternet)) }
        return LiveTranscriptionController(
            engine: engine,
            vad: FluidVAD(threshold: 0.5),
            captions: captions,
            speakerMatcher: FakeLiveSpeakerMatcher(),
            engineLanguage: language,
            eouSessionFactory: eouFactory,
        ) { _, _, _ in throw URLError(.notConnectedToInternet) }
    }

    /// Captions on over real settings, on Parakeet; `engine` picks the engine by the setting.
    private func makeCoordinator(
        engine: @escaping (TranscriptionEngineSetting) -> any TranscribingEngine,
    ) throws -> (LiveTranscriptionCoordinator, AppSettings) {
        let suiteName = "LiveCaptionsEngineLoadTests-\(getpid())-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suiteName) }
        let settings = try AppSettings(defaults: XCTUnwrap(DefaultsSuite.open(suiteName)))
        settings.transcriptionEngine = .parakeet
        settings.parakeetLanguage = "bs" // no streaming caption model, like "id" for WhisperKit
        settings.whisperLanguage = "id"
        settings.liveTranscriptionEnabled = true
        let coordinator = LiveTranscriptionCoordinator(
            captions: LiveCaptionsState(),
            liveEnabled: { settings.liveTranscriptionEnabled },
            engineSupportsLive: { settings.transcriptionEngine.supportsLiveTranscription },
            engineLanguage: { settings.activeEngineLanguageOrNil },
            verboseDiagnostics: { false },
            makeController: { engine, captions, language, _ in
                self.makeController(engine: engine, language: language, captions: captions)
            },
            warmupQueue: ModelWarmupQueue(),
        )
        coordinator.beginPrewarm { engine(settings.transcriptionEngine) }
        return (coordinator, settings)
    }

    private func turnOffAndOn(_ coordinator: LiveTranscriptionCoordinator, _ settings: AppSettings) async {
        settings.liveTranscriptionEnabled = false
        await waitFor(coordinator.warmup == .idle)
        XCTAssertEqual(coordinator.warmup, .idle, "test premise: the controller was dropped")
        await waitForNextController { settings.liveTranscriptionEnabled = true }
    }

    private func waitForNextController(after change: () -> Void) async {
        let before = controllersBuilt
        change()
        await waitFor(controllersBuilt == before + 1)
        XCTAssertEqual(controllersBuilt, before + 1, "test premise: the change builds a controller")
    }

    /// Bosnian re-transcribes; German and English fall back to it here.
    func testALoadedEngineIsNotLoadedAgain() async {
        for language in ["bs", "de", "en"] {
            let engine = WarmupTestEngine()
            engine.modelState = .loaded
            let captions = LiveCaptionsState()
            let controller = makeController(engine: engine, language: language, captions: captions)
            var holds = 0
            controller.willLoadEngine = { holds += 1 }

            await controller.prepare()

            XCTAssertEqual(engine.loadCount, 0, "\(language): a load would rebuild the loaded model")
            XCTAssertEqual(holds, 1, "\(language): the owner must keep the loaded model from an idle release")
            XCTAssertEqual(captions.activeBackend, "Re-transcribe · \(language.uppercased())", language)
            XCTAssertNil(controller.prepareFailure, language)
        }
    }

    /// The owner is told before the engine is looked at, whatever its state is then.
    func testTheLoadDecisionSeesWhatTheOwnerDid() async {
        let engine = WarmupTestEngine()
        engine.modelState = .loaded
        let controller = makeController(engine: engine, language: "bs")
        controller.willLoadEngine = { engine.modelState = .unloaded }

        await controller.prepare()

        XCTAssertEqual(engine.loadCount, 1)
        XCTAssertNil(controller.prepareFailure)
    }

    /// The coordinator alone. In the app this needs idle unloading off, or turning
    /// captions off releases the model (`testCaptionsTurnedOffDuringTheLoadRecoverFromTheRelease`).
    func testCaptionsTurnedOffAndOnDuringTheLoadLoadOnce() async throws {
        let engine = WarmupTestEngine(gated: true)
        let (coordinator, settings) = try makeCoordinator { _ in engine }
        await waitFor(engine.gate.hasWaiter)

        await turnOffAndOn(coordinator, settings)
        engine.gate.open()
        await waitFor(coordinator.warmup == .ready)

        XCTAssertEqual(coordinator.warmup, .ready)
        XCTAssertEqual(engine.loadCount, 1, "the second warm-up must take the model the first one loaded")
    }

    func testAFailedLoadIsTriedAgainWhenCaptionsAreTurnedOffAndOn() async throws {
        let engine = WarmupTestEngine(loads: false)
        let (coordinator, settings) = try makeCoordinator { _ in engine }
        await waitFor(!coordinator.warmup.isPreparing)
        XCTAssertEqual(coordinator.warmup, .failed(LiveTranscriptionController.engineLoadFailure), "test premise")

        engine.loads = true
        await turnOffAndOn(coordinator, settings)
        await waitFor(coordinator.warmup == .ready)

        XCTAssertEqual(coordinator.warmup, .ready)
        XCTAssertEqual(engine.loadCount, 2)
    }

    func testAnEngineChangedDuringTheLoadLoadsTheNewOneAndNeitherTwice() async throws {
        let parakeet = WarmupTestEngine(gated: true)
        let whisperKit = WarmupTestEngine()
        let (coordinator, settings) = try makeCoordinator { $0 == .parakeet ? parakeet : whisperKit }
        await waitFor(parakeet.gate.hasWaiter)

        await waitForNextController { settings.transcriptionEngine = .whisperKit }
        parakeet.gate.open()
        await waitFor(coordinator.warmup == .ready)
        XCTAssertEqual(coordinator.warmup, .ready)
        XCTAssertEqual([parakeet.loadCount, whisperKit.loadCount], [1, 1])

        await waitForNextController { settings.transcriptionEngine = .parakeet }
        await waitFor(coordinator.warmup == .ready)
        XCTAssertEqual(coordinator.warmup, .ready)
        XCTAssertEqual([parakeet.loadCount, whisperKit.loadCount], [1, 1], "switching back must not rebuild the loaded model")
    }

    /// A job or "Load Model" in Settings loads outside the warm-up queue.
    func testALoadAlreadyRunningIsJoined() async throws {
        let engine = WhisperKitEngine()
        let model = try await CountedWhisperModel()
        model.gate = MainActorGate()
        engine.installModelSourceForTesting(model.source)
        let load = Task { await engine.loadModel() }
        await waitFor(model.gate?.hasWaiter == true)
        XCTAssertEqual(engine.modelState, .loading, "test premise")
        let controller = makeController(engine: engine, language: "id")

        let prepare = Task { await controller.prepare() }
        await waitFor(controller.prepareStep == "engine load")
        XCTAssertEqual(controller.prepareStep, "engine load", "test premise: the captions want the model meanwhile")
        model.gate?.open()
        await load.value
        await prepare.value

        XCTAssertEqual(model.builds, 1)
        XCTAssertNil(controller.prepareFailure)
    }

    // MARK: - The whole app with a real engine

    private func makeApp(settings: AppSettings, model: CountedWhisperModel) throws -> AppState {
        settings.transcriptionEngine = .whisperKit
        settings.whisperLanguage = "id"
        let app = try AppState(
            pipelineEnvironment: makeIsolatedPipelineEnvironment(),
            settings: settings,
        ) { engine, captions, language, _ in
            self.makeController(engine: engine, language: language, captions: captions)
        }
        app.engines.whisperKit.installModelSourceForTesting(model.source)
        return app
    }

    /// With idle unloading on, the default: a model loaded by hand, and one the
    /// captions keep through a language change.
    func testCaptionsTakeALoadedModelWithIdleUnloadingOn() async throws {
        let settings = try makeIsolatedSettings()
        XCTAssertTrue(settings.unloadModelsWhenIdle, "test premise: the default")
        let model = try await CountedWhisperModel()
        let app = try makeApp(settings: settings, model: model)
        await app.engines.whisperKit.loadModel()

        await waitForNextController { settings.liveTranscriptionEnabled = true }
        await waitFor(app.liveTranscription.warmup == .ready)
        XCTAssertEqual(app.liveTranscription.warmup, .ready)
        XCTAssertEqual(model.builds, 1, "captions turned on")

        await waitForNextController { settings.whisperLanguage = "ms" }
        await waitFor(app.liveTranscription.warmup == .ready)
        XCTAssertEqual(app.liveTranscription.warmup, .ready)
        XCTAssertEqual(model.builds, 1, "language changed")
    }

    /// With idle unloading on and no job running, turning captions off gives up the
    /// load, so turning them on needs a second one.
    func testCaptionsTurnedOffDuringTheLoadRecoverFromTheRelease() async throws {
        let settings = try makeIsolatedSettings()
        settings.liveTranscriptionEnabled = true
        let model = try await CountedWhisperModel()
        let gate = MainActorGate()
        model.gate = gate
        let app = try makeApp(settings: settings, model: model)
        let engine = app.engines.whisperKit
        await waitFor(gate.hasWaiter)
        let generation = engine.modelGeneration

        settings.liveTranscriptionEnabled = false
        await waitFor(engine.modelGeneration > generation)
        XCTAssertGreaterThan(engine.modelGeneration, generation, "test premise: the load was released")
        await waitForNextController { settings.liveTranscriptionEnabled = true }
        gate.open()
        await waitFor(app.liveTranscription.warmup == .ready)

        XCTAssertEqual(app.liveTranscription.warmup, .ready)
        XCTAssertEqual(engine.modelState, .loaded)
        XCTAssertEqual(model.builds, 2)
    }

    func testTheAppBuildsTheModelOnceForPreloadAndCaptions() async throws {
        let settings = try makeIsolatedSettings()
        settings.unloadModelsWhenIdle = false
        settings.liveTranscriptionEnabled = true
        // Built first: the source must be in place before prepare() can run.
        let model = try await CountedWhisperModel()
        let app = try makeApp(settings: settings, model: model)
        await app.engines.preloadActiveModel()
        await waitFor(app.liveTranscription.warmup == .ready)
        XCTAssertEqual(app.liveTranscription.warmup, .ready)

        // Whichever of the two came first above, this controller finds the model loaded.
        await turnOffAndOn(app.liveTranscription, settings)
        await waitFor(app.liveTranscription.warmup == .ready)

        XCTAssertEqual(app.liveTranscription.warmup, .ready)
        XCTAssertEqual(model.builds, 1)
    }
}

/// A WhisperKit model that is on disk and loads nothing; counts how often it is built.
@MainActor
private final class CountedWhisperModel {
    private(set) var builds = 0
    var gate: MainActorGate?
    private let pipe: WhisperKit

    init() async throws {
        pipe = try await WhisperKit(WhisperKitConfig(verbose: false, load: false, download: false))
    }

    var source: WhisperKitModelSource {
        WhisperKitModelSource(
            locateLocal: { _ in URL(fileURLWithPath: "/unused-model") },
            download: { _, _ in throw URLError(.notConnectedToInternet) },
            makePipe: { [self, pipe] _, _ in
                await build()
                return pipe
            },
        )
    }

    private func build() async {
        builds += 1
        await gate?.wait()
    }
}
