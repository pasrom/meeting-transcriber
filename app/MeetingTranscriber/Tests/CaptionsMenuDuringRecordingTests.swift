// One file: the cases after the first extension share the fixture helpers of the class,
// which the test-case accessibility rule keeps private.
// swiftlint:disable file_length
@testable import Audio
import AudioTapLib
@testable import Core
import Foundation
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import ViewInspector
import XCTest

/// The menu's live captions item while a recording runs: it stops and resumes
/// that recording's captions, and the stop ends with the recording.
@MainActor
final class CaptionsMenuDuringRecordingTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var defaults: UserDefaults!
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var suiteName: String!
    private var recorderStarts = true
    /// Runs when the coordinator checks whether the recorder started.
    private var onStartCheck: (() -> Void)?

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "CaptionsMenuDuringRecordingTests-\(getpid())-\(UUID().uuidString)"
        defaults = try XCTUnwrap(DefaultsSuite.open(suiteName))
    }

    override func tearDown() async throws {
        if let suiteName { DefaultsSuite.remove(suiteName) }
        defaults = nil
        suiteName = nil
        onStartCheck = nil
        try await super.tearDown()
    }

    /// Captions during recordings, English unless `flushGate` parks the app channel's flush.
    private func makeState(
        captionRecordings: Bool = true, overlay: Bool = true, sourceApp: String? = nil,
        transcriptFile: Bool = false, flushGate: ProbeGate? = nil,
    ) throws -> AppState {
        let settings = AppSettings(defaults: defaults)
        settings.transcriptionEngine = .parakeet
        settings.parakeetLanguage = flushGate == nil ? "en" : ""
        settings.liveTranscriptionEnabled = captionRecordings
        settings.liveCaptionsOverlayEnabled = overlay
        settings.liveTranscriptFileEnabled = transcriptFile
        settings.standaloneCaptionsAppBundleID = sourceApp
        let capture = StandaloneCaptureHooks(
            makeSession: { _ in FakeLiveCaptureSession() },
            resolveAppPIDs: { _ in ChromiumHelperFilter.Selection(kept: [100]) },
            ensureMicAccess: { true },
        )
        return try AppState(
            pipelineEnvironment: makeIsolatedPipelineEnvironment(),
            settings: settings,
            liveControllerFactory: flushGate.map(Self.gatedFactory) ?? inertLiveControllerFactory(),
            standaloneCapture: capture,
        ) { [weak self] _ in
            self?.onStartCheck?()
            return self?.recorderStarts ?? false
        }
    }

    private static func gatedFactory(_ gate: ProbeGate) -> LiveTranscriptionCoordinator.ControllerFactory {
        { _, captions, language, verbose in
            LiveTranscriptionController(
                engine: MockStreamingEngine(), vad: FluidVAD(threshold: 0.5), captions: captions,
                speakerMatcher: FakeLiveSpeakerMatcher(), engineLanguage: language,
                reTranscribePipelineFactory: { channel, _, _ in
                    if channel == .app { return FlushGatedPipeline(gate: gate) }
                    return RecordingCaptionPipeline(blockFirst: false)
                },
                verboseDiagnostics: verbose,
            )
        }
    }

    private func warm(_ state: AppState) async {
        await waitFor({ state.liveTranscription.warmup == .ready }, timeout: .seconds(5))
        XCTAssertEqual(state.liveTranscription.warmup, .ready)
    }

    /// `heldFlush`: the last capture's flush that is held meanwhile. The start must not wait
    /// for it; if it does, the gate is opened so the test fails instead of hanging.
    private func startRecording(_ state: AppState, during heldFlush: ProbeGate? = nil) async throws -> WatchLoop {
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        if let heldFlush {
            let attached = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
                await state.liveTranscription.attachSinks(to: DualSourceRecorder())
            }, onTimeout: {
                Task { await heldFlush.release() }
            })
            XCTAssertTrue(attached, "the recorder starts while the last captions still flush")
        } else {
            await state.liveTranscription.attachSinks(to: DualSourceRecorder())
        }
        try await loop.startManualRecording(pid: getpid(), appName: "Player", title: "Meeting")
        XCTAssertTrue(state.watching.isRecording)
        return loop
    }

    private func startRecordingWithAlwaysOn(_ state: AppState) async throws -> WatchLoop {
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()
        await warm(state)
        let loop = try await startRecording(state)
        await state.liveTranscription.waitForCaptionBacklog()
        return loop
    }

    private func assertRunning(_ state: AppState, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Stop Live Captions", message, line: line)
        XCTAssertNil(state.standaloneCaptionsMenuItem.disabledReason, message, line: line)
        XCTAssertFalse(state.liveTranscription.captionsPaused, message, line: line)
        XCTAssertTrue(state.shouldShowLiveCaptions, message, line: line)
    }

    /// `always`: whether captions without a recording were on before the stop, which leaves them as they were.
    private func assertStopped(_ state: AppState, always: Bool = false, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Start Live Captions", message, line: line)
        XCTAssertNil(state.standaloneCaptionsMenuItem.disabledReason, message, line: line)
        XCTAssertTrue(state.liveTranscription.captionsPaused, message, line: line)
        XCTAssertFalse(state.shouldShowLiveCaptions, message, line: line)
        XCTAssertTrue(state.watching.isRecording, "the recording continues", line: line)
        XCTAssertEqual(state.standaloneCaptions.isEnabled, always, "the stop leaves Always alone", line: line)
    }

    /// With no app chosen for standalone captions, which must not disable the item here.
    func testStopAndStartActOnTheRecordingsCaptionsAndLeaveTheSettings() async throws {
        let state = try makeState()
        await warm(state)
        let loop = try await startRecording(state)
        defer { loop.stop() }
        assertRunning(state)

        state.toggleLiveCaptions()
        assertStopped(state)
        XCTAssertTrue(state.settings.liveTranscriptionEnabled)
        XCTAssertTrue(state.settings.liveCaptionsOverlayEnabled)

        state.toggleLiveCaptions()
        assertRunning(state)
        XCTAssertFalse(state.standaloneCaptions.isEnabled, "Start resumes the recording's captions only")
    }

    func testTheStopEndsWithTheRecording() async throws {
        let state = try makeState()
        await warm(state)
        let loop = try await startRecording(state)
        state.toggleLiveCaptions()
        assertStopped(state)

        loop.stop()
        await state.liveTranscription.flush()
        let next = try await startRecording(state)
        defer { next.stop() }
        assertRunning(state, "the next recording follows the setting")
    }

    func testTheStopDoesNotReachStandaloneCaptionsAfterTheRecording() async throws {
        let state = try makeState(sourceApp: "com.example.app")
        await warm(state)
        let loop = try await startRecording(state)
        state.toggleLiveCaptions()
        assertStopped(state)

        loop.stop()
        await state.liveTranscription.flush()
        state.toggleLiveCaptions()
        await state.standaloneCaptions.settled()
        XCTAssertTrue(state.standaloneCaptions.isCapturing)
        assertRunning(state)
    }

    /// "Always", with recordings captioned only because of it: it stays on, so captions
    /// come back when the recording ends, and one more press stops them.
    func testStopLeavesAlwaysOnSoCaptionsComeBackAfterTheRecording() async throws {
        let state = try makeState(captionRecordings: false, sourceApp: "com.example.app")
        let loop = try await startRecordingWithAlwaysOn(state)
        assertRunning(state)

        state.toggleLiveCaptions()
        assertStopped(state, always: true)
        XCTAssertEqual(state.standaloneCaptionsMenuItem.statusLine, "Live captions continue after this recording")
        state.toggleLiveCaptions()
        assertRunning(state)
        XCTAssertTrue(state.standaloneCaptions.isEnabled)
        state.toggleLiveCaptions()

        loop.stop()
        await state.liveTranscription.flush()
        await state.standaloneCaptions.settled()
        XCTAssertTrue(state.standaloneCaptions.isCapturing)
        assertRunning(state, "captions are back")

        state.toggleLiveCaptions()
        await state.standaloneCaptions.settled()
        XCTAssertFalse(state.standaloneCaptions.isCapturing)
        XCTAssertFalse(state.standaloneCaptions.isEnabled)
        XCTAssertFalse(state.shouldShowLiveCaptions)
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Start Live Captions")
    }

    /// The next call after a split has captions only because "Always" is still on.
    func testACallSplitAfterAStopIsCaptionedByAlways() async throws {
        let state = try makeState(captionRecordings: false, sourceApp: "com.example.app")
        let loop = try await startRecordingWithAlwaysOn(state)
        defer { loop.stop() }
        state.toggleLiveCaptions()

        await state.liveTranscription.attachSinks(to: DualSourceRecorder())
        XCTAssertTrue(state.liveTranscription.recordingHasCaptions)
        assertRunning(state)
    }

    /// Unchanged: a hidden bar without a caption file already paused them.
    func testCaptionsPausedByTheHiddenBarStillOfferStart() async throws {
        let state = try makeState(overlay: false, sourceApp: "com.example.app")
        await warm(state)
        let loop = try await startRecording(state)
        defer { loop.stop() }

        XCTAssertTrue(state.liveTranscription.captionsPaused)
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Start Live Captions")
        state.toggleLiveCaptions()
        XCTAssertTrue(state.standaloneCaptions.isEnabled)
    }

    /// Unchanged: an uncaptioned recording has nothing to stop.
    func testAnUncaptionedRecordingStillOffersStandaloneCaptions() async throws {
        let state = try makeState(captionRecordings: false, sourceApp: "com.example.app")
        let loop = try await startRecording(state)
        defer { loop.stop() }

        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Start Live Captions")
        state.toggleLiveCaptions()
        XCTAssertTrue(state.standaloneCaptions.isEnabled)
        XCTAssertEqual(state.standaloneCaptionsMenuItem.statusLine, "Live captions start after this recording")
    }

    /// Captions saved to a file run with the bar hidden, so they can be stopped too.
    func testStopPausesCaptionsThatOnlyAFileReads() async throws {
        let state = try makeState(overlay: false, transcriptFile: true)
        await warm(state)
        let loop = try await startRecording(state)
        defer { loop.stop() }
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Stop Live Captions")

        state.toggleLiveCaptions()
        assertStopped(state)
        XCTAssertTrue(state.liveTranscription.hasOpenTranscriptFile, "the file stays open for a resume")
        state.toggleLiveCaptions()
        XCTAssertFalse(state.liveTranscription.captionsPaused)
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Stop Live Captions")

        state.toggleLiveCaptions()
        loop.stop()
        await state.liveTranscription.flush()
    }

    /// A call split attaches the next recording without a flush of the last one.
    func testACallSplitStartsCaptioned() async throws {
        let state = try makeState()
        await warm(state)
        let loop = try await startRecording(state)
        defer { loop.stop() }
        state.toggleLiveCaptions()
        assertStopped(state)

        await state.liveTranscription.attachSinks(to: DualSourceRecorder())
        assertRunning(state)
    }

    /// A language changed after the stop rebuilds the caption controller once the recording ended.
    func testTheStopSurvivesASettingsChangeButNotTheRebuiltController() async throws {
        let state = try makeState()
        await warm(state)
        let loop = try await startRecording(state)
        state.toggleLiveCaptions()
        state.settings.parakeetLanguage = "de"
        await waitFor({ state.liveTranscription.needsRewarmWhenIdle }, timeout: .seconds(5))
        assertStopped(state)

        loop.stop()
        await state.liveTranscription.flush()
        XCTAssertFalse(state.liveTranscription.needsRewarmWhenIdle)
        let next = try await startRecording(state)
        defer { next.stop() }
        assertRunning(state)
    }

    /// Stopped between the attach and the check that the recorder never started.
    func testAFailedRecorderStartEndsTheStop() async throws {
        let state = try makeState(sourceApp: "com.example.app")
        await warm(state)
        recorderStarts = false
        var pausedAtCheck = false
        onStartCheck = {
            state.toggleLiveCaptions()
            pausedAtCheck = state.liveTranscription.captionsPaused
        }
        await state.liveTranscription.attachSinks(to: DualSourceRecorder())
        await waitFor({ !state.liveTranscription.recordingHasCaptions }, timeout: .seconds(5))
        XCTAssertTrue(pausedAtCheck)
        XCTAssertFalse(state.liveTranscription.captionsPaused)

        recorderStarts = true
        onStartCheck = nil
        let loop = try await startRecording(state)
        defer { loop.stop() }
        assertRunning(state)
    }

    /// Taking over from standalone captions whose flush still runs, the recording's
    /// captions start only after it (`deferReset`); a stop meanwhile holds.
    func testAStopBeforeTheDeferredResetHolds() async throws {
        let gate = ProbeGate()
        let state = try makeState(sourceApp: "com.example.app", flushGate: gate)
        await warm(state)
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()
        XCTAssertTrue(state.standaloneCaptions.isCapturing)
        let loop = try await startRecording(state, during: gate)
        defer { loop.stop() }
        XCTAssertTrue(state.standaloneCaptions.isFlushing)
        assertRunning(state)

        state.toggleLiveCaptions()
        XCTAssertFalse(state.shouldShowLiveCaptions)
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Start Live Captions")
        await gate.release()
        await state.liveTranscription.waitForCaptionBacklog()
        assertStopped(state, always: true)

        state.toggleLiveCaptions()
        assertRunning(state)
    }

    /// The menu line and `/state` follow the wait for the deferred reset.
    func testCaptionsWaitingForTheLastOnesAreReported() async throws {
        let gate = ProbeGate()
        let state = try makeState(sourceApp: "com.example.app", flushGate: gate)
        await warm(state)
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()
        assertWaiting(state, false)
        let loop = try await startRecording(state, during: gate)
        defer { loop.stop() }
        assertWaiting(state, true)

        state.toggleLiveCaptions()
        assertWaiting(state, false, "stopped from the menu")
        state.toggleLiveCaptions()
        assertWaiting(state, true)

        await gate.release()
        await state.liveTranscription.waitForCaptionBacklog()
        assertWaiting(state, false)
    }

    private func assertWaiting(_ state: AppState, _ expected: Bool, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(state.liveTranscription.captionsWaiting, expected, message, line: line)
        #if !APPSTORE
            XCTAssertEqual(state.rpcStateSnapshot().liveCaptions.waiting, expected, message, line: line)
        #endif
    }

    /// While a stopped recording's last captions decode, the item is about standalone
    /// captions again: a stop kept here would hide every later caption.
    func testAPressDuringTheStopFlushIsNotARecordingStop() async throws {
        let gate = ProbeGate()
        let state = try makeState(sourceApp: "com.example.app", flushGate: gate)
        await warm(state)
        let loop = try await startRecording(state)
        loop.stop()
        let flush = Task { await state.liveTranscription.flush() }
        let entered = await gate.waitUntilEntered()
        XCTAssertTrue(entered)
        XCTAssertTrue(state.liveTranscription.recordingHasCaptions, "still flushing")

        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Start Live Captions")
        state.toggleLiveCaptions()
        XCTAssertFalse(state.liveTranscription.recordingCaptionsStopped)
        await gate.release()
        await flush.value
        await state.standaloneCaptions.settled()
        XCTAssertTrue(state.standaloneCaptions.isCapturing)
        assertRunning(state)
    }

    /// Always turned on in Settings after a stop: the item still resumes the recording's captions.
    func testStartAfterAStopResumesAlsoWithAlwaysTurnedOnMeanwhile() async throws {
        let state = try makeState(sourceApp: "com.example.app")
        await warm(state)
        let loop = try await startRecording(state)
        defer { loop.stop() }
        state.toggleLiveCaptions()
        state.standaloneCaptions.setEnabled(true)

        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Start Live Captions")
        state.toggleLiveCaptions()
        assertRunning(state)
        XCTAssertTrue(state.standaloneCaptions.isEnabled)
    }

    func testThePausedLineIsAboutTheHiddenBarOnly() async throws {
        let state = try makeState()
        await warm(state)
        let loop = try await startRecording(state)
        defer { loop.stop() }
        state.toggleLiveCaptions()
        XCTAssertFalse(state.showsCaptionsPausedLine, "stopped from the menu")

        state.toggleLiveCaptions()
        state.settings.liveCaptionsOverlayEnabled = false
        await waitFor({ state.liveTranscription.captionsPaused }, timeout: .seconds(5))
        XCTAssertTrue(state.showsCaptionsPausedLine)
    }

    func testTheIconFollowsTheTitle() throws {
        let running = StandaloneCaptionsMenuItem(recordingCaptionsRunning: true)
        XCTAssertEqual(try icon(of: running), "captions.bubble.fill")
        let stopped = StandaloneCaptionsMenuItem(recordingCaptionsStopped: true)
        XCTAssertEqual(try icon(of: stopped), "captions.bubble")
    }

    func testTheHoverTextNamesTheRecordingItActsOn() throws {
        let running = StandaloneCaptionsMenuItem(recordingCaptionsRunning: true)
        XCTAssertEqual(try hoverText(of: running), "Stop captions for this recording")
        let stopped = StandaloneCaptionsMenuItem(recordingCaptionsStopped: true)
        XCTAssertEqual(try hoverText(of: stopped), "Resume captions for this recording")
    }

    func testTheHoverTextIsAboutTheRecordingAlsoWithAlwaysOn() {
        XCTAssertEqual(
            StandaloneCaptionsMenuItem(isOn: true, isWaitingForRecording: true, recordingCaptionsRunning: true).help,
            "Stop captions for this recording",
        )
        XCTAssertEqual(
            StandaloneCaptionsMenuItem(isOn: true, isWaitingForRecording: true, recordingCaptionsStopped: true).help,
            "Resume captions for this recording",
        )
    }

    func testTheHoverTextIsUnchangedWithoutRunningOrStoppedRecordingCaptions() throws {
        let standalone = "Show live captions of the chosen app without recording"
        XCTAssertEqual(try hoverText(of: StandaloneCaptionsMenuItem(available: true)), standalone)
        XCTAssertEqual(try hoverText(of: StandaloneCaptionsMenuItem(isOn: true, available: true)), standalone)
        XCTAssertEqual(
            try hoverText(of: StandaloneCaptionsMenuItem(available: false)), StandaloneCaptionsController.unavailableMessage,
        )
        XCTAssertEqual(
            try hoverText(of: StandaloneCaptionsMenuItem(available: true, hasSourceApp: false)),
            StandaloneCaptionsController.noAppChosenMessage,
        )
    }

    private func icon(of item: StandaloneCaptionsMenuItem) throws -> String {
        try menuButton(item).labelView().label().icon().image().actualImage().name()
    }

    private func hoverText(of item: StandaloneCaptionsMenuItem) throws -> String {
        try menuButton(item).help().string()
    }

    private func menuButton(_ item: StandaloneCaptionsMenuItem) throws -> InspectableView<ViewType.Button> {
        var sut = try MenuBarView(
            status: nil, isWatching: false, pipelineQueue: makeIsolatedQueue(),
            onStartStop: {}, onRecordApp: {}, onRecordMicrophone: {}, noMic: false,
            manualRecordingPendingOrActive: false, onStopManualRecording: nil,
            onOpenProtocol: { _ in }, onOpenProtocolsFolder: {}, onOpenSettings: {}, onNameSpeakers: nil,
            onProcessFiles: {}, onDismissJob: { _ in }, onQuit: {},
        )
        sut.standaloneCaptions = item
        return try sut.inspect().find(viewWithAccessibilityIdentifier: A11yID.menuStandaloneCaptionsToggle).button()
    }
}

