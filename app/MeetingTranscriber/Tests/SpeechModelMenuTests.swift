import AppKit
@testable import Core
import FluidAudio
@testable import MeetingTranscriber
import os
@testable import Pipeline
@testable import SpeechProcessing
import SwiftUI
import ViewInspector
import WhisperKit
import XCTest

/// The menu's rows about the speech model: which show when, that a download's
/// reports leave SwiftUI alone, and that the percentage still reaches the row.
@MainActor
final class SpeechModelMenuTests: XCTestCase {
    /// Pauses in its download until the test lets it go on, or fail.
    private let gate = MainActorGate()
    private var failure: (any Error)?
    private var report: (@MainActor (Double) -> Void)?
    private var isOnline = true
    private var downloads = 0

    private func downloadingParakeet() -> ParakeetEngine {
        let engine = ParakeetEngine()
        engine.installModelDownloadForTesting(onDisk: false) { [self] report in
            self.report = report
            await gate.wait()
            if let failure { throw failure }
        }
        return engine
    }

    private func downloadingCohere() -> CohereEngine {
        let engine = CohereEngine(modelsRoot: FileManager.default.temporaryDirectory)
        engine.installModelDownloadForTesting(onDisk: false) { [self] report in
            self.report = report
            await gate.wait()
            if let failure { throw failure }
        }
        return engine
    }

    // MARK: - Rows

    private func makeMenu(_ engine: any TranscribingEngine, onRetry: @escaping () -> Void = {}) throws -> MenuBarView {
        try MenuBarView(
            status: nil, isWatching: false, pipelineQueue: makeIsolatedQueue(),
            onStartStop: {}, onRecordApp: {}, onRecordMicrophone: {}, noMic: false,
            manualRecordingPendingOrActive: false, onStopManualRecording: nil,
            onOpenProtocol: { _ in }, onOpenProtocolsFolder: {}, onOpenSettings: {}, onNameSpeakers: nil,
            onProcessFiles: {}, onDismissJob: { _ in }, onQuit: {},
            speechEngine: engine, onRetrySpeechModel: onRetry,
        )
    }

    private func texts(_ engine: any TranscribingEngine) throws -> [String] {
        try makeMenu(engine).inspect().findAll(ViewType.Text.self).map { try $0.string() }
    }

    private static let modelRows = [
        SpeechModelMenuStatus.downloadingTitle, SpeechModelMenuStatus.loadingTitle, SpeechModelMenuStatus.failedTitle,
    ]

    func testEachStateShowsItsOwnRowAndAReadyOrIdleModelNone() throws {
        let engine = MockEngine()
        for (state, row) in [
            (EngineModelState.downloading, SpeechModelMenuStatus.downloadingTitle),
            (.loading, SpeechModelMenuStatus.loadingTitle), (.loaded, nil), (.unloaded, nil),
        ] {
            engine.modelState = state
            let shown = try texts(engine).filter(Self.modelRows.contains)
            XCTAssertEqual(shown, row.map { [$0] } ?? [], "\(state)")
        }
    }

    func testAFailureShowsItsReasonAndARetry() throws {
        let engine = MockEngine()
        engine.modelState = .unloaded
        engine.loadFailureReason = "No network."
        var retries = 0
        let menu = try makeMenu(engine) { retries += 1 }

        let shown = try texts(engine)
        XCTAssertTrue(shown.contains(SpeechModelMenuStatus.failedTitle), "\(shown)")
        XCTAssertTrue(shown.contains("No network."), "\(shown)")
        try menu.inspect().find(viewWithAccessibilityIdentifier: A11yID.menuRetrySpeechModel).button().tap()
        XCTAssertEqual(retries, 1)
    }

    // MARK: - Redraws

    /// A report comes many times a second, and a rebuilt menu loses the
    /// highlight under the pointer.
    func testDownloadReportsDoNotInvalidateTheMenu() async throws {
        let parakeet = downloadingParakeet()
        let cohere = downloadingCohere()
        for (engine, start) in [
            (parakeet as any TranscribingEngine, { await parakeet.downloadModelIfMissing() }),
            (cohere, { await cohere.downloadModelIfMissing() }),
        ] {
            report = nil
            let download = Task { @MainActor in await start() }
            await waitFor(self.report != nil, timeout: regressionCeiling)
            let changes = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking {
                XCTAssertEqual(SpeechModelMenuStatus(engine), .downloading)
            } onChange: { changes.withLock { $0 += 1 } }

            try XCTUnwrap(report)(0.25)
            XCTAssertEqual(engine.downloadProgress, 0.25, "precondition: the report arrived")
            XCTAssertEqual(changes.withLock { $0 }, 0, "\(type(of: engine))")
            download.cancel()
        }
        gate.open()
    }

    // MARK: - The native row

