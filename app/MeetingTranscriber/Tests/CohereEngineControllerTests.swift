@testable import Core
import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import WhisperKit
import XCTest

/// `EngineController` with a third engine: Cohere gets its settings, is the
/// active engine when chosen, takes part in the launch download, and is
/// released like the other two when it is not the selected engine. The
/// behaviour for WhisperKit and Parakeet is held by their own tests
/// (`IdleModelLifecycleTests`, `LaunchModelDownloadTests`,
/// `EngineSettingsRuntimeSyncTests`), which run unchanged.
///
/// Every test that could reach a Cohere load or download installs a seam
/// first: the real one fetches gigabytes.
@MainActor
final class CohereEngineControllerTests: XCTestCase {
    // MARK: - Settings reach the engine

    func testTheVariantAndLanguageReachTheEngineAtInit() throws {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = .cohere
        settings.cohereModel = .full
        settings.cohereLanguage = "nl"

        let engines = EngineController(settings: settings)

        XCTAssertEqual(engines.cohereEngine.variant, .full)
        XCTAssertEqual(engines.cohereEngine.language, "nl")
    }

    func testAnUnsupportedStoredLanguageReachesTheEngineAsDetection() throws {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = .cohere
        settings.cohereLanguage = "sv"

        let engines = EngineController(settings: settings)

        XCTAssertNil(engines.cohereEngine.language)
    }

    /// The controller observes the Cohere settings, so a change in the pane
    /// reaches the engine without a restart.
    func testSettingChangesReachTheEngineAtRuntime() async throws {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = .cohere
        settings.cohereLanguage = ""
        let engines = EngineController(settings: settings)
        XCTAssertNil(engines.cohereEngine.language)

        settings.cohereLanguage = "ja"
        await waitFor(engines.cohereEngine.language == "ja")
        XCTAssertEqual(engines.cohereEngine.language, "ja")

        settings.cohereModel = .full
        await waitFor(engines.cohereEngine.variant == .full)
        XCTAssertEqual(engines.cohereEngine.variant, .full)
    }

    func testCohereIsTheActiveEngineWhenChosen() throws {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = .cohere
        let engines = EngineController(settings: settings)

        XCTAssertIdentical(engines.activeTranscriptionEngine as AnyObject, engines.cohereEngine)
    }

    // MARK: - Launch download

    /// With idle unloading on (the default), launch fetches a missing Cohere
    /// model and keeps nothing loaded, as for the other engines.
    func testTheLaunchDownloadFetchesAMissingCohereModelWithoutLoadingIt() async throws {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = .cohere
        let engines = EngineController(settings: settings)
        var downloads = 0
        engines.cohereEngine.installModelDownloadForTesting(onDisk: false) { _ in downloads += 1 }

        await engines.preloadActiveModel()

        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(engines.cohereEngine.modelState, .unloaded)
    }

    // MARK: - Release of the engines not selected

    /// Switching away from Cohere drops its model, as switching between the
    /// other two drops theirs.
    func testSwitchingAwayFromCohereReleasesItsModel() async throws {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = .cohere
        let engines = EngineController(settings: settings)
        engines.cohereEngine.installModelLoadForTesting { _ in }
        await engines.cohereEngine.loadModel()
        XCTAssertEqual(engines.cohereEngine.modelState, .loaded)

        settings.transcriptionEngine = .parakeet
        engines.syncEngineSettings()

        XCTAssertEqual(engines.cohereEngine.modelState, .unloaded)
    }

    /// Switching to Cohere drops whichever of the other two held a model; the
    /// release goes to every engine but the selected one.
    func testSwitchingToCohereReleasesTheEngineThatWasActive() async throws {
        for previous in [TranscriptionEngineSetting.whisperKit, .parakeet] {
            let settings = try makeIsolatedSettings()
            settings.transcriptionEngine = previous
            let engines = EngineController(settings: settings)
            switch previous {
            case .whisperKit:
                let pipe = try await WhisperKit(WhisperKitConfig(verbose: false, load: false, download: false))
                engines.whisperKit.installModelSourceForTesting(WhisperKitModelSource(
                    locateLocal: { _ in URL(fileURLWithPath: "/unused-model") },
                    download: { _, _ in throw URLError(.notConnectedToInternet) },
                    makePipe: { _, _ in pipe },
                ))

            case .parakeet:
                engines.parakeetEngine.installModelManagerForTesting { AsrManager(config: .default) }

            case .cohere:
                XCTFail("not a previous engine here")
            }
            await engines.activeTranscriptionEngine.loadModel()
            XCTAssertEqual(engines.activeTranscriptionEngine.modelState, .loaded, "\(previous)")

            settings.transcriptionEngine = .cohere
            engines.syncEngineSettings()

            XCTAssertEqual(engines.whisperKit.modelState, .unloaded, "\(previous)")
            XCTAssertEqual(engines.parakeetEngine.modelState, .unloaded, "\(previous)")
        }
    }

    /// A Cohere load that lands after the switch away (a job's late load) is
    /// noticed through the observed model states and released.
    func testALateCohereLoadAfterTheSwitchIsReleased() async throws {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = .parakeet
        let engines = EngineController(settings: settings)
        engines.cohereEngine.installModelLoadForTesting { _ in }

        await engines.cohereEngine.loadModel()

        await waitFor(engines.cohereEngine.modelState == .unloaded)
        XCTAssertEqual(engines.cohereEngine.modelState, .unloaded)
    }

    /// Idle unloading off keeps the inactive model, for Cohere as for the others.
    func testWithIdleUnloadingOffSwitchingAwayKeepsTheCohereModel() async throws {
        let settings = try makeIsolatedSettings()
        settings.unloadModelsWhenIdle = false
        settings.transcriptionEngine = .cohere
        let engines = EngineController(settings: settings)
        engines.cohereEngine.installModelLoadForTesting { _ in }
        await engines.cohereEngine.loadModel()

        settings.transcriptionEngine = .whisperKit
        engines.syncEngineSettings()

        XCTAssertEqual(engines.cohereEngine.modelState, .loaded)
    }

    // MARK: - Captions

    /// Cohere has no re-transcribe hook, so auto-detect captions are off, and
    /// a set language still streams through its own caption model, never
    /// through Cohere. `CaptionsSettingsView.captionStrategy` reads the
    /// same settings the coordinator gets in `AppState`.
    func testCaptionsNeverRouteToCohere() throws {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = .cohere

        settings.cohereLanguage = ""
        XCTAssertEqual(CaptionsSettingsView.captionStrategy(for: settings), LiveCaptionsGate.Strategy.none)
        settings.cohereLanguage = "en"
        XCTAssertEqual(CaptionsSettingsView.captionStrategy(for: settings), .englishStreaming)
        settings.cohereLanguage = "de"
        XCTAssertEqual(CaptionsSettingsView.captionStrategy(for: settings), .nemotronStreaming)
    }
}
