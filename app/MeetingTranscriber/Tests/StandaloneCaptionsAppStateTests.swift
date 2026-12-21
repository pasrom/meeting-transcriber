@testable import Audio
import AudioTapLib
@testable import Core
import Foundation
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// How `AppState` reads standalone live captions: the badge, the
/// status label, the overlay, the engine lifetime and the quit. Built on a
/// real `AppState` whose capture is a fake, so each line of wiring is pinned.
@MainActor
final class StandaloneCaptionsAppStateTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var suiteName: String!
    /// What the next capture runs when stopped.
    private var nextOnStop: (() -> Void)?
    private var sessions: [FakeLiveCaptureSession] = []

    /// What apps report running PIDs for `standaloneCaptions`.
    private var runningPIDs: [String: [pid_t]] = ["com.example.app": [100]]

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "StandaloneCaptionsAppStateTests-\(getpid())-\(UUID().uuidString)"
        defaults = try XCTUnwrap(DefaultsSuite.open(suiteName))
        runningPIDs = ["com.example.app": [100]]
        sessions = []
    }

    override func tearDown() async throws {
        if let suiteName { DefaultsSuite.remove(suiteName) }
        defaults = nil
        suiteName = nil
        sessions = []
        try await super.tearDown()
    }

    /// English Parakeet captions, so no model download is asked for; recordings uncaptioned.
    private func makeState(recorderStarted: Bool = false, sourceApp: String? = "com.example.app") throws -> AppState {
        let settings = AppSettings(defaults: defaults)
        settings.transcriptionEngine = .parakeet
        settings.parakeetLanguage = "en"
        settings.liveTranscriptionEnabled = false
        settings.standaloneCaptionsAppBundleID = sourceApp
        let capture = StandaloneCaptureHooks(
            makeSession: { [weak self] _ in
                let session = FakeLiveCaptureSession()
                session.onStop = self?.nextOnStop
                self?.sessions.append(session)
                return session
            },
            resolveAppPIDs: { [weak self] bundleID in
                ChromiumHelperFilter.Selection(kept: self?.runningPIDs[bundleID] ?? [])
            },
            ensureMicAccess: { true },
        )
        return try AppState(
            pipelineEnvironment: makeIsolatedPipelineEnvironment(),
            settings: settings,
            liveControllerFactory: inertLiveControllerFactory(),
            standaloneCapture: capture,
        ) { _ in recorderStarted }
    }

    /// Cohere has no re-transcribe hook, so standalone captions decide as a
    /// recording does (`LiveCaptionsGate.strategy` on the same settings): every
    /// Cohere language has a streaming caption model, auto-detect and an
    /// unsupported stored code have none, and then they refuse to start, or stop
    /// with a reason when the language changes to one of those while they run.
    func testCohereStandaloneCaptionsDecideAsARecordingDoes() async throws {
        let state = try makeState()
        let settings = state.settings
        settings.transcriptionEngine = .cohere
        let codes = PickerLanguages.cohere.map(\.code) + ["xx"]
        for code in codes {
            settings.cohereLanguage = code
            let recording = LiveCaptionsGate.strategy(
                liveEnabled: true,
                engineLanguage: settings.activeEngineLanguageOrNil,
                engineSupportsLive: settings.transcriptionEngine.supportsLiveTranscription,
            )
            let expected: LiveCaptionsGate.Strategy =
                code.isEmpty || code == "xx" ? .none : code == "en" ? .englishStreaming : .nemotronStreaming
            XCTAssertEqual(recording, expected, code)
            XCTAssertEqual(state.standaloneCaptions.captionsAvailable(), recording != .none, code)
        }

        settings.cohereLanguage = ""
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()
        XCTAssertFalse(state.standaloneCaptions.isEnabled)
        XCTAssertFalse(state.standaloneCaptions.isCapturing)
        XCTAssertEqual(state.standaloneCaptions.failure, StandaloneCaptionsController.unavailableMessage)

        settings.cohereLanguage = "en"
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()
        XCTAssertTrue(state.standaloneCaptions.isCapturing)

        settings.cohereLanguage = ""
        for _ in 0 ..< 50 where state.standaloneCaptions.isEnabled {
            try await Task.sleep(for: .milliseconds(20))
        }
        await state.standaloneCaptions.settled()
        XCTAssertFalse(state.standaloneCaptions.isEnabled)
        XCTAssertFalse(state.standaloneCaptions.isCapturing)
        XCTAssertEqual(state.standaloneCaptions.failure, StandaloneCaptionsController.turnedOffMessage)
    }

    /// The refusal and the turned-off reason name a state that a language with
    /// captions ends, so they go away then, in Settings and the menu, without
    /// starting captions again.
    func testNoCaptionsReasonsClearWhenTheLanguageHasCaptionsAgain() async throws {
        let state = try makeState()
        let controller = state.standaloneCaptions
        state.settings.transcriptionEngine = .cohere

        state.settings.cohereLanguage = ""
        controller.setEnabled(true)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.unavailableMessage)
        state.settings.cohereLanguage = "en"
        await waitFor({ controller.failure == nil }, timeout: .seconds(2))
        XCTAssertNil(controller.failure)
        XCTAssertNil(state.standaloneCaptionsMenuItem.statusLine)
        XCTAssertFalse(controller.isEnabled)

        controller.setEnabled(true)
        await controller.settled()
        XCTAssertTrue(controller.isCapturing)
        state.settings.cohereLanguage = ""
        await waitFor({ controller.failure == StandaloneCaptionsController.turnedOffMessage }, timeout: .seconds(2))
        await controller.settled()
        state.settings.cohereLanguage = "en"
        await waitFor({ controller.failure == nil }, timeout: .seconds(2))
        await controller.settled()
        XCTAssertNil(controller.failure)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isCapturing)
    }

    func testCapturingShowsInTheBadgeTheLabelAndTheOverlay() async throws {
        let state = try makeState()
        XCTAssertFalse(state.shouldShowLiveCaptions)

        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()

        XCTAssertTrue(state.standaloneCaptions.isCapturing)
        XCTAssertEqual(state.currentBadge, .captioning)
        XCTAssertEqual(state.currentStateLabel, "Live Captions")
        XCTAssertTrue(state.shouldShowLiveCaptions, "with recordings uncaptioned")
        XCTAssertTrue(state.capturesForCaptions, "a settings change waits for the capture")
    }

    /// Changing a caption language while standalone captions capture (with no
    /// recording) defers the rewarm via `AppState.capturesForCaptions` and restarts.
    func testDeferredSettingsChangeWhileCapturingUsesStandaloneCaptions() async throws {
        let state = try makeState()
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()
        XCTAssertFalse(state.watching.isRecording)
        XCTAssertEqual(sessions.count, 1)

        state.settings.parakeetLanguage = "de"
        for _ in 0 ..< 50 where sessions.count < 2 {
            await Task.yield()
            await state.standaloneCaptions.settled()
        }

        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions.first?.stops, 1)
    }

    /// A recording captioned only because they are on still shows its captions,
    /// though their own capture yielded to it.
    func testARecordingTheyCaptionShowsTheOverlay() async throws {
        // The loop starts a mock recorder, so the captioned one must count as started.
        let state = try makeState(recorderStarted: true)
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop

        await state.liveTranscription.attachSinks(to: DualSourceRecorder())
        try await loop.startManualRecording(pid: 1234, appName: "Chrome", title: "Meeting")
        defer { loop.stop() }

        XCTAssertFalse(state.standaloneCaptions.isCapturing)
        XCTAssertTrue(state.shouldShowLiveCaptions)
        // Past the failed-start check `attachSinks` queued, which a started recorder passes.
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertTrue(state.standaloneCaptions.recordingIsCaptioned)
    }

    /// Standalone captions queue no job, so the batch engine may unload meanwhile.
    func testCapturingDoesNotKeepTheBatchEngineLoaded() async throws {
        let state = try makeState()
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()

        XCTAssertTrue(state.standaloneCaptions.isCapturing)
        XCTAssertFalse(state.keepsEngineForCaptions)
    }

    func testAQuitWaitsForThemAndStopsThemFirst() async throws {
        let state = try makeState()
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()
        XCTAssertTrue(state.hasWorkBeforeQuit)

        await state.finishRecordingBeforeQuit()

        XCTAssertFalse(state.standaloneCaptions.isEnabled)
        XCTAssertFalse(state.standaloneCaptions.isCapturing)
    }

    /// A slow caption stop must not hold recording admission open during the quit.
    func testAQuitClosesRecordingAdmissionBeforeStoppingTheirCapture() async throws {
        let state = try makeState()
        var admissionClosedAtStops: [Bool] = []
        nextOnStop = { admissionClosedAtStops.append(state.watching.isQuitting) }
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()

        await state.finishRecordingBeforeQuit()

        XCTAssertEqual(admissionClosedAtStops, [true])
    }

    /// The menu cannot show the download alert, so a Nemotron language whose model
    /// is not on disk refuses with a pointer to Settings; once it is, the toggle turns on.
    func testTheMenuRefusesUntilTheNemotronModelIsOnDisk() throws {
        let state = try makeState()
        state.settings.parakeetLanguage = "de"
        var onDisk = false
        let controller = AppState.makeStandaloneCaptions(
            settings: state.settings, coordinator: state.liveTranscription, watching: state.watching,
            capture: StandaloneCaptureHooks(
                makeSession: { _ in FakeLiveCaptureSession() },
                resolveAppPIDs: { [weak self] bundleID in
                    ChromiumHelperFilter.Selection(kept: self?.runningPIDs[bundleID] ?? [])
                },
                ensureMicAccess: { true },
            ),
        ) { onDisk }

        controller.setEnabled(true)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.downloadMessage)

        onDisk = true
        controller.setEnabled(true)
        XCTAssertTrue(controller.isEnabled)
        controller.setEnabled(false)
    }

    func testTheMenuToggleTurnsThemOnAndOff() async throws {
        let state = try makeState()
        state.toggleStandaloneCaptions()
        await state.standaloneCaptions.settled()
        XCTAssertTrue(state.standaloneCaptions.isCapturing)

        state.toggleStandaloneCaptions()
        await state.standaloneCaptions.settled()
        XCTAssertFalse(state.standaloneCaptions.isEnabled)
    }

    /// With no app chosen, the menu item is disabled with its reason until an app is picked.
    func testMenuItemFollowsWhetherASourceAppIsChosen() throws {
        let state = try makeState(sourceApp: nil)
        XCTAssertEqual(state.standaloneCaptionsMenuItem.disabledReason, StandaloneCaptionsController.noAppChosenMessage)

        state.settings.standaloneCaptionsAppBundleID = "com.example.app"
        XCTAssertNil(state.standaloneCaptionsMenuItem.disabledReason)
    }

    /// Exercises `AppState.init`'s default `recorderStarted` argument on an unstarted recorder.
    func testDefaultRecorderStartedPredicateReflectsUnstartedRecorder() async throws {
        let settings = AppSettings(defaults: defaults)
        settings.transcriptionEngine = .parakeet
        settings.parakeetLanguage = "en"
        settings.liveTranscriptionEnabled = false
        settings.standaloneCaptionsAppBundleID = "com.example.app"
        let capture = StandaloneCaptureHooks(
            makeSession: { _ in FakeLiveCaptureSession() },
            resolveAppPIDs: { _ in ChromiumHelperFilter.Selection(kept: [100]) },
            ensureMicAccess: { true },
        )
        let state = try AppState(
            pipelineEnvironment: makeIsolatedPipelineEnvironment(),
            settings: settings,
            liveControllerFactory: inertLiveControllerFactory(),
            standaloneCapture: capture,
        )
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()

        await state.liveTranscription.attachSinks(to: DualSourceRecorder())
        await waitFor({ state.standaloneCaptions.isCapturing }, timeout: .seconds(5))
        XCTAssertTrue(state.standaloneCaptions.isCapturing)
    }
}