    /// SwiftUI's own menu, so this also shows that the row comes out as a
    /// disabled item under the title the updater looks for.
    func testAnOpenMenuShowsTheDownloadsPercentage() async throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu needs macOS 14.4") }
        let engine = MockEngine()
        engine.modelState = .downloading
        engine.downloadProgress = 0.42
        let menu = try NSHostingMenu(rootView: makeMenu(engine))
        menu.update()
        let queue = try makeIsolatedQueue()
        let updater = MenuStageProgressUpdater()
        updater.observe(queueProvider: { queue }, engineProvider: { engine })
        XCTAssertTrue(menu.items.contains { $0.title == SpeechModelMenuStatus.downloadingTitle }, "\(menu.items.map(\.title))")

        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        defer { NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu) }
        await waitFor(menu.items.contains { $0.title.hasSuffix(" 42%") }, timeout: regressionCeiling)
        XCTAssertEqual(menu.items.filter { $0.title.hasPrefix(SpeechModelMenuStatus.downloadingTitle) }.map(\.title), [
            SpeechModelMenuStatus.downloadingText(progress: 0.42),
        ])

        engine.downloadProgress = 0.43
        await waitFor(menu.items.contains { $0.title.hasSuffix(" 43%") }, timeout: regressionCeiling)
        XCTAssertTrue(menu.items.contains { $0.title.hasSuffix(" 43%") }, "the open menu stood still")
    }

    // MARK: - Failed downloads

    /// Parakeet kept no reason at all, and Cohere's launch download none.
    func testAFailedLaunchDownloadLeavesAReasonForTheMenu() async {
        failure = URLError(.notConnectedToInternet)
        gate.open()
        let parakeet = downloadingParakeet()
        await parakeet.downloadModelIfMissing()
        let cohere = downloadingCohere()
        await cohere.downloadModelIfMissing()

        let reason = "The download from Hugging Face failed: \(URLError(.notConnectedToInternet).localizedDescription)"
        XCTAssertEqual(SpeechModelMenuStatus(parakeet), .failed(reason: reason))
        XCTAssertEqual(SpeechModelMenuStatus(cohere), .failed(reason: reason))
    }

    func testAFailedDownloadOfTheOtherModelIsNotShownForThePickedOne() async {
        failure = URLError(.timedOut)
        let parakeet = downloadingParakeet()
        let parakeetDownload = Task { await parakeet.downloadModelIfMissing() }
        let cohere = downloadingCohere()
        let cohereDownload = Task { await cohere.downloadModelIfMissing() }
        await waitFor(parakeet.modelState == .downloading && cohere.modelState == .downloading, timeout: regressionCeiling)
        parakeet.applyModelVersion(.ultra)
        cohere.applyVariant(.full)
        gate.open()
        await parakeetDownload.value
        await cohereDownload.value

        XCTAssertNil(parakeet.loadFailureReason)
        XCTAssertNil(cohere.loadFailureReason)
    }

    func testParakeetsReasonGoesWithTheNextLoadAndWithTheCheckpoint() async {
        let engine = ParakeetEngine()
        engine.installModelManagerForTesting { nil }
        await engine.loadModel()
        XCTAssertNotNil(engine.loadFailureReason)
        engine.applyModelVersion(.ultra)
        XCTAssertNil(engine.loadFailureReason, "the reason belongs to the other checkpoint")

        await engine.loadModel()
        XCTAssertNotNil(engine.loadFailureReason)
        engine.installModelManagerForTesting { AsrManager(config: .default) }
        await engine.loadModel()
        XCTAssertNil(engine.loadFailureReason)
    }

    func testParakeetsReasonNamesNoFolder() {
        let folder = URL(fileURLWithPath: "/Users/alice/Library/Application Support/FluidAudio/Models")
        for error in [AsrModelsError.modelNotFound("Encoder", folder), .loadingFailed(folder.path)] {
            XCTAssertEqual(ParakeetLoadFailureReason.describe(error), "Parakeet could not load the model files.")
        }
    }

    // MARK: - Retry

    private func whisperSource(_ downloads: @escaping @MainActor () async throws -> URL) async throws -> WhisperKitModelSource {
        let pipe = try await WhisperKit(WhisperKitConfig(verbose: false, load: false, download: false))
        return WhisperKitModelSource(locateLocal: { _ in nil }, download: { _, _ in try await downloads() }, makePipe: { _, _ in pipe })
    }

    func testARetryFetchesTheModelAndKeepsItOnlyAsTheSettingAsks() async throws {
        for unloadsWhenIdle in [true, false] {
            let settings = try makeIsolatedSettings()
            settings.unloadModelsWhenIdle = unloadsWhenIdle
            let engines = EngineController(settings: settings)
            isOnline = false
            try await engines.whisperKit.installModelSourceForTesting(whisperSource {
                guard self.isOnline else { throw URLError(.notConnectedToInternet) }
                self.downloads += 1
                return URL(fileURLWithPath: "/unused-model")
            })
            await engines.preloadActiveModel()
            XCTAssertNotNil(SpeechModelMenuStatus(engines.whisperKit), "precondition: the launch failed")

            isOnline = true
            await engines.retryModelLoad()

            XCTAssertNil(SpeechModelMenuStatus(engines.whisperKit))
            XCTAssertEqual(engines.whisperKit.modelState, unloadsWhenIdle ? .unloaded : .loaded)

            // A second click on a menu drawn before the first one's load ended.
            let fetched = downloads
            await engines.retryModelLoad()
            XCTAssertEqual(downloads, fetched)
        }
    }

    /// Through `AppState`, as the scene wires it: the retry reaches the picked
    /// engine, and its download's percentage the open menu.
    func testTheAppsRetryShowsItsDownloadInTheMenu() async throws {
        let state = try makeIsolatedAppState(initialQueue: makeIsolatedQueue())
        state.settings.transcriptionEngine = .parakeet
        let engine = state.engines.parakeetEngine
        engine.installModelSourceForTesting(ParakeetModelSource(
            isOnDisk: { _ in false },
            download: { _, _ in throw URLError(.timedOut) },
            load: { [self] _, progress, _ in
                progress(0.42)
                await gate.wait()
                return AsrManager(config: .default)
            },
        ))
        await engine.downloadModelIfMissing()
        XCTAssertNotNil(SpeechModelMenuStatus(engine), "precondition: the launch download failed")
        let updater = state.makeMenuProgressUpdater()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let row = menu.addItem(withTitle: SpeechModelMenuStatus.downloadingTitle, action: nil, keyEquivalent: "")
        row.isEnabled = false

        state.retrySpeechModel()
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        await waitFor(row.title.hasSuffix(" 42%"), timeout: regressionCeiling)
        XCTAssertEqual(row.title, SpeechModelMenuStatus.downloadingText(progress: 0.42))
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        gate.open()
        await waitFor(engine.modelState == .loaded || engine.modelState == .unloaded, timeout: regressionCeiling)
        withExtendedLifetime(updater) {}
    }

    /// The menu may still offer the retry while a job's load is already running.
    func testARetryOfAModelLoadedMeanwhileDoesNothing() async throws {
        let engines = try EngineController(settings: makeIsolatedSettings())
        try await engines.whisperKit.installModelSourceForTesting(whisperSource {
            self.downloads += 1
            return URL(fileURLWithPath: "/unused-model")
        })
        await engines.whisperKit.loadModel()

        await engines.retryModelLoad()

        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(engines.whisperKit.modelState, .loaded)
    }

    // MARK: - Parakeet's reports

    func testOnlyTheDownloadCountsTowardsTheFraction() {
        for (phase, fraction, expected) in [
            (DownloadPhase.listing, 0, nil),
            (.downloading(completedFiles: 1, totalFiles: 4), 0.25, 0.5),
            (.downloading(completedFiles: 4, totalFiles: 4), 0.5, 1),
            (.downloading(completedFiles: 0, totalFiles: 0), 0.5, nil),
            (.compiling(modelName: "Encoder.mlmodelc"), 0.5, 1),
        ] as [(DownloadPhase, Double, Double?)] {
            XCTAssertEqual(
                ParakeetModelSource.fetchedFraction(DownloadProgress(fractionCompleted: fraction, phase: phase)), expected, "\(phase)",
            )
        }
    }

    /// Parakeet called every load a download, one from disk included.
    func testParakeetSaysDownloadingOnlyWhileFilesAreFetched() async {
        for onDisk in [true, false] {
            let gate = MainActorGate()
            let engine = ParakeetEngine()
            engine.installModelSourceForTesting(ParakeetModelSource(
                isOnDisk: { _ in onDisk },
                download: { _, _ in },
                load: { [self] _, progress, _ in
                    self.report = progress
                    await gate.wait()
                    return AsrManager(config: .default)
                },
            ))
            let load = Task { await engine.loadModel() }
            await waitFor(gate.hasWaiter, timeout: regressionCeiling)
            XCTAssertEqual(engine.modelState, onDisk ? .loading : .downloading)

            report?(0.5)
            XCTAssertEqual(engine.modelState, .downloading, "files are fetched after all")
            XCTAssertEqual(engine.downloadProgress, 0.5)
            report?(1)
            XCTAssertEqual(engine.modelState, .loading, "all files are here")

            gate.open()
            await load.value
            report?(0.7)
            XCTAssertEqual(engine.modelState, .loaded, "a late report turned the state back")
        }
    }
}