private actor FlushGatedPipeline: LiveCaptionPipeline {
    private let gate: ProbeGate

    init(gate: ProbeGate) {
        self.gate = gate
    }

    func ingest(_: LiveAudioBuffer, backlog _: @Sendable () -> TimeInterval) {}
    func reset() {}
    func flush() async {
        await gate.park()
    }
}

/// A recording whose captions wait for the last ones (`deferReset`) and will be paused once they begin.
extension CaptionsMenuDuringRecordingTests {
    /// A recording, then a call split while its captions still flush: the next call's captions wait.
    private func startACallWhoseCaptionsWait(_ state: AppState, behind gate: ProbeGate) async throws -> WatchLoop {
        await warm(state)
        let loop = try await startRecording(state)
        let attached = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
            await state.liveTranscription.attachSinks(to: DualSourceRecorder())
        }, onTimeout: {
            Task { await gate.release() }
        })
        XCTAssertTrue(attached, "the recorder starts while the last captions still flush")
        return loop
    }

    /// `paused`: by the hidden bar, which the menu's line is about. `stopped`: from the menu.
    private func assertWaitingCaptions(
        _ state: AppState, paused: Bool = false, stopped: Bool = false, _ message: String = "", line: UInt = #line,
    ) {
        let running = !paused && !stopped
        XCTAssertEqual(state.showsCaptionsPausedLine, paused, message, line: line)
        XCTAssertEqual(state.liveTranscription.captionsWaiting, running, message, line: line)
        let title = running ? "Stop Live Captions" : "Start Live Captions"
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, title, message, line: line)
        #if !APPSTORE
            let reported = state.rpcStateSnapshot().liveCaptions
            XCTAssertEqual(reported.paused, !running, message, line: line)
            XCTAssertEqual(reported.waiting, running, message, line: line)
        #endif
    }

    /// With the bar hidden and no caption file nothing would read them, so they are
    /// paused once they begin. The menu and `/state` say so from the start of the wait.
    func testWaitingCaptionsThatWillBePausedReadPaused() async throws {
        let gate = ProbeGate()
        let state = try makeState(flushGate: gate)
        let loop = try await startACallWhoseCaptionsWait(state, behind: gate)
        defer { loop.stop() }
        assertWaitingCaptions(state)

        state.settings.liveCaptionsOverlayEnabled = false
        assertWaitingCaptions(state, paused: true, "hidden")
        state.settings.liveCaptionsOverlayEnabled = true
        assertWaitingCaptions(state, "shown again")
        state.settings.liveCaptionsOverlayEnabled = false
        assertWaitingCaptions(state, paused: true, "hidden again")

        await gate.release()
        await state.liveTranscription.waitForCaptionBacklog()
        XCTAssertTrue(state.showsCaptionsPausedLine, "and paused they begin")
        XCTAssertFalse(state.liveTranscription.captionsWaiting)
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Start Live Captions")
    }

    /// Pressed during that wait, the item is about standalone captions, as it is once the
    /// captions are paused: it stops nothing of the recording.
    func testAPressWhileWaitingCaptionsWillBePausedTurnsAlwaysOn() async throws {
        let gate = ProbeGate()
        let state = try makeState(sourceApp: "com.example.app", flushGate: gate)
        let loop = try await startACallWhoseCaptionsWait(state, behind: gate)
        defer { loop.stop() }
        state.settings.liveCaptionsOverlayEnabled = false
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Start Live Captions")

        state.toggleLiveCaptions()

        XCTAssertTrue(state.standaloneCaptions.isEnabled)
        XCTAssertFalse(state.liveTranscription.recordingCaptionsStopped)
        await gate.release()
        await state.liveTranscription.waitForCaptionBacklog()
    }

    /// With "Always" on the item reads Stop either way, and turns "Always" off.
    func testAPressWhileWaitingCaptionsWillBePausedTurnsAlwaysOff() async throws {
        let gate = ProbeGate()
        let state = try makeState(sourceApp: "com.example.app", flushGate: gate)
        await warm(state)
        state.standaloneCaptions.setEnabled(true)
        await state.standaloneCaptions.settled()
        XCTAssertTrue(state.standaloneCaptions.isCapturing)
        let loop = try await startRecording(state, during: gate)
        defer { loop.stop() }
        XCTAssertTrue(state.liveTranscription.captionsWaiting, "precondition: the recording's captions wait")
        state.settings.liveCaptionsOverlayEnabled = false
        XCTAssertEqual(state.standaloneCaptionsMenuItem.title, "Stop Live Captions")

        state.toggleLiveCaptions()

        XCTAssertFalse(state.standaloneCaptions.isEnabled)
        XCTAssertFalse(state.liveTranscription.recordingCaptionsStopped)
        await gate.release()
        await state.liveTranscription.waitForCaptionBacklog()
    }

    /// The menu is redrawn by what its values read, so hiding the bar during the wait must reach them.
    func testHidingTheBarWhileCaptionsWaitRedrawsTheMenu() async throws {
        let gate = ProbeGate()
        let state = try makeState(flushGate: gate)
        let loop = try await startACallWhoseCaptionsWait(state, behind: gate)
        defer { loop.stop() }
        let redrawn = expectation(description: "what the menu read has changed")
        withObservationTracking {
            _ = state.showsCaptionsPausedLine
            _ = state.standaloneCaptionsMenuItem.title
        } onChange: {
            redrawn.fulfill()
        }

        state.settings.liveCaptionsOverlayEnabled = false

        // Told as the setting changes, so there is nothing to wait for unless it is missing.
        await fulfillment(of: [redrawn], timeout: 1)
        await gate.release()
        await state.liveTranscription.waitForCaptionBacklog()
    }

    /// Stopped from the menu during the wait: paused, but not by the hidden bar.
    func testWaitingCaptionsStoppedFromTheMenuReadPaused() async throws {
        let gate = ProbeGate()
        let state = try makeState(flushGate: gate)
        let loop = try await startACallWhoseCaptionsWait(state, behind: gate)
        defer { loop.stop() }

        state.toggleLiveCaptions()
        assertWaitingCaptions(state, stopped: true)
        XCTAssertEqual(state.standaloneCaptionsMenuItem.help, "Resume captions for this recording")
        state.toggleLiveCaptions()
        assertWaitingCaptions(state, "resumed")

        state.toggleLiveCaptions()
        await gate.release()
        await state.liveTranscription.waitForCaptionBacklog()
        assertStopped(state)
    }
}
