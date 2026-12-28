@testable import Audio
import AudioTapLib
@testable import Core
import FluidAudio
@testable import MeetingTranscriber
import Observation
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// `EngineController` holding a Parakeet checkpoint switch until nothing uses
/// the engine, driven through a real queue job, the recording probe and a real
/// `AppState`. Loads and decodes are replaced; nothing is downloaded.
@MainActor
final class ParakeetCheckpointHoldTests: XCTestCase {
    private struct DownloadFailed: Error {}

    private let firstDecode = MainActorGate()
    private var loaded: [AsrModelVersion] = []
    private var decodedOn: [ParakeetModelSetting] = []

    /// The first decode parks on `firstDecode`; Ultra's load fails when `ultraFails`.
    private func install(on engine: ParakeetEngine, ultraFails: Bool = false) {
        engine.installModelSourceForTesting(ParakeetModelSource(
            isOnDisk: { _ in true },
            download: { _, _ in },
            load: { [self] version, _, _ in
                loaded.append(version)
                if ultraFails, version == .ultra { throw DownloadFailed() }
                return AsrManager(config: .default)
            },
        ))
        engine.installFileTranscriptionForTesting { [self, weak engine] _, _ in
            if let engine { decodedOn.append(engine.modelVersion) }
            await firstDecode.wait()
            return ASRResult(text: "hello there", confidence: 1, duration: 5, processingTime: 0.01)
        }
    }

    private func parakeetSettings() throws -> AppSettings {
        let settings = try makeIsolatedSettings()
        settings.transcriptionEngine = .parakeet
        return settings
    }

    /// The controller reacts one main-actor turn after a change; this waits a few.
    private func letObserversRun() async {
        for _ in 0 ..< 20 {
            await Task.yield()
        }
    }

    // MARK: - Jobs

    /// A two-track job decodes twice. Ultra picked during the first decode used
    /// to load for the second, and when that failed the job lost its finished
    /// track with it.
    func testATwoTrackJobFinishesOnTheCheckpointItStartedWith() async throws {
        let settings = try parakeetSettings()
        let engines = EngineController(settings: settings)
        install(on: engines.parakeetEngine, ultraFails: true)
        let dir = try makeTempDirectory(prefix: "checkpoint_hold")
        let queue = PipelineQueue(
            engine: engines.parakeetEngine,
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: dir,
            logDir: dir,
            stagingDir: dir.appendingPathComponent("staging"),
            diarizeEnabled: false,
            echoDedupEnabled: switchedOff,
        )
        engines.activateModelLifetime(queue: { queue }, isRecording: { false })
        let tracks = try EchoTestAudio.writeTrackPair(into: dir)
        queue.enqueue(PipelineJob(
            meetingTitle: "Call", appName: "File", mixPath: nil, appPath: tracks.app, micPath: tracks.mic, micDelay: 0,
        ))
        await waitFor(firstDecode.hasWaiter, timeout: regressionCeiling)

        settings.parakeetModel = .ultra
        await letObserversRun()
        XCTAssertEqual(engines.parakeetEngine.modelVersion, .v3)
        firstDecode.open()
        await queue.awaitProcessing()

        XCTAssertEqual(queue.jobs.first?.state, .done, "error: \(queue.jobs.first?.error ?? "none")")
        XCTAssertEqual(decodedOn, [.v3, .v3], "the two tracks were decoded on different checkpoints")
        XCTAssertEqual(loaded, [.v3])
        await waitFor(engines.parakeetEngine.modelVersion == .ultra)
        XCTAssertEqual(engines.parakeetEngine.modelVersion, .ultra, "the switch was not applied once the queue was idle")
    }

    // MARK: - Recordings and captions

    func testASwitchDuringARecordingWaitsForItsEnd() async throws {
        let settings = try parakeetSettings()
        let engines = EngineController(settings: settings)
        install(on: engines.parakeetEngine)
        let probe = CheckpointHoldProbe()
        probe.recording = true
        engines.activateModelLifetime(queue: { nil }, isRecording: { probe.recording })

        settings.parakeetModel = .ultra
        await letObserversRun()
        XCTAssertEqual(engines.parakeetEngine.modelVersion, .v3)

        probe.recording = false
        await waitFor(engines.parakeetEngine.modelVersion == .ultra)
        XCTAssertEqual(engines.parakeetEngine.modelVersion, .ultra)
    }

    /// After Stop Watching the loop is gone and the recording is mixed before its
    /// job exists; a caption flush outlives the recording the same way. An idle
    /// watch loop is unfinished work too, but has nothing to decode.
    func testWhatIsLeftOfAStoppedRecordingHoldsTheSwitch() async throws {
        for (leftover, held) in [("mix", true), ("caption flush", true), ("idle watching", false)] {
            let state = try AppState(pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: parakeetSettings())
            let engine = state.engines.parakeetEngine
            install(on: engine)
            let mixed = MainActorGate()
            if leftover == "caption flush" {
                state.watching.captionFlushesInFlight = 1
            } else {
                _ = state.watching.unfinishedRecordingWork.track { await mixed.wait() }
                await waitFor(mixed.hasWaiter, timeout: regressionCeiling)
            }
            if leftover == "idle watching" { state.watching.watchLoop = makeTestWatchLoop().0 }

            state.settings.parakeetModel = .ultra
            await letObserversRun()
            XCTAssertEqual(engine.modelVersion, held ? .v3 : .ultra, leftover)
            #if !APPSTORE
                let snapshot = state.rpcStateSnapshot()
                XCTAssertEqual(snapshot.engines.parakeet.model, held ? "v3" : "ultra", leftover)
                XCTAssertEqual(snapshot.settings.transcription.parakeetModel, "ultra", leftover)
            #endif

            state.watching.captionFlushesInFlight = 0
            mixed.open()
            await waitFor(engine.modelVersion == .ultra)
            XCTAssertEqual(engine.modelVersion, .ultra, leftover)
        }
    }

