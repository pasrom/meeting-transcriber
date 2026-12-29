@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
@testable import SpeechProcessing
import XCTest

/// A quit through any path (the menu, Cmd-Q, logout, shutdown, an AppleScript
/// quit) stops watching and hands an in-flight recording to the pipeline
/// before the snapshot is flushed. Only the menu's Quit used to stop the watch
/// loop, and even that dropped a manual recording and let an auto-detected
/// one be finalized after the exit had begun.
@MainActor
final class QuitFinishesRecordingTests: XCTestCase {
    /// The watch loop and pipeline in the roles `AppState` gives them, without
    /// the rest of `AppState`.
    private final class LoopAndPipeline: AppTerminating {
        let loop: WatchLoop
        let pipeline: PipelineController

        init(loop: WatchLoop, pipeline: PipelineController) {
            self.loop = loop
            self.pipeline = pipeline
        }

        var hasWorkBeforeQuit: Bool {
            loop.hasWorkBeforeQuit || pipeline.hasPendingSnapshotWrites
        }

        func finishRecordingBeforeQuit() async {
            await loop.finishForQuit()
        }

        func flushSnapshotsBeforeQuit() async {
            await pipeline.awaitSnapshotFlushes()
        }

        func stopHooksBeforeQuit() {}

        func tearDownBeforeExit() {}
    }

    // MARK: - WatchLoop

    /// An auto-detected recording is finalized by the watch task after
    /// `stop()` returns; `finishForQuit` waits for that, so the job exists
    /// when it returns.
    func testAnAutoRecordingIsEnqueuedBeforeFinishForQuitReturns() async throws {
        let queue = try PipelineQueue(logDir: makeTempDirectory(prefix: "quit_auto"))
        let (loop, recorder) = makeTestWatchLoop(detector: FixedMeetingDetector(), pipelineQueue: queue)
        loop.start()
        await waitFor(loop.state == .recording, timeout: .seconds(3))
        XCTAssertEqual(loop.state, .recording, "precondition: the loop never started recording")

        await loop.finishForQuit()

        XCTAssertTrue(recorder.stopCalled)
        XCTAssertEqual(queue.jobs.count, 1, "the recording was not enqueued by the time the quit went on")
        XCTAssertFalse(loop.hasWorkBeforeQuit)
    }

    /// `stop()` drops a manual recording without stopping the recorder, which
    /// is what the menu's Quit used to call.
    func testAManualRecordingIsStoppedAndEnqueued() async throws {
        let queue = try PipelineQueue(logDir: makeTempDirectory(prefix: "quit_manual"))
        let (loop, recorder) = makeTestWatchLoop(pipelineQueue: queue)
        try await loop.startMicrophoneRecording()
        XCTAssertTrue(loop.hasWorkBeforeQuit)

        await loop.finishForQuit()

        XCTAssertTrue(recorder.stopCalled)
        XCTAssertEqual(queue.jobs.count, 1)
        XCTAssertFalse(loop.isActive)
    }

    // MARK: - Live transcript

    /// A live transcript whose `end` still waits for its events holds the quit, and
    /// `finishForQuit` returns only once that `end` is written.
    func testAQuitWaitsForALiveTranscriptEnd() async throws {
        let watching = try makeWatchingController(logDir: makeTempDirectory(prefix: "quit_transcript"))
        let file = try XCTUnwrap(LiveTranscriptFile.open(in: makeTempFile(suffix: "-quit-transcript")))
        file.eventsInFlight.enter()
        watching.liveTranscription.transcriptEnds.end(file, waitingUpTo: .seconds(30))
        XCTAssertTrue(watching.hasWorkBeforeQuit, "a quit let through now would exit before the end")

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            file.eventsInFlight.leave()
        }
        await watching.finishForQuit()

