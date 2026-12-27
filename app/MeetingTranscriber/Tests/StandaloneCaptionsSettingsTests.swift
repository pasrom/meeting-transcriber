@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// Standalone live captions: the menu item's wording, one wiring
/// test per control, and the settings' defaults.
@MainActor
final class StandaloneCaptionsSettingsTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var suiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "StandaloneCaptionsSettingsTests-\(getpid())-\(UUID().uuidString)"
        defaults = try XCTUnwrap(DefaultsSuite.open(suiteName))
    }

    override func tearDown() async throws {
        if let suiteName { DefaultsSuite.remove(suiteName) }
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    private func makeSettings() -> AppSettings {
        let settings = AppSettings(defaults: defaults)
        settings.liveTranscriptionEnabled = true
        return settings
    }

    private func makeController(_ settings: AppSettings, available: Bool = true) -> StandaloneCaptionsController {
        StandaloneCaptionsController(
            settings: settings,
            coordinator: LiveTranscriptionCoordinator(
                captions: LiveCaptionsState(), liveEnabled: { false }, engineSupportsLive: { false }, verboseDiagnostics: { false },
            ),
            isRecording: { true },
            captionsAvailable: { available },
            makeCaptureSession: { _ in throw RecorderError.noAudioData },
        )
    }

    private func makeView(
        _ settings: AppSettings, controller: StandaloneCaptionsController? = nil, needsModelConsent: Bool = false,
    ) -> CaptionModeSettings {
        CaptionModeSettings(settings: settings, needsModelConsent: needsModelConsent, controller: controller)
    }

    private func select(_ mode: CaptionMode, in view: CaptionModeSettings) throws {
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.captionModePicker).picker().select(value: mode)
    }

    private func makeSourceView(_ settings: AppSettings) -> StandaloneCaptionsSourceSettings {
        StandaloneCaptionsSourceSettings(settings: settings) {
            [CaptionSourceApp(bundleID: "com.example.player", name: "Player")]
        }
    }

    // MARK: - Settings

    /// Fresh install has no source app chosen and the mic is opt-in: opening a
    /// Bluetooth headset's mic drops its sound to call quality.
    func testSettingsDefaultToNoAppWithoutTheMicAndPersist() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertNil(settings.standaloneCaptionsAppBundleID)
        XCTAssertNil(settings.standaloneCaptionsAppBundleIDOrNil)
        XCTAssertFalse(settings.standaloneCaptionsIncludeMic)

        settings.standaloneCaptionsAppBundleID = "com.example.player"
        settings.standaloneCaptionsIncludeMic = true

        let reread = AppSettings(defaults: defaults)
        XCTAssertEqual(reread.standaloneCaptionsAppBundleID, "com.example.player")
        XCTAssertTrue(reread.standaloneCaptionsIncludeMic)
    }

    /// Standalone captions caption recordings too, so they read as Always on their own.
    func testModeReadsBothSwitches() {
        XCTAssertEqual(CaptionMode(captionRecordings: false, standalone: false), .off)
        XCTAssertEqual(CaptionMode(captionRecordings: true, standalone: false), .recordings)
        XCTAssertEqual(CaptionMode(captionRecordings: true, standalone: true), .always)
        XCTAssertEqual(CaptionMode(captionRecordings: false, standalone: true), .always)
    }

    func testPickerSetsBothSwitches() throws {
        let settings = AppSettings(defaults: defaults)
        settings.standaloneCaptionsAppBundleID = "com.example.player"
        let controller = makeController(settings)
        let view = makeView(settings, controller: controller)

        try select(.always, in: view)
        XCTAssertTrue(settings.liveTranscriptionEnabled)
        XCTAssertTrue(controller.isEnabled)

        try select(.recordings, in: view)
        XCTAssertTrue(settings.liveTranscriptionEnabled)
        XCTAssertFalse(controller.isEnabled)

        try select(.off, in: view)
        XCTAssertFalse(settings.liveTranscriptionEnabled)
        XCTAssertFalse(controller.isEnabled)
    }

    /// Selecting Always without a chosen app refuses and shows why in Settings,
    /// without enabling During recordings or triggering a model download alert.
    func testPickerRefusesAlwaysWithNoAppChosenAndStillAllowsRecordings() throws {
        let settings = AppSettings(defaults: defaults)
        let controller = makeController(settings)
        let view = makeView(settings, controller: controller, needsModelConsent: true)

        try select(.always, in: view)
        XCTAssertFalse(settings.liveTranscriptionEnabled)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.noAppChosenMessage)
        XCTAssertNoThrow(try view.inspect().find(text: StandaloneCaptionsController.noAppChosenMessage))

        try select(.recordings, in: makeView(settings, controller: controller))
        XCTAssertTrue(settings.liveTranscriptionEnabled)
        XCTAssertFalse(controller.isEnabled)
    }

    /// Selecting Always while the engine and language have no captions (Cohere on
    /// auto-detect) refuses as a missing app does: captions stay Off, so a later
    /// language with captions cannot start the first model download unasked.
    func testPickerRefusesAlwaysWithNoCaptionsAndLeavesCaptionsOff() throws {
        for needsModelConsent in [false, true] {
            let settings = AppSettings(defaults: defaults)
            settings.liveTranscriptionEnabled = false
            settings.standaloneCaptionsAppBundleID = "com.example.player"
            let controller = makeController(settings, available: false)
            let view = makeView(settings, controller: controller, needsModelConsent: needsModelConsent)

            try select(.always, in: view)
            XCTAssertFalse(settings.liveTranscriptionEnabled, "consent \(needsModelConsent)")
            XCTAssertFalse(controller.isEnabled)
            XCTAssertEqual(controller.failure, StandaloneCaptionsController.unavailableMessage)
            XCTAssertNoThrow(try view.inspect().find(text: StandaloneCaptionsController.unavailableMessage))
        }
    }

    func testSourcePickerOffersNoneInsteadOfAllSystemAudioAndWritesTheChosenApp() throws {
        let settings = makeSettings()
        let inspected = try makeSourceView(settings).inspect()

        XCTAssertNoThrow(try inspected.find(text: "None"))
        XCTAssertThrowsError(try inspected.find(text: "All system audio"))
        try inspected
            .find(viewWithAccessibilityIdentifier: A11yID.standaloneCaptionsSourcePicker)
            .picker()
            .select(value: Optional("com.example.player"))

        XCTAssertEqual(settings.standaloneCaptionsAppBundleID, "com.example.player")
    }

    func testMicToggleWritesTheSetting() throws {
        let settings = makeSettings()

        try makeSourceView(settings).inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.standaloneCaptionsMicToggle)
            .find(ViewType.Toggle.self)
            .tap()

        XCTAssertTrue(settings.standaloneCaptionsIncludeMic)
    }

    /// The source rows stay enabled with captions off; only No microphone disables the mic row.
    func testSourceRowsStayEnabledWithCaptionsOff() throws {
        let settings = AppSettings(defaults: defaults)
        let source = try makeSourceView(settings).inspect()

        XCTAssertFalse(try source.find(viewWithAccessibilityIdentifier: A11yID.standaloneCaptionsSourcePicker).isDisabled())
        XCTAssertFalse(try source.find(viewWithAccessibilityIdentifier: A11yID.standaloneCaptionsMicToggle).isDisabled())

        settings.noMic = true
        let noMic = try makeSourceView(settings).inspect()
        XCTAssertTrue(try noMic.find(viewWithAccessibilityIdentifier: A11yID.standaloneCaptionsMicToggle).isDisabled())
    }

    func testLeavingOffAsksBeforeTheModelDownload() throws {
        let settings = AppSettings(defaults: defaults)
        settings.standaloneCaptionsAppBundleID = "com.example.player"
        let controller = makeController(settings)

        try select(.always, in: makeView(settings, controller: controller, needsModelConsent: true))

        XCTAssertFalse(settings.liveTranscriptionEnabled, "waits for the alert")
        XCTAssertFalse(controller.isEnabled, "waits for the alert")
    }

    /// Captions run in record-only mode too, during recordings and without one, so
    /// the tab stays usable there, as the menu item does.
    func testTheCaptionsTabStaysEnabledInRecordOnlyMode() throws {
        let settings = makeSettings()
        settings.recordOnly = true
        let view = CaptionsSettingsView(settings: settings, whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine())

        for id in [A11yID.captionModePicker, A11yID.standaloneCaptionsSourcePicker, A11yID.liveCaptionsOverlayToggle] {
            XCTAssertFalse(try view.inspect().find(viewWithAccessibilityIdentifier: id).isDisabled(), id)
        }
    }

    /// The text quotes the picker and its entry, which are named elsewhere.
    func testTheNoteNamesTheChoiceTheAppIsFor() {
        XCTAssertTrue(StandaloneCaptionsSourceSettings.note.contains("\(SettingID.captionMode.name) set to \(CaptionMode.always.label)"))
    }

    /// Live captions have their own tab, so the Transcription tab no longer holds them.
    func testCaptionsHaveTheirOwnTab() throws {
        let settings = makeSettings()
        let window = SettingsView(
            settings: settings, navigator: SettingsNavigator(), whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
            cohereEngine: CohereEngine(), recognitionStatsLog: RecognitionStatsLog(), stageTimingLog: StageTimingLog(),
            recordingsDeleted: { _ in nil },
            recordingsDeletedByFolder: { _ in nil },
        )
        let transcription = TranscriptionSettingsView(
            settings: settings, whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
        )

        XCTAssertNoThrow(try window.inspect().find(viewWithAccessibilityIdentifier: A11yID.settingsTab(.captions)))
        XCTAssertNoThrow(try window.detailView(for: .captions).inspect().find(viewWithAccessibilityIdentifier: A11yID.captionModePicker))
        XCTAssertThrowsError(try transcription.inspect().find(viewWithAccessibilityIdentifier: A11yID.captionModePicker))
    }

    func testSourcePickerKeepsChosenOfflineAppAndIdentifiesEntries() throws {
        let settings = makeSettings()
        settings.standaloneCaptionsAppBundleID = "com.example.offline"
        let inspected = try makeSourceView(settings).inspect()

        XCTAssertNoThrow(try inspected.find(text: "com.example.offline"))
        XCTAssertEqual(CaptionSourceApp(bundleID: "com.example.offline", name: "Offline").id, "com.example.offline")
    }

    func testCaptionModeSettingsDisplaysSilenceHintWhenSet() async throws {
        let fixture = try StandaloneCaptionsFixture("CaptionModeSilenceHint")
        defer { fixture.remove() }
        let (controller, settings) = fixture.make(silenceHintDelay: .milliseconds(20))
        controller.setEnabled(true)
        await controller.settled()
        let sink = try XCTUnwrap(fixture.stage.configurations.first?.appLiveSink)
        sink(LiveAudioBuffer(samples: [0, 0], channelCount: 1, sampleRate: 16000, hostTime: 0))
        await waitFor({ controller.silenceHint != nil }, timeout: .seconds(5))

        let view = CaptionModeSettings(settings: settings, controller: controller)
        XCTAssertNoThrow(try view.inspect().find(text: StandaloneCaptionsController.silenceMessage))
    }

    func testTheCaptionsPaneShowsTheRows() throws {
        let view = CaptionsSettingsView(
            settings: makeSettings(), whisperKitEngine: WhisperKitEngine(), parakeetEngine: ParakeetEngine(),
        )

        XCTAssertNoThrow(try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.standaloneCaptionsSourcePicker))
    }

    // MARK: - Menu

    func testMenuItemWording() {
        XCTAssertEqual(StandaloneCaptionsMenuItem(available: true).title, "Start Live Captions")
        XCTAssertNil(StandaloneCaptionsMenuItem(available: true).statusLine)
        XCTAssertEqual(StandaloneCaptionsMenuItem(isOn: true).title, "Stop Live Captions")
        XCTAssertEqual(StandaloneCaptionsMenuItem(isOn: true).statusLine, "Live captions on, not recording")
        XCTAssertEqual(
            StandaloneCaptionsMenuItem(isOn: true, isWaitingForRecording: true).statusLine,
            "Live captions continue after this recording",
        )
        XCTAssertEqual(
            StandaloneCaptionsMenuItem(isOn: true, isWaitingForRecording: true, recordingIsCaptioned: false).statusLine,
            "Live captions start after this recording",
        )
        XCTAssertEqual(
            StandaloneCaptionsMenuItem(isOn: true, isPaused: true).statusLine,
            StandaloneCaptionsMenuItem.pausedLine,
        )
        XCTAssertEqual(StandaloneCaptionsMenuItem(failure: "Player is not running.").statusLine, "Player is not running.")
        XCTAssertEqual(StandaloneCaptionsMenuItem(isOn: true, silenceHint: "No sound").statusLine, "No sound")
    }

    func testMenuItemIsDisabledOnlyWhileCaptionsCannotRunAndItIsOff() {
        XCTAssertEqual(StandaloneCaptionsMenuItem(available: false).disabledReason, StandaloneCaptionsController.unavailableMessage)
        XCTAssertEqual(
            StandaloneCaptionsMenuItem(available: true, hasSourceApp: false).disabledReason,
            StandaloneCaptionsController.noAppChosenMessage,
        )
        XCTAssertNil(StandaloneCaptionsMenuItem(available: true, hasSourceApp: true).disabledReason)
        XCTAssertNil(StandaloneCaptionsMenuItem(isOn: true, available: false).disabledReason, "a running toggle can always stop")
        XCTAssertNil(
            StandaloneCaptionsMenuItem(isOn: true, available: true, hasSourceApp: false).disabledReason,
            "a running toggle can always stop",
        )
    }

    func testMenuButtonCallsTheToggle() throws {
        var toggles = 0
        var sut = try MenuBarView(
            status: nil, isWatching: false, pipelineQueue: makeIsolatedQueue(),
            onStartStop: {}, onRecordApp: {}, onRecordMicrophone: {}, noMic: false,
            manualRecordingPendingOrActive: false, onStopManualRecording: nil,
            onOpenProtocol: { _ in }, onOpenProtocolsFolder: {}, onOpenSettings: {}, onNameSpeakers: nil,
            onProcessFiles: {}, onDismissJob: { _ in }, onQuit: {},
        )
        sut.standaloneCaptions = StandaloneCaptionsMenuItem(isOn: true)
        sut.onToggleLiveCaptions = { toggles += 1 }

        let body = try sut.inspect()
        try body.find(viewWithAccessibilityIdentifier: A11yID.menuStandaloneCaptionsToggle).button().tap()

        XCTAssertEqual(toggles, 1)
        XCTAssertNoThrow(try body.find(text: "Live captions on, not recording"))
    }
}