    /// The captions were warmed up on the released model. Left unloaded, the
    /// next recording's first caption would download the new one in the meeting.
    func testASwitchLoadsTheNewCheckpointForWarmedUpCaptions() async throws {
        for captions in [true, false] {
            loaded = []
            let settings = try parakeetSettings()
            let engines = EngineController(settings: settings)
            install(on: engines.parakeetEngine)
            engines.activateModelLifetime(queue: { nil }, isRecording: { false }, captionsUseEngine: { captions })
            await engines.parakeetEngine.loadModel()

            settings.parakeetModel = .ultra
            await waitFor(engines.parakeetEngine.modelVersion == .ultra)
            if captions { await waitFor(engines.parakeetEngine.modelState == .loaded) }
            await letObserversRun()

            XCTAssertEqual(loaded, captions ? [.v3, .ultra] : [.v3], "captions on the engine: \(captions)")
        }
    }

    /// Launch warms the captions up itself. Ultra stored from an earlier run is no
    /// switch, and a reload for it would load the model a second time.
    func testAStoredChoiceAtLaunchIsNoSwitch() async throws {
        let settings = try parakeetSettings()
        settings.parakeetModel = .ultra
        let engines = EngineController(settings: settings)
        install(on: engines.parakeetEngine)
        engines.activateModelLifetime(queue: { nil }, isRecording: { false }, captionsUseEngine: { true })
        await letObserversRun()
        XCTAssertEqual(engines.parakeetEngine.modelVersion, .ultra)
        XCTAssertEqual(loaded, [], "launch was taken for a switch")

        settings.parakeetModel = .v3
        await waitFor(engines.parakeetEngine.modelState == .loaded)
        XCTAssertEqual(loaded, [.v3])
    }

    /// A decode the controller does not count as busy holds the switch inside the
    /// engine, which takes it when that decode ends, not when the setting changed.
    func testASwitchTheEngineTakesLaterStillLoadsTheNewCheckpointForCaptions() async throws {
        let settings = try parakeetSettings()
        let engines = EngineController(settings: settings)
        let engine = engines.parakeetEngine
        install(on: engine)
        engines.activateModelLifetime(queue: { nil }, isRecording: { false }, captionsUseEngine: { true })
        let decode = Task { @MainActor in
            await outcome { _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/dev/null")) }
        }
        await waitFor(firstDecode.hasWaiter, timeout: regressionCeiling)
        settings.parakeetModel = .ultra
        await letObserversRun()
        XCTAssertEqual(engine.modelVersion, .v3, "test premise: held by the decode")

        firstDecode.open()
        let decodeOutcome = await value(of: decode)
        await waitFor(engine.modelState == .loaded)

        XCTAssertEqual(decodeOutcome, "returned")
        XCTAssertEqual(loaded, [.v3, .ultra])
    }

    /// Standalone captions queue no job and are no recording, so only their own
    /// capture says they decode. English ones run on another model and hold nothing.
    func testStandaloneCaptionsHoldTheSwitchOnlyWhileTheyRunOnTheEngine() async throws {
        for (language, held) in [("bs", true), ("en", false)] {
            let settings = try parakeetSettings()
            settings.parakeetLanguage = language
            settings.standaloneCaptionsAppBundleID = "com.example.app"
            let state = try AppState(
                pipelineEnvironment: makeIsolatedPipelineEnvironment(),
                settings: settings,
                liveControllerFactory: engineCaptionsFactory(),
                standaloneCapture: StandaloneCaptureHooks(
                    makeSession: { _ in FakeLiveCaptureSession() },
                    resolveAppPIDs: { _ in ChromiumHelperFilter.Selection(kept: [100]) },
                    ensureMicAccess: { true },
                ),
            )
            let engine = state.engines.parakeetEngine
            install(on: engine)
            state.standaloneCaptions.setEnabled(true)
            await state.standaloneCaptions.settled()
            await waitFor(state.liveTranscription.warmup == .ready)
            XCTAssertTrue(state.standaloneCaptions.isCapturing, "test premise, \(language)")
            XCTAssertEqual(state.liveTranscription.captionsUseEngine, held, "test premise, \(language)")

            settings.parakeetModel = .ultra
            await letObserversRun()
            XCTAssertEqual(engine.modelVersion, held ? .v3 : .ultra, language)

            state.standaloneCaptions.setEnabled(false)
            await state.standaloneCaptions.settled()
            await waitFor(engine.modelVersion == .ultra)
            XCTAssertEqual(engine.modelVersion, .ultra, language)
        }
    }

    /// Captions on the shared engine, or on a fake EOU session for English.
    private func engineCaptionsFactory() -> LiveTranscriptionCoordinator.ControllerFactory {
        { engine, captions, language, verbose in
            LiveTranscriptionController(
                engine: engine,
                vad: FluidVAD(threshold: 0.5),
                captions: captions,
                speakerMatcher: FakeLiveSpeakerMatcher(),
                engineLanguage: language,
                eouSessionFactory: { MockEouManager() },
                verboseDiagnostics: verbose,
            )
        }
    }
}

@MainActor
@Observable
private final class CheckpointHoldProbe {
    var recording = false
}
