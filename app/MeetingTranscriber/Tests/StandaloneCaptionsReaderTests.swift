import Foundation
@testable import MeetingTranscriber
@testable import Pipeline
import ViewInspector
import XCTest

/// Standalone captions capture only while something reads them: the caption bar
/// or a caption file. On with neither, they stay on but tap no audio.
@MainActor
final class StandaloneCaptionsReaderTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: StandaloneCaptionsFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = try StandaloneCaptionsFixture("StandaloneCaptionsReaderTests")
    }

    override func tearDown() async throws {
        fixture?.remove()
        fixture = nil
        try await super.tearDown()
    }

    func testOnWithTheBarHiddenAndNoFileTapsNothing() async {
        let (controller, settings) = fixture.make()
        settings.liveCaptionsOverlayEnabled = false
        settings.liveTranscriptFileEnabled = false
        XCTAssertFalse(controller.isPaused, "off is not paused")

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertTrue(fixture.stage.configurations.isEmpty, "no capture opened")
        XCTAssertTrue(controller.isEnabled)
        XCTAssertFalse(controller.isCapturing)
        XCTAssertTrue(controller.isPaused)
        XCTAssertTrue(controller.status.on)
        XCTAssertTrue(controller.status.paused)
    }

    func testHidingTheBarStopsTheCaptureAndShowingItStartsOneAgain() async {
        let (controller, settings) = fixture.make()
        settings.liveTranscriptFileEnabled = false
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertEqual(fixture.stage.sessions.count, 1)
        XCTAssertFalse(controller.isPaused)

        settings.liveCaptionsOverlayEnabled = false
        XCTAssertFalse(controller.status.paused, "not paused while the capture still runs")
        await waitFor({ !controller.isCapturing }, timeout: .seconds(5))
        XCTAssertEqual(fixture.stage.sessions.first?.stops, 1)
        XCTAssertTrue(controller.isPaused)

        settings.liveCaptionsOverlayEnabled = true
        await waitFor({ controller.isCapturing }, timeout: .seconds(5))
        XCTAssertEqual(fixture.stage.sessions.count, 2)
        XCTAssertFalse(controller.isPaused)
        XCTAssertFalse(controller.status.paused)
    }

    func testACaptionFileKeepsTheCaptureWithTheBarHidden() async {
        let (controller, settings) = fixture.make()
        settings.liveCaptionsOverlayEnabled = false
        settings.liveTranscriptFileEnabled = true

        controller.setEnabled(true)
        await controller.settled()
        XCTAssertTrue(controller.isCapturing)
        XCTAssertFalse(controller.isPaused)

        settings.liveTranscriptFileEnabled = false
        await waitFor({ !controller.isCapturing }, timeout: .seconds(5))
        XCTAssertTrue(controller.isPaused)
    }

    /// The file opens only at a start, so the capture restarts to open it.
    func testHidingTheBarRestartsACaptureStartedBeforeTheCaptionFileWasTurnedOn() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = fixture.makeSettings()
        settings.liveTranscriptFileEnabled = false
        let fileOn = { settings.liveTranscriptFileEnabled }
        let coordinator = fixture.makeCoordinator(transcriptFile: folder, transcriptFileEnabled: fileOn)
        let (controller, _) = fixture.make(settings: settings, coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertFalse(coordinator.hasOpenTranscriptFile)

        settings.liveTranscriptFileEnabled = true
        settings.liveCaptionsOverlayEnabled = false

        await waitFor({ coordinator.hasOpenTranscriptFile && controller.isCapturing }, timeout: .seconds(5))
        XCTAssertEqual(fixture.stage.sessions.count, 2)
        XCTAssertEqual(fixture.stage.sessions.first?.stops, 1)
    }

    func testHidingTheBarKeepsACaptureWhoseCaptionFileIsOpen() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = fixture.makeSettings()
        settings.liveTranscriptFileEnabled = true
        let fileOn = { settings.liveTranscriptFileEnabled }
        let coordinator = fixture.makeCoordinator(transcriptFile: folder, transcriptFileEnabled: fileOn)
        let (controller, _) = fixture.make(settings: settings, coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertTrue(coordinator.hasOpenTranscriptFile)

        settings.liveCaptionsOverlayEnabled = false
        for _ in 0 ..< 10 {
            await Task.yield()
        }
        await controller.settled()
        // The observer re-armed after the hide, so this stop shows the hide was handled.
        settings.liveTranscriptFileEnabled = false
        await waitFor({ !controller.isCapturing }, timeout: .seconds(5))

        XCTAssertEqual(fixture.stage.sessions.count, 1, "the hide did not restart it")
    }

    /// Paused, no capture is left whose stop would release the caption model.
    func testTurningOffWhilePausedReleasesTheModel() async {
        let settings = fixture.makeSettings()
        settings.liveTranscriptFileEnabled = false
        let coordinator = fixture.makeCoordinator(captionRecordings: false)
        let (controller, _) = fixture.make(settings: settings, coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()
        await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(5))
        settings.liveCaptionsOverlayEnabled = false
        await waitFor({ controller.isPaused }, timeout: .seconds(5))
        await controller.settled()
        XCTAssertEqual(coordinator.warmup, .ready, "kept while the toggle is on")

        controller.setEnabled(false)
        await controller.settled()

        XCTAssertEqual(coordinator.warmup, .idle, "nothing captions any more, so the model goes")
    }

    /// Clearing the chosen app while they are paused turns them off the same way.
    func testClearingTheSourceAppWhilePausedReleasesTheModel() async {
        let settings = fixture.makeSettings()
        settings.liveTranscriptFileEnabled = false
        let coordinator = fixture.makeCoordinator(captionRecordings: false)
        let (controller, _) = fixture.make(settings: settings, coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()
        settings.liveCaptionsOverlayEnabled = false
        await waitFor({ controller.isPaused }, timeout: .seconds(5))
        await controller.settled()
        XCTAssertNotEqual(coordinator.warmup, .idle, "kept while the toggle is on")

        settings.standaloneCaptionsAppBundleID = nil
        await waitFor({ !controller.isEnabled }, timeout: .seconds(5))
        await controller.settled()

        XCTAssertEqual(coordinator.warmup, .idle, "nothing captions any more, so the model goes")
    }

    /// A recording that is starting takes the capture over before the app counts it as
    /// running, and turning captions off then must not drop the model under it. Paused first: a capture that
    /// stops here has a flush, which runs the idle work on its own.
    func testTurningOffWhileARecordingHoldsTheCaptureKeepsTheModelUntilItEnds() async {
        let settings = fixture.makeSettings()
        settings.liveTranscriptFileEnabled = false
        let coordinator = fixture.makeCoordinator(captionRecordings: false)
        let (controller, _) = fixture.make(settings: settings, coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()
        await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(5))
        settings.liveCaptionsOverlayEnabled = false
        await waitFor({ controller.isPaused && !controller.isFlushing }, timeout: .seconds(5))
        await controller.settled()
        await controller.yieldToRecording(1)

        controller.setEnabled(false)
        await controller.settled()
        XCTAssertEqual(coordinator.warmup, .ready, "the recording may still be captioned with it")

        controller.recordingEnded(1)
        await controller.settled()
        XCTAssertEqual(coordinator.warmup, .idle)
    }

    /// A recording supplies the audio then, so the menu says they wait for it instead.
    func testOnDuringARecordingIsWaitingNotPaused() async {
        let (controller, settings) = fixture.make()
        settings.liveCaptionsOverlayEnabled = false
        settings.liveTranscriptFileEnabled = false
        fixture.stage.recording = true

        controller.setEnabled(true)
        await controller.settled()

        XCTAssertTrue(controller.isWaitingForRecording)
        XCTAssertFalse(controller.isPaused)
    }

    func testTheMenuSaysCaptionsArePaused() async throws {
        let (controller, settings) = fixture.make()
        settings.liveCaptionsOverlayEnabled = false
        settings.liveTranscriptFileEnabled = false
        controller.setEnabled(true)
        await controller.settled()

        let item = StandaloneCaptionsMenuItem(controller, available: true, hasSourceApp: true)
        XCTAssertEqual(item.statusLine, StandaloneCaptionsMenuItem.pausedLine)

        var view = try MenuBarView(
            status: nil, isWatching: false, pipelineQueue: makeIsolatedQueue(),
            onStartStop: {}, onRecordApp: {}, onRecordMicrophone: {}, noMic: false,
            manualRecordingPendingOrActive: false, onStopManualRecording: nil,
            onOpenProtocol: { _ in }, onOpenProtocolsFolder: {}, onOpenSettings: {}, onNameSpeakers: nil,
            onProcessFiles: {}, onDismissJob: { _ in }, onQuit: {},
        )
        view.standaloneCaptions = item
        XCTAssertNoThrow(try view.inspect().find(text: StandaloneCaptionsMenuItem.pausedLine))
    }

    func testSettingsSaysCaptionsArePaused() async throws {
        let (controller, settings) = fixture.make()
        settings.liveCaptionsOverlayEnabled = false
        settings.liveTranscriptFileEnabled = false
        controller.setEnabled(true)
        await controller.settled()

        let view = CaptionModeSettings(settings: settings, controller: controller)

        XCTAssertNoThrow(try view.inspect().find(text: StandaloneCaptionsMenuItem.pausedLine))
    }

    /// With no app chosen and nothing to show them, starting via `/v1/captions`
    /// is refused (412) rather than paused.
    func testNoAppChosenWithTheBarHiddenRefusesRatherThanPausing() async {
        let (controller, settings) = fixture.make(settings: fixture.makeSettings(appBundleID: nil))
        settings.liveCaptionsOverlayEnabled = false
        settings.liveTranscriptFileEnabled = false

        let outcome = await controller.apply(.start)

        XCTAssertEqual(outcome, .refused)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isPaused)
        XCTAssertFalse(controller.status.paused)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.noAppChosenMessage)
    }

    /// Clearing the chosen app while paused turns captions off with the reason.
    func testClearingTheChosenAppWhilePausedTurnsThemOff() async {
        let (controller, settings) = fixture.make()
        settings.liveCaptionsOverlayEnabled = false
        settings.liveTranscriptFileEnabled = false
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertTrue(controller.isPaused)

        settings.standaloneCaptionsAppBundleID = nil
        for _ in 0 ..< 50 where controller.isEnabled {
            await Task.yield()
            await controller.settled()
        }

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isPaused)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.noAppChosenMessage)
    }
}
