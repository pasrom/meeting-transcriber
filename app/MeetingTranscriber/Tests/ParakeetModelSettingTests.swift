@testable import Core
import FluidAudio
@testable import MeetingTranscriber
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// The Parakeet checkpoint choice (v3 / Ultra), layer by layer: the stored
/// setting, the engine's reaction to a switch, the settings → engine sync, and
/// the Settings picker. Which version FluidAudio is handed is in
/// `ParakeetCheckpointEngineTests`.
@MainActor
final class ParakeetModelSettingTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var suiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "ParakeetModelSettingTests-\(getpid())-\(UUID().uuidString)"
        defaults = try XCTUnwrap(DefaultsSuite.open(suiteName))
    }

    override func tearDown() async throws {
        DefaultsSuite.remove(suiteName)
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    // MARK: - Setting

    func testDefaultsToV3SoNothingChangesForExistingUsers() {
        XCTAssertEqual(AppSettings(defaults: defaults).parakeetModel, .v3)
    }

    func testChoiceIsStoredAndReadBack() {
        let settings = AppSettings(defaults: defaults)
        settings.parakeetModel = .ultra

        XCTAssertEqual(defaults.string(forKey: "parakeetModel"), "ultra")
        XCTAssertEqual(AppSettings(defaults: defaults).parakeetModel, .ultra)
    }

    func testAnUnknownStoredValueFallsBackToV3() {
        defaults.set("phonon9", forKey: "parakeetModel")
        XCTAssertEqual(AppSettings(defaults: defaults).parakeetModel, .v3)
    }

    // MARK: - Engine

    private func loadedEngine() async -> ParakeetEngine {
        let engine = ParakeetEngine()
        engine.installModelManagerForTesting { AsrManager(config: .default) }
        await engine.loadModel()
        return engine
    }

    func testSwitchingReleasesTheLoadedModelOfTheOtherCheckpoint() async {
        let engine = await loadedEngine()
        XCTAssertEqual(engine.modelState, .loaded)

        engine.applyModelVersion(.ultra)

        XCTAssertEqual(engine.modelVersion, .ultra)
        XCTAssertEqual(engine.modelState, .unloaded, "the v3 model stayed loaded after picking Ultra")
    }

    func testReapplyingTheSameCheckpointKeepsTheModel() async {
        let engine = await loadedEngine()

        engine.applyModelVersion(.v3)

        XCTAssertEqual(engine.modelState, .loaded, "an unchanged setting released the model")
    }

    // MARK: - Switch while a job uses the engine

    private let loadGate = MainActorGate()
    private let decodeGate = MainActorGate()
    private var loadedVersions: [ParakeetModelSetting] = []

    /// Loads park on `loadGate` and decodes on `decodeGate`; nothing is downloaded.
    /// Each load records the checkpoint it was started for.
    private func gatedEngine() -> ParakeetEngine {
        let engine = ParakeetEngine()
        engine.installModelManagerForTesting { [self, weak engine] in
            if let engine { loadedVersions.append(engine.modelVersion) }
            await loadGate.wait()
            return AsrManager(config: .default)
        }
        engine.installFileTranscriptionForTesting { [self] _, _ in
            await decodeGate.wait()
            return ASRResult(text: "hello", confidence: 1, duration: 1, processingTime: 0.01)
        }
        return engine
    }

    private func transcribe(_ engine: ParakeetEngine) -> Task<String, Never> {
        Task { @MainActor in
            await outcome { _ = try await engine.transcribeSegments(audioPath: URL(fileURLWithPath: "/dev/null")) }
        }
    }

    /// Releasing at once dropped the load the job was waiting on, and the job
    /// failed with "model not loaded".
    func testASwitchDuringALoadLetsTheWaitingJobFinishOnItsCheckpoint() async {
        let engine = gatedEngine()
        decodeGate.open()
        let job = transcribe(engine)
        await waitFor(loadGate.hasWaiter, timeout: regressionCeiling)

        engine.applyModelVersion(.ultra)
        XCTAssertEqual(engine.modelVersion, .v3, "the switch did not wait for the job loading v3")
        loadGate.open()
        let jobOutcome = await value(of: job)

        XCTAssertEqual(jobOutcome, "returned", "the job waiting on the load did not finish")
        XCTAssertEqual(engine.modelVersion, .ultra, "the switch was not applied once the job ended")
        XCTAssertEqual(engine.modelState, .unloaded, "the v3 model stayed loaded after the job")

        let next = await value(of: transcribe(engine))

        XCTAssertEqual(next, "returned")
        XCTAssertEqual(loadedVersions, [.v3, .ultra], "the next job did not load Ultra")
    }

    func testASwitchDuringADecodeKeepsTheModelUntilTheJobEnds() async {
        let engine = gatedEngine()
        loadGate.open()
        let job = transcribe(engine)
        await waitFor(decodeGate.hasWaiter, timeout: regressionCeiling)

        engine.applyModelVersion(.ultra)
        XCTAssertEqual(engine.modelState, .loaded, "the model was released under a running job")
        decodeGate.open()
        let jobOutcome = await value(of: job)

        XCTAssertEqual(jobOutcome, "returned")
        XCTAssertEqual(engine.modelVersion, .ultra)
        XCTAssertEqual(engine.modelState, .unloaded, "the v3 model stayed loaded after the job")
    }

    func testSwitchingBackBeforeTheJobEndsKeepsTheModel() async {
        let engine = gatedEngine()
        loadGate.open()
        let job = transcribe(engine)
        await waitFor(decodeGate.hasWaiter, timeout: regressionCeiling)

        engine.applyModelVersion(.ultra)
        engine.applyModelVersion(.v3)
        decodeGate.open()
        _ = await value(of: job)

        XCTAssertEqual(engine.modelVersion, .v3)
        XCTAssertEqual(engine.modelState, .loaded, "a switch undone during the job still released the model")
    }

    // MARK: - Settings → engine

    func testTheChoiceReachesTheEngineAtStartAndAtRuntime() async {
        let settings = AppSettings(defaults: defaults)
        settings.transcriptionEngine = .parakeet
        settings.parakeetModel = .ultra
        let engines = EngineController(settings: settings)
        XCTAssertEqual(engines.parakeetEngine.modelVersion, .ultra)

        settings.parakeetModel = .v3

        await waitFor(engines.parakeetEngine.modelVersion == .v3)
        XCTAssertEqual(engines.parakeetEngine.modelVersion, .v3)
    }

    /// A switch can still wait when another engine is picked. Handed on only with
    /// Parakeet, it would miss a return to Parakeet during a job, which would
    /// load, or download, v3 while Settings says Ultra. Set after `init`, which
    /// seeds a stored choice by itself.
    func testTheChoiceReachesTheEngineWhileAnotherEngineIsSelected() async throws {
        for engine in TranscriptionEngineSetting.allCases {
            let settings = try makeIsolatedSettings()
            settings.transcriptionEngine = engine
            let engines = EngineController(settings: settings)
            XCTAssertEqual(engines.parakeetEngine.modelVersion, .v3)

            settings.parakeetModel = .ultra

            await waitFor(engines.parakeetEngine.modelVersion == .ultra)
            XCTAssertEqual(engines.parakeetEngine.modelVersion, .ultra, engine.rawValue)
        }
    }

    // MARK: - Settings picker

    private func modelPicker(_ settings: AppSettings) throws -> InspectableView<ViewType.Picker> {
        try TranscriptionSettingsView(settings: settings, whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine())
            .inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.parakeetModelPicker)
            .find(ViewType.Picker.self)
    }

    func testPickingUltraWritesTheSetting() throws {
        let settings = AppSettings(defaults: defaults)
        settings.transcriptionEngine = .parakeet

        try modelPicker(settings).select(value: ParakeetModelSetting.ultra)

        XCTAssertEqual(settings.parakeetModel, .ultra)
    }

    func testAWaitingSwitchIsShownUntilTheEngineHasTakenIt() throws {
        let settings = AppSettings(defaults: defaults)
        settings.transcriptionEngine = .parakeet
        settings.parakeetModel = .ultra
        let engine = ParakeetEngine()
        let view = TranscriptionSettingsView(settings: settings, whisperKitEngine: WhisperKitEngine(), parakeetEngine: engine)
        let note = { try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.parakeetModelPending).text().string() }

        XCTAssertTrue(try note().contains("Parakeet TDT v3 stays in use"))

        engine.applyModelVersion(.ultra)
        XCTAssertThrowsError(try note())
    }

    /// `select(value:)` does not check the value is offered, so the entries are pinned.
    func testThePickerOffersBothCheckpoints() throws {
        let settings = AppSettings(defaults: defaults)
        settings.transcriptionEngine = .parakeet
        let picker = try modelPicker(settings)

        XCTAssertEqual(try picker.find(text: "Parakeet TDT v3").tag(), AnyHashable(ParakeetModelSetting.v3))
        XCTAssertEqual(try picker.find(text: "Parakeet Ultra").tag(), AnyHashable(ParakeetModelSetting.ultra))
    }

    /// The engine row stands above the model picker, so it names neither checkpoint.
    func testTheEngineLabelNamesNoCheckpoint() {
        let label = TranscriptionEngineSetting.parakeet.label
        XCTAssertTrue(label.contains("Parakeet"))
        for model in ParakeetModelSetting.allCases {
            XCTAssertFalse(label.contains(model.label), label)
        }
    }

    func testThePickerIsHiddenWhileWhisperKitIsSelected() {
        let settings = AppSettings(defaults: defaults)
        settings.transcriptionEngine = .whisperKit

        XCTAssertThrowsError(try modelPicker(settings))
    }
}
