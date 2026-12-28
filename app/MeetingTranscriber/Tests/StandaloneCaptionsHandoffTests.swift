@testable import Audio
import AudioTapLib
@testable import Core
import Foundation
@testable import MeetingTranscriber
import XCTest

/// How standalone live captions hand their capture to a recording and take it
/// back, through the coordinator hooks a recording calls.
@MainActor
final class StandaloneCaptionsHandoffTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: StandaloneCaptionsFixture!
    private var stage: StandaloneCaptionsFixture.Stage {
        fixture.stage
    }

    private var sessions: [FakeLiveCaptureSession] {
        stage.sessions
    }

    private var configurations: [AudioCaptureConfiguration] {
        stage.configurations
    }

    override func setUp() async throws {
        try await super.setUp()
        fixture = try StandaloneCaptionsFixture("StandaloneCaptionsHandoffTests")
    }

    override func tearDown() async throws {
        fixture?.remove()
        fixture = nil
        try await super.tearDown()
    }

    private func make(
        settings: AppSettings? = nil, coordinator: LiveTranscriptionCoordinator? = nil,
        silenceHintDelay: Duration = .seconds(20),
    ) -> (StandaloneCaptionsController, AppSettings) {
        fixture.make(settings: settings, coordinator: coordinator, silenceHintDelay: silenceHintDelay)
    }

    /// A controller whose caption tail runs until released, at the latest when the
    /// test ends. Left to itself the tail can be done before a test looks at it.
    private func makeWithHeldTail() -> (StandaloneCaptionsController, release: @MainActor () -> Void) {
        let (tail, finishTail) = AsyncStream<Void>.makeStream()
        addTeardownBlock { finishTail.finish() }
        let (controller, _) = fixture.make {
            Task { for await _ in tail {} }
        }
        return (controller, { finishTail.finish() })
    }

    /// A test recording holds the same devices until this call.
    func testWhoeverHoldsTheDevicesIsToldBeforeTheCaptureOpens() async {
        let (controller, _) = make()
        var sessionsWhenTold: [Int] = []
        controller.willOpenDevices = { sessionsWhenTold.append(self.sessions.count) }
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertEqual(sessionsWhenTold, [0])
        XCTAssertEqual(sessions.count, 1)
    }

    /// The coordinator calls the hooks; going through it pins that wiring too.
    func testARecordingTakesTheCaptureOverAndHandsItBack() async throws {
        let coordinator = fixture.makeCoordinator()
        let (controller, _) = make(coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()

        await coordinator.attachSinks(to: DualSourceRecorder())
        XCTAssertEqual(try XCTUnwrap(sessions.first).stops, 1, "stopped before the recording's sinks attach")
        XCTAssertFalse(controller.isCapturing)
        XCTAssertTrue(controller.isWaitingForRecording)

        stage.recording = true
        await coordinator.flush()
        stage.recording = false
        await coordinator.flush()
        await controller.settled()

        XCTAssertEqual(sessions.count, 2, "back once the recording's captions ended")
        XCTAssertTrue(controller.isCapturing)
    }

    /// Recording 2 starts while recording 1's stop flush still runs: that flush
    /// ending must not hand the capture back while recording 2 holds it.
    func testAnEarlierRecordingsLateEndLeavesTheCaptureWithTheNextOne() async {
        let coordinator = fixture.makeCoordinator()
        let (controller, _) = make(coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()

        await coordinator.attachSinks(to: DualSourceRecorder())
        let first = coordinator.recordingGeneration
        await coordinator.attachSinks(to: DualSourceRecorder())
        await coordinator.flush(endingRecording: first)
        await controller.settled()
        XCTAssertFalse(controller.isCapturing, "recording 2 still holds the capture")
        XCTAssertTrue(controller.isWaitingForRecording)

        await coordinator.flush()
        await controller.settled()
        XCTAssertTrue(controller.isCapturing, "back once recording 2 ended")
    }

    /// Off then on while a recording starts: the recording keeps the capture.
    func testAnOffAndOnWhileARecordingStartsLeavesTheCaptureWithIt() async {
        let (controller, _) = make()
        controller.setEnabled(true)
        await controller.settled()
        await controller.yieldToRecording(1)

        controller.setEnabled(false)
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertFalse(controller.isCapturing)
        XCTAssertTrue(controller.isWaitingForRecording)

        controller.recordingEnded(1)
        await controller.settled()
        XCTAssertTrue(controller.isCapturing)
    }

    /// A recording taking over does not wait for the caption tail: only a
    /// captioned recording's captions wait for it, and an uncaptioned one never needs it.
    func testARecordingTakingOverDoesNotWaitForTheCaptionTail() async {
        let (controller, releaseTail) = makeWithHeldTail()
        controller.setEnabled(true)
        await controller.settled()

        let yielded = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
            await controller.yieldToRecording(1)
        }, onTimeout: releaseTail)

        XCTAssertTrue(yielded, "returned with the tail still held")
        XCTAssertFalse(controller.isCapturing)
        XCTAssertTrue(controller.isFlushing)
    }

    /// A restart still queued when a recording takes over does not wait for the tail either.
    func testARecordingTakingOverDuringARestartDoesNotWaitForTheCaptionTail() async {
        let (controller, releaseTail) = makeWithHeldTail()
        controller.setEnabled(true)
        await controller.settled()

        controller.restartIfCapturing()
        let yielded = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
            await controller.yieldToRecording(1)
        }, onTimeout: releaseTail)

        XCTAssertTrue(yielded, "returned with the tail still held")
        XCTAssertFalse(controller.isCapturing)
        XCTAssertTrue(controller.isFlushing)
    }

    /// A restart already waiting for its flush does not hold up a recording, also
    /// after captions were turned off.
    func testARecordingDuringARestartsFlushWaitDoesNotWaitForIt() async {
        var releases: [CheckedContinuation<Void, Never>] = []
        addTeardownBlock {
            for continuation in releases {
                continuation.resume()
            }
            releases.removeAll()
        }
        let (controller, _) = fixture.make {
            Task { @MainActor in
                await withCheckedContinuation { releases.append($0) }
            }
        }
        controller.setEnabled(true)
        await controller.settled()
        controller.restartIfCapturing()
        for _ in 0 ..< 50 where releases.isEmpty {
            await Task.yield()
        }
        XCTAssertEqual(releases.count, 1, "the restart waits for its flush")

        controller.setEnabled(false)
        let yieldedFirst = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
            await controller.yieldToRecording(1)
        }, onTimeout: {
            releases.forEach { $0.resume() }
            releases.removeAll()
        })
        XCTAssertTrue(yieldedFirst, "returned with the flush still held")
        XCTAssertFalse(controller.isCapturing)

        guard let firstRelease = releases.first else { return }
        firstRelease.resume()
        await controller.settled()
        XCTAssertEqual(sessions.count, 1, "nothing restarted after the recording took over")

        // Once that wait is over, a hand-off waits again for a stop still queued.
        controller.recordingEnded(1)
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertEqual(sessions.count, 2)
        controller.setEnabled(false)
        let yieldedSecond = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
            await controller.yieldToRecording(2)
        }, onTimeout: {
            releases.forEach { $0.resume() }
            releases.removeAll()
        })
        XCTAssertTrue(yieldedSecond, "recording take-over does not wait on the queued stop's flush")
        XCTAssertEqual(sessions.last?.stops, 1)
        releases.dropFirst().forEach { $0.resume() }
        releases.removeAll()
    }

    /// Turned off just before a recording starts: the stop is done before its sinks attach.
    func testARecordingRightAfterTurningOffFindsTheCaptureStopped() async throws {
        let (controller, _) = make()
        controller.setEnabled(true)
        await controller.settled()

        controller.setEnabled(false)
        await controller.yieldToRecording(1)

        XCTAssertEqual(try XCTUnwrap(sessions.first).stops, 1)
        XCTAssertFalse(controller.isCapturing)
    }

    /// The menu says whether the recording it waits for is captioned.
    func testTurningOnDuringAnUncaptionedRecordingSaysItIsNotCaptioned() async {
        let coordinator = fixture.makeCoordinator(captionRecordings: false)
        let (controller, _) = make(coordinator: coordinator)
        await coordinator.attachSinks(to: DualSourceRecorder())
        stage.recording = true

        controller.setEnabled(true)
        XCTAssertTrue(controller.isWaitingForRecording)
        XCTAssertFalse(controller.recordingIsCaptioned)
    }

    func testARecordingThatFailsToStartHandsTheCaptureBack() async {
        let coordinator = fixture.makeCoordinator(recorderStarted: false)
        let (controller, _) = make(coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()

        await coordinator.attachSinks(to: DualSourceRecorder())
        for _ in 0 ..< 20 where sessions.count < 2 {
            await Task.yield()
            await controller.settled()
        }

        XCTAssertEqual(sessions.count, 2)
        XCTAssertTrue(controller.isCapturing)
    }

    /// Standalone captions' own stop flushes without resuming them.
    func testOnlyTheRecordingFlushReportsTheEndOfARecording() async {
        let coordinator = fixture.makeCoordinator()
        var ends = 0
        coordinator.recordingCaptionsEnded = { _ in ends += 1 }

        await coordinator.finishCaptions()
        XCTAssertEqual(ends, 0)
        await coordinator.flush()
        XCTAssertEqual(ends, 1)
    }

    func testTurningOnDuringARecordingWaitsForItsEnd() async {
        let coordinator = fixture.makeCoordinator()
        let (controller, _) = make(coordinator: coordinator)
        stage.recording = true

        controller.setEnabled(true)
        await controller.settled()
        XCTAssertTrue(configurations.isEmpty, "the recording already supplies the audio")
        XCTAssertTrue(controller.isWaitingForRecording)

        stage.recording = false
        await coordinator.flush()
        await controller.settled()

        XCTAssertEqual(configurations.count, 1)
    }

    /// Standalone captions are "Always": a recording takes them over and is
    /// captioned even with "During recordings" off, and they come back once it ends.
    func testARecordingTakesThemOverAndHandsBack() async {
        let coordinator = fixture.makeCoordinator(captionRecordings: false)
        let (controller, _) = make(coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()

        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        XCTAssertNotNil(recorder.appLiveSink, "the recording is captioned")
        XCTAssertFalse(controller.isCapturing)

        await coordinator.flush()
        await controller.settled()
        XCTAssertTrue(controller.isCapturing)
    }

    /// Clearing the source app while waiting for a recording turns them off
    /// so they do not resume when that recording ends.
    func testClearingTheChosenAppWhileWaitingForARecordingTurnsThemOff() async {
        let coordinator = fixture.makeCoordinator()
        let (controller, settings) = make(coordinator: coordinator)
        stage.recording = true
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertTrue(controller.isWaitingForRecording)

        settings.standaloneCaptionsAppBundleID = nil
        for _ in 0 ..< 50 where controller.isEnabled {
            await Task.yield()
            await controller.settled()
        }

        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(controller.isWaitingForRecording)
        XCTAssertEqual(controller.failure, StandaloneCaptionsController.noAppChosenMessage)

        stage.recording = false
        await coordinator.flush()
        await controller.settled()
        XCTAssertTrue(configurations.isEmpty)
    }

    /// Even when a recording gets no caption sinks (`sinks == nil`), failing to start hands the capture back.
    func testAnUncaptionedRecordingThatFailsToStartHandsTheCaptureBack() async {
        var supportsLive = true
        var language: String? = "en"
        let coordinator = fixture.makeCoordinator(
            recorderStarted: false,
            captionRecordings: false,
            engineSupportsLive: { supportsLive },
            engineLanguage: { language },
        )
        let (controller, _) = make(coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()
        XCTAssertEqual(sessions.count, 1)

        // Make `prepareSinks(forRecording: true)` return nil so `attachSinks` takes the uncaptioned branch.
        supportsLive = false
        language = "id"
        await coordinator.attachSinks(to: DualSourceRecorder())
        supportsLive = true
        language = "en"

        await waitFor({ !controller.isWaitingForRecording && controller.isCapturing }, timeout: .seconds(5))
        XCTAssertEqual(sessions.count, 2)
    }

    /// `WatchingController.startCaptionFlush()` carries the stopped recording's generation so a late
    /// flush neither hands standalone captions back during the next recording nor clears its pause.
    func testWatchingControllerFlushCarriesGenerationAndKeepsNextRecordingPaused() async throws {
        let settings = fixture.makeSettings()
        settings.liveCaptionsOverlayEnabled = true
        let coordinator = fixture.makeCoordinator(
            engineLanguage: { "ja" },
            overlayEnabled: { settings.liveCaptionsOverlayEnabled },
            reTranscribePipelineFactory: { _, _, _ in RecordingCaptionPipeline(blockFirst: false) },
        )
        await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(5))
        XCTAssertEqual(coordinator.warmup, .ready)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wc-flush-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let watching = makeWatchingController(logDir: tmpDir, liveTranscription: coordinator)

        let (controller, _) = make(settings: settings, coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()

        // Recording 1 attaches and stops (`startCaptionFlush` queues the flush for generation 1).
        // Recording 2 attaches before that flush is over and bumps `recordingGeneration` to 2.
        await coordinator.attachSinks(to: DualSourceRecorder())
        let first = coordinator.recordingGeneration
        watching.startCaptionFlush()
        XCTAssertEqual(watching.captionFlushesInFlight, 1)
        settings.liveCaptionsOverlayEnabled = false
        await coordinator.attachSinks(to: DualSourceRecorder())
        // The standalone captions still flush, so both recordings' resets wait for that flush.
        // Recording 1's never runs, recording 2 took its place; recording 2's sets the pause at
        // its end. The stop's flush does not wait for it: both are waited for, in either order.
        await coordinator.waitForCaptionBacklog()
        await waitFor({ watching.captionFlushesInFlight == 0 }, timeout: .seconds(5))

        XCTAssertEqual(watching.captionFlushesInFlight, 0)
        XCTAssertTrue(controller.isWaitingForRecording, "recording 2 still holds standalone captions")
        XCTAssertFalse(controller.isCapturing)
        XCTAssertTrue(coordinator.recordingHasCaptions)
        XCTAssertTrue(coordinator.captionsPaused, "late flush of recording 1 must not clear recording 2's pause")

        // The stop's flush ends before the pause is set, unless the scheduler says otherwise.
        // One that ends after it, which only a direct call makes certain:
        await coordinator.flush(endingRecording: first)
        XCTAssertTrue(controller.isWaitingForRecording)
        XCTAssertTrue(coordinator.recordingHasCaptions)
        XCTAssertTrue(coordinator.captionsPaused, "nor one that ends once the pause is set")
    }
}
