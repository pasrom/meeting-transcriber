@testable import Core
import FluidAudio
import os
@testable import SpeechProcessing
import XCTest

/// `ParakeetEngine` around a checkpoint switch, with the FluidAudio calls
/// replaced: which checkpoint each of them is handed, and what a switch does to
/// a decode, a load and a launch download in flight.
@MainActor
final class ParakeetCheckpointEngineTests: XCTestCase {
    private let gate = MainActorGate()
    private var loaded: [AsrModelVersion] = []
    private var downloaded: [AsrModelVersion] = []
    private var lookedFor: [AsrModelVersion] = []

    /// Records the version every FluidAudio call gets. The first load waits for `beforeLoad`.
    private func recordingEngine(beforeLoad: @escaping @MainActor () async -> Void = {}) -> ParakeetEngine {
        let engine = ParakeetEngine()
        engine.installModelSourceForTesting(ParakeetModelSource(
            isOnDisk: { [self] version in
                lookedFor.append(version)
                return false
            },
            download: { [self] version, _ in downloaded.append(version) },
            load: { [self] version, _, _ in
                loaded.append(version)
                await beforeLoad()
                return AsrManager(config: .default)
            },
        ))
        return engine
    }

    private let audio = URL(fileURLWithPath: "/dev/null")

    // MARK: - The version FluidAudio is handed

    func testThePickedCheckpointIsTheOneFluidAudioLoads() async {
        for (setting, version) in [(ParakeetModelSetting.v3, AsrModelVersion.v3), (.ultra, .ultra)] {
            loaded = []
            let engine = recordingEngine()
            engine.applyModelVersion(setting)

            await engine.loadModel()

            XCTAssertEqual(loaded, [version])
        }
    }

    func testThePickedCheckpointIsTheOneLookedForAndDownloadedAtLaunch() async {
        for (setting, version) in [(ParakeetModelSetting.v3, AsrModelVersion.v3), (.ultra, .ultra)] {
            lookedFor = []
            downloaded = []
            let engine = recordingEngine()
            engine.applyModelVersion(setting)

            await engine.downloadModelIfMissing()

            XCTAssertEqual(lookedFor, [version])
            XCTAssertEqual(downloaded, [version])
        }
    }

    // MARK: - Decodes

    /// A caption chunk counts as a decode like a queue job.
    func testASwitchDuringACaptionChunkKeepsTheModelUntilItEnds() async {
        let engine = recordingEngine()
        engine.installSampleTranscriptionForTesting { [self] _ in
            await gate.wait()
            return Self.result
        }
        let chunk = Task { @MainActor in await outcome { _ = try await engine.transcribeSamples([]) } }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)

        engine.applyModelVersion(.ultra)
        XCTAssertEqual(engine.modelState, .loaded, "the model was released under a running chunk")
        XCTAssertEqual(engine.modelVersion, .v3)
        gate.open()
        let chunkOutcome = await value(of: chunk)

        XCTAssertEqual(chunkOutcome, "returned")
        XCTAssertEqual(engine.modelVersion, .ultra)
        XCTAssertEqual(engine.modelState, .unloaded)
    }

    /// A decode that throws ends like any other; counted as still running, it
    /// would hold every later switch until the app is relaunched.
    func testADecodeThatFailsDoesNotHoldLaterSwitches() async {
        struct DecodeFailed: Error {}
        let engine = recordingEngine()
        engine.installTranscriptionForTesting(
            file: { _, _ in throw DecodeFailed() },
            samples: { _ in throw DecodeFailed() },
        )
        _ = try? await engine.transcribeSegments(audioPath: audio)
        _ = try? await engine.transcribeSamples([])

        engine.applyModelVersion(.ultra)

        XCTAssertEqual(engine.modelVersion, .ultra)
    }

    /// The Settings line and the controller observe `modelVersion`. Captions decode
    /// a chunk every few seconds, and none of them may redraw or re-sync anything.
    func testADecodeDoesNotInvalidateObserversOfTheCheckpoint() async throws {
        let engine = recordingEngine()
        engine.installSampleTranscriptionForTesting { _ in Self.result }
        let changes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = engine.modelVersion } onChange: { changes.withLock { $0 += 1 } }

        _ = try await engine.transcribeSamples([])
        XCTAssertEqual(changes.withLock { $0 }, 0)

        engine.applyModelVersion(.ultra)
        XCTAssertEqual(changes.withLock { $0 }, 1)
    }

    // MARK: - Loads in flight

    /// A preload or a caption warm-up is no decode, so the switch does not wait
    /// for it. Its caller still wants a model and gets the new one.
    func testAPreloadInFlightMovesOnToTheNewCheckpoint() async {
        let engine = recordingEngine { [self] in await gate.wait() }
        let preload = Task { @MainActor in await engine.loadModel() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)

        engine.applyModelVersion(.ultra)
        gate.open()
        await preload.value

        XCTAssertEqual(loaded, [.v3, .ultra])
        XCTAssertEqual(engine.modelState, .loaded)
    }

    func testAPlainReleaseAfterASwitchStillEndsThePreload() async {
        let engine = recordingEngine { [self] in await gate.wait() }
        let preload = Task { @MainActor in await engine.loadModel() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)

        engine.applyModelVersion(.ultra)
        engine.releaseModel()
        gate.open()
        await preload.value

        XCTAssertEqual(loaded, [.v3])
        XCTAssertEqual(engine.modelState, .unloaded)
    }

    /// The released load still reports its files as fetched. Taken for a wanted
    /// load, it would be moved on by the switch and stay in memory.
    func testASwitchAfterAReleaseDoesNotReviveTheReleasedLoad() async {
        let fetched = MainActorGate()
        let engine = ParakeetEngine()
        engine.installModelSourceForTesting(ParakeetModelSource(
            isOnDisk: { _ in true },
            download: { _, _ in },
            load: { [self] version, _, onFetched in
                loaded.append(version)
                await gate.wait()
                onFetched()
                await fetched.wait()
                return AsrManager(config: .default)
            },
        ))
        let preload = Task { @MainActor in await engine.loadModel() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)

        engine.releaseModel()
        gate.open()
        await waitFor(fetched.hasWaiter, timeout: regressionCeiling)
        engine.applyModelVersion(.ultra)
        fetched.open()
        await preload.value

        XCTAssertEqual(loaded, [.v3])
        XCTAssertEqual(engine.modelState, .unloaded)
    }

    // MARK: - Launch download

    /// The status and progress shown belong to the checkpoint picked now.
    func testALaunchDownloadOfTheOtherCheckpointIsNotShownAsThePickedOne() async throws {
        let engine = ParakeetEngine()
        var report: (@MainActor (Double) -> Void)?
        engine.installModelDownloadForTesting(onDisk: false) { [self] progress in
            report = progress
            await gate.wait()
        }
        let download = Task { await engine.downloadModelIfMissing() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)
        let progress = try XCTUnwrap(report)
        progress(0.25)
        XCTAssertEqual(engine.modelState, .downloading)

        engine.applyModelVersion(.ultra)
        progress(0.5)
        XCTAssertEqual(engine.modelState, .unloaded, "the v3 download is shown as Ultra's")
        XCTAssertEqual(engine.downloadProgress, 0)

        engine.applyModelVersion(.v3)
        progress(0.75)
        XCTAssertEqual(engine.modelState, .downloading)
        XCTAssertEqual(engine.downloadProgress, 0.75)

        gate.open()
        await download.value
        XCTAssertEqual(engine.modelState, .unloaded)
    }

    private static let result = ASRResult(text: "hello", confidence: 1, duration: 1, processingTime: 0.01)
}