        XCTAssertTrue(try String(contentsOf: file.url, encoding: .utf8).contains(#""type":"end""#))
        XCTAssertFalse(watching.hasWorkBeforeQuit)
    }

    /// With a live transcript open, the stop-time caption flush is work a quit waits
    /// for from the moment it is started, before its task ran: it writes the last
    /// lines and starts the `end`.
    func testACaptionFlushThatEndsATranscriptHoldsTheQuit() async throws {
        let coordinator = LiveTranscriptionCoordinator(
            captions: LiveCaptionsState(),
            liveEnabled: { true },
            engineSupportsLive: { true },
            verboseDiagnostics: { false },
            transcriptFileEnabled: { true },
            transcriptDirectory: makeTempFile(suffix: "-quit-flush"),
            recorderStarted: { _ in true },
            makeController: { engine, captions, language, verbose in
                LiveTranscriptionController(
                    engine: engine, vad: FluidVAD(threshold: 0.5), captions: captions,
                    speakerMatcher: FakeLiveSpeakerMatcher(), engineLanguage: language,
                    eouSessionFactory: { MockEouManager(loadError: nil) }, verboseDiagnostics: verbose,
                )
            },
        )
        coordinator.beginPrewarm { MockStreamingEngine() }
        await coordinator.attachSinks(to: DualSourceRecorder())
        let watching = try makeWatchingController(logDir: makeTempDirectory(prefix: "quit_flush"), liveTranscription: coordinator)
        XCTAssertFalse(watching.hasWorkBeforeQuit, "precondition")

        watching.flushLiveTranscriptionAfterRecording()

        XCTAssertTrue(watching.hasWorkBeforeQuit)
        await watching.finishForQuit()
    }

    /// Without a live transcript the flush writes nothing to disk, so a quit does not
    /// wait for it, as before the file existed.
    func testACaptionFlushWithoutATranscriptDoesNotHoldTheQuit() throws {
        let watching = try makeWatchingController(logDir: makeTempDirectory(prefix: "quit_flush_off"))

        watching.flushLiveTranscriptionAfterRecording()

        XCTAssertFalse(watching.hasWorkBeforeQuit)
    }

    func testAnIdleLoopHasNothingToWaitFor() {
        let (loop, _) = makeTestWatchLoop()
        XCTAssertFalse(loop.hasWorkBeforeQuit)
    }

    // MARK: - Through the delegate

    /// The race the ordering exists for: the quit arrives while an
    /// auto-detected meeting is recording. The job that recording becomes has
    /// to be in the snapshot on disk when the quit is answered.
    func testTheSnapshotOnDiskAtReplyHoldsTheRecordingInFlightAtQuit() async throws {
        let dir = try makeTempDirectory(prefix: "quit_race")
        let pipeline = try makeIsolatedPipelineController(initialQueue: makeSlowSnapshotQueue(in: dir))
        let (loop, _) = makeTestWatchLoop(detector: FixedMeetingDetector(), pipelineQueue: pipeline.queue)
        loop.start()
        await waitFor(loop.state == .recording, timeout: .seconds(3))
        XCTAssertEqual(loop.state, .recording, "precondition: the loop never started recording")

        let delegate = AppDelegate()
        let termination = LoopAndPipeline(loop: loop, pipeline: pipeline)
        delegate.termination = termination
        let sender = QuitTestSender()
        var onDiskAtReply: [PipelineJob] = []
        let replied = expectation(description: "reply")
        sender.onReply = {
            onDiskAtReply = (try? PipelineSnapshot.load(from: dir)) ?? []
            replied.fulfill()
        }

        XCTAssertEqual(delegate.shouldTerminate(replyingTo: sender), .terminateLater)
        await fulfillment(of: [replied], timeout: 10)

        XCTAssertEqual(onDiskAtReply.count, 1, "the recording in flight at quit is missing from the snapshot on disk")
        XCTAssertEqual(onDiskAtReply.map(\.id), pipeline.queue.jobs.map(\.id))
    }

    /// The mix at the end of a long recording takes seconds (about 17 s for an
    /// hour in a debug build). Run on the main actor it held the main thread,
    /// so the timer that is meant to end the recording phase could not fire
    /// and the quit took as long as the mix did, whatever the budget said.
    private func assertTheBudgetHoldsWhileTheMixRuns(
        loop: WatchLoop, recorder: SlowMixRecorder, queue: PipelineQueue,
        file: StaticString = #filePath, line: UInt = #line,
    ) async throws {
        let pipeline = try makeIsolatedPipelineController(initialQueue: queue)
        let delegate = AppDelegate()
        delegate.recordingBudget = .milliseconds(200)
        delegate.termination = LoopAndPipeline(loop: loop, pipeline: pipeline)
        let sender = QuitTestSender()
        let replied = expectation(description: "reply")
        var mixesFinishedAtReply: Int?
        sender.onReply = {
            mixesFinishedAtReply = recorder.mixesFinished
            replied.fulfill()
        }
        let start = ContinuousClock.now

        XCTAssertEqual(delegate.shouldTerminate(replyingTo: sender), .terminateLater, file: file, line: line)
        await fulfillment(of: [replied], timeout: 10)

        // The gate is still closed here, so a mix that had finished before
        // the reply can only have been cut short by its own deadline, which
        // is what happens when it holds the main thread.
        XCTAssertEqual(
            mixesFinishedAtReply, 0,
            "the quit was answered only after the mix finished, so it waited for it", file: file, line: line,
        )
        // The verdict above is the event. This bound only catches a reply held
        // up by something other than the mix, so it sits well clear of the
        // budget and below the gate's own deadline, where a loaded machine
        // cannot trip it.
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(
            elapsed, MixGate.deadline - .seconds(1),
            "the quit took \(elapsed) to answer", file: file, line: line,
        )
        // Let the mix the quit left behind finish, so it cannot run into the
        // next test. That it does finish is also what shows a mix was in
        // flight when the budget ran out: a quit that never stopped the
        // recorder would have nothing to cut off and would pass the checks
        // above just as well.
        recorder.gate.release()
        await waitFor(recorder.mixesFinished == 1, timeout: .seconds(10))
        XCTAssertEqual(
            recorder.mixesFinished, 1,
            "the quit never stopped the recorder, so there was no mix for the budget to cut off", file: file, line: line,
        )
    }

    func testAManualRecordingsMixDoesNotHoldTheQuitPastItsBudget() async throws {
        let queue = try PipelineQueue(logDir: makeTempDirectory(prefix: "quit_slow_mix_manual"))
        let recorder = SlowMixRecorder()
        let loop = makeSlowMixLoop(recorder: recorder, queue: queue)
        try await loop.startMicrophoneRecording()

        try await assertTheBudgetHoldsWhileTheMixRuns(loop: loop, recorder: recorder, queue: queue)
    }

    func testAnAutoRecordingsMixDoesNotHoldTheQuitPastItsBudget() async throws {
        let queue = try PipelineQueue(logDir: makeTempDirectory(prefix: "quit_slow_mix_auto"))
        let recorder = SlowMixRecorder()
        let loop = makeSlowMixLoop(recorder: recorder, queue: queue, detector: FixedMeetingDetector())
        loop.start()
        await waitFor(loop.state == .recording, timeout: .seconds(3))
        XCTAssertEqual(loop.state, .recording, "precondition: the loop never started recording")

        try await assertTheBudgetHoldsWhileTheMixRuns(loop: loop, recorder: recorder, queue: queue)
    }

    // MARK: - WatchingController

    /// A manual start parked on the microphone prompt when the quit begins
    /// gives up once the prompt is answered, instead of starting a recording
    /// the exit would cut off.
    func testAManualStartParkedOnThePromptGivesUpOnceTheAppQuits() async throws {
        let gate = MainActorGate()
        let recorder = makeMockRecorder()
        let controller = try makeWatchingController(
            logDir: makeTempDirectory(prefix: "quit_parked_start"),
            ensureMicAccess: {
                await gate.wait()
                return true
            },
            permissionHealth: .allHealthy,
            // swiftlint:disable:next trailing_closure
            makeRecorder: { recorder },
        )
        let start = try XCTUnwrap(controller.beginManualRecording(.microphone))
        await waitFor(gate.hasWaiter, timeout: .seconds(3))
        XCTAssertTrue(gate.hasWaiter, "precondition: the start never reached the microphone prompt")
        XCTAssertTrue(controller.hasWorkBeforeQuit)

        let finishing = Task { await controller.finishForQuit() }
        await Task.yield()
        gate.open()
        let result = await start.value
        await finishing.value

        XCTAssertEqual(result, .failed)
        XCTAssertFalse(recorder.startCalled, "a recording started after the quit had begun")
        XCTAssertNil(controller.watchLoop)
    }

    func testFinishForQuitStopsAManualRecordingTheControllerHolds() async throws {
        let recorder = makeMockRecorder()
        let controller = try makeWatchingController(
            logDir: makeTempDirectory(prefix: "quit_controller_manual"),
            permissionHealth: .allHealthy,
            // swiftlint:disable:next trailing_closure
            makeRecorder: { recorder },
        )
        let start = try XCTUnwrap(controller.beginManualRecording(.microphone))
        let result = await start.value
        XCTAssertEqual(result, .started)

        await controller.finishForQuit()

        XCTAssertTrue(recorder.stopCalled)
        XCTAssertNil(controller.watchLoop)
        XCTAssertFalse(controller.hasWorkBeforeQuit)
    }
}
