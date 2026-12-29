@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// A hidden caption bar with no transcript file open leaves nothing reading the
/// captions, so the recording's caption audio is paused before any model runs.
@MainActor
final class LiveCaptionsHiddenOverlayTests: XCTestCase {
    // MARK: - Coordinator

    func testHiddenOverlayPausesTheRecordingUntilItIsShown() async throws {
        let (settings, coordinator, pipelines) = try await makeCoordinator(overlay: false, transcriptFile: false)
        let recorder = await startRecording(coordinator)
        XCTAssertTrue(coordinator.captionsPaused)

        recorder.appLiveSink?(buffer(value: 1))
        settings.liveCaptionsOverlayEnabled = true
        await waitFor({ !coordinator.captionsPaused }, timeout: .seconds(5))

        let events = await appEvents(recorder, pipelines, marker: 2)
        XCTAssertEqual(events, [.reset, .buffer(2)], "audio from while the bar was hidden never reaches the model")
    }

    func testStandaloneCaptionsAfterAPausedRecordingAreNotPaused() async throws {
        let (_, coordinator, pipelines) = try await makeCoordinator(overlay: false, transcriptFile: false)
        _ = await startRecording(coordinator)
        XCTAssertTrue(coordinator.captionsPaused)
        await coordinator.flush()

        // Standalone captions never pause the coordinator (when no reader is active, StandaloneCaptionsController skips capture).
        let prepared = await coordinator.prepareSinks(forRecording: false)
        let sinks = try XCTUnwrap(prepared)
        XCTAssertFalse(coordinator.captionsPaused)
        sinks.app(buffer(value: 5))
        let pipeline = try XCTUnwrap(pipelines.app.last)
        await waitFor({ await pipeline.events.contains(.buffer(5)) }, timeout: .seconds(5))
        let events = await pipeline.events
        XCTAssertTrue(events.contains(.buffer(5)), "a recording's pause must not silence standalone captions")
    }

    func testHidingTheOverlayMidRecordingPausesIt() async throws {
        let (settings, coordinator, pipelines) = try await makeCoordinator(overlay: true, transcriptFile: false)
        let recorder = await startRecording(coordinator)
        XCTAssertFalse(coordinator.captionsPaused)

        recorder.appLiveSink?(buffer(value: 1))
        await waitFor({ await pipelines.app.last?.events.contains(.buffer(1)) == true }, timeout: .seconds(5))
        settings.liveCaptionsOverlayEnabled = false
        await waitFor({ coordinator.captionsPaused }, timeout: .seconds(5))
        recorder.appLiveSink?(buffer(value: 2))
        settings.liveCaptionsOverlayEnabled = true
        await waitFor({ !coordinator.captionsPaused }, timeout: .seconds(5))

        let events = await appEvents(recorder, pipelines, marker: 3)
        XCTAssertEqual(events, [.buffer(1), .reset, .buffer(3)])
    }

    func testInFlightDecodeFromBeforePauseIsNotPublished() async throws {
        let captions = LiveCaptionsState()
        let decodeGate = ProbeGate()
        let postGate = ProbeGate()
        let (settings, coordinator) = try await makeCustomCoordinator(overlay: true, captions: captions) { engine, captions, language, verbose in
            LiveTranscriptionController(
                engine: engine, vad: FluidVAD(threshold: 0.5), captions: captions,
                speakerMatcher: FakeLiveSpeakerMatcher(), engineLanguage: language,
                reTranscribePipelineFactory: { channel, _, sink in
                    if channel == .mic { return RecordingCaptionPipeline(blockFirst: false) }
                    return ScriptedDecodePipeline(sink: sink, decodeGate: decodeGate, postGate: postGate)
                },
                verboseDiagnostics: { verbose() },
            )
        }
        let recorder = await startRecording(coordinator)

        recorder.appLiveSink?(buffer(value: 1))
        await waitFor({ captions.hypothesisApp == "before pause" }, timeout: .seconds(5))
        recorder.appLiveSink?(buffer(value: 2))
        let entered = await decodeGate.waitUntilEntered()
        XCTAssertTrue(entered)

        // Pause clears open hypotheses and invalidates the in-flight decode, even after a quick resume.
        settings.liveCaptionsOverlayEnabled = false
        await waitFor({ coordinator.captionsPaused }, timeout: .seconds(5))
        XCTAssertEqual(captions.hypothesisApp, "")

        settings.liveCaptionsOverlayEnabled = true
        await waitFor({ !coordinator.captionsPaused }, timeout: .seconds(5))
        await decodeGate.release()
        recorder.appLiveSink?(buffer(value: 3))
        await postGate.release()
        await waitFor({ !captions.recentFinals.isEmpty }, timeout: .seconds(5))
        await coordinator.flush()

        XCTAssertEqual(captions.recentFinals.map(\.text), ["after resume"])
    }

    func testLanguageDecisionLandingWhilePausedInstallsFromEmptyHold() async throws {
        let harness = AutoDetectHarness()
        let detectionGate = ProbeGate()
        harness.engine.gate = detectionGate
        harness.engine.results = [CaptionLanguageDetection(language: "de", probability: 0.95)]
        var built: LiveTranscriptionController?
        let (settings, coordinator) = try await makeCustomCoordinator(
            overlay: true, captions: harness.captions, engine: harness.engine,
        ) { _, _, _, _ in
            let controller = harness.controller()
            built = controller
            return controller
        }
        let recorder = await startRecording(coordinator)

        for index in 1 ... 16 {
            recorder.micLiveSink?(buffer(value: Float(index) / 100, count: 4096))
        }
        let detecting = await detectionGate.waitUntilEntered()
        XCTAssertTrue(detecting)

        settings.liveCaptionsOverlayEnabled = false
        await waitFor({ coordinator.captionsPaused }, timeout: .seconds(5))
        XCTAssertFalse(harness.captions.isDetectingLanguage)

        await detectionGate.release()
        await built?.waitForLanguageSwitch()
        let samplesWhilePaused = await harness.retranscription.mic.samples
        XCTAssertTrue(samplesWhilePaused.isEmpty, "pre-pause held audio must be discarded before installHeld")

        settings.liveCaptionsOverlayEnabled = true
        await waitFor({ !coordinator.captionsPaused }, timeout: .seconds(5))
        recorder.micLiveSink?(buffer(value: 0.99, count: 4096))
        await coordinator.flush()

        let delivered = await harness.retranscription.mic.samples
        XCTAssertEqual(delivered, [0.99])
    }

    func testPausedProbeDiscardsAccumulatedSpeechAndRestoresBannerOnResume() async throws {
        let harness = AutoDetectHarness()
        let chunks = ChunkCounter()
        harness.speechDetector = { samples in
            chunks.increment()
            return samples
        }
        harness.engine.results = [CaptionLanguageDetection(language: "de", probability: 0.95)]
        var built: LiveTranscriptionController?
        let (settings, coordinator) = try await makeCustomCoordinator(
            overlay: true, captions: harness.captions, engine: harness.engine,
        ) { _, _, _, _ in
            let controller = harness.controller()
            built = controller
            return controller
        }
        let recorder = await startRecording(coordinator)
        XCTAssertTrue(harness.captions.isDetectingLanguage)

        for _ in 0 ..< 8 {
            recorder.micLiveSink?(buffer(value: 0.1, count: 4096))
        }
        await waitFor({ chunks.count == 8 }, timeout: .seconds(5))

        settings.liveCaptionsOverlayEnabled = false
        await waitFor({ coordinator.captionsPaused }, timeout: .seconds(5))
        XCTAssertFalse(harness.captions.isDetectingLanguage)

        settings.liveCaptionsOverlayEnabled = true
        await waitFor({ !coordinator.captionsPaused }, timeout: .seconds(5))
        XCTAssertTrue(harness.captions.isDetectingLanguage, "banner must return on resume while still detecting")

        for _ in 0 ..< 8 {
            recorder.micLiveSink?(buffer(value: 0.5, count: 4096))
        }
        await waitFor({ chunks.count == 16 }, timeout: .seconds(5))
        XCTAssertTrue(harness.engine.detectedSamples.isEmpty, "pre-pause 2 s must not count after resume")

        for _ in 0 ..< 8 {
            recorder.micLiveSink?(buffer(value: 0.6, count: 4096))
        }
        await waitFor({ !harness.engine.detectedSamples.isEmpty }, timeout: .seconds(5))
        await built?.waitForLanguageSwitch()
        await coordinator.flush()

        let detected = try XCTUnwrap(harness.engine.detectedSamples.first)
        XCTAssertTrue(detected.allSatisfy { $0 == 0.5 || $0 == 0.6 })
    }

    func testResumingWhileTheLanguageDecisionRunsRestoresTheBanner() async throws {
        let harness = AutoDetectHarness()
        let detectionGate = ProbeGate()
        harness.engine.gate = detectionGate
        harness.engine.results = [CaptionLanguageDetection(language: "de", probability: 0.95)]
        var built: LiveTranscriptionController?
        let (settings, coordinator) = try await makeCustomCoordinator(
            overlay: true, captions: harness.captions, engine: harness.engine,
        ) { _, _, _, _ in
            let controller = harness.controller()
            built = controller
            return controller
        }
        let recorder = await startRecording(coordinator)
        for index in 1 ... 16 {
            recorder.micLiveSink?(buffer(value: Float(index) / 100, count: 4096))
        }
        let detecting = await detectionGate.waitUntilEntered()
        XCTAssertTrue(detecting)

        settings.liveCaptionsOverlayEnabled = false
        await waitFor({ coordinator.captionsPaused }, timeout: .seconds(5))
        XCTAssertFalse(harness.captions.isDetectingLanguage)
        settings.liveCaptionsOverlayEnabled = true
        await waitFor({ !coordinator.captionsPaused }, timeout: .seconds(5))

        XCTAssertTrue(harness.captions.isDetectingLanguage, "the language decision is still running")
        await detectionGate.release()
        await built?.waitForLanguageSwitch()
        await coordinator.flush()
    }

    func testResumingWithAFixedLanguageShowsNoDetectionBanner() async throws {
        let captions = LiveCaptionsState()
        let (settings, coordinator) = try await makeCustomCoordinator(
            overlay: false, captions: captions,
        ) { engine, captions, language, verbose in
            LiveTranscriptionController(
                engine: engine, vad: FluidVAD(threshold: 0.5), captions: captions,
                speakerMatcher: FakeLiveSpeakerMatcher(), engineLanguage: language,
                reTranscribePipelineFactory: { _, _, _ in RecordingCaptionPipeline(blockFirst: false) },
                verboseDiagnostics: { verbose() },
            )
        }
        _ = await startRecording(coordinator)
        XCTAssertTrue(coordinator.captionsPaused)

        settings.liveCaptionsOverlayEnabled = true
        await waitFor({ !coordinator.captionsPaused }, timeout: .seconds(5))
        XCTAssertFalse(captions.isDetectingLanguage, "no language is being detected")
    }

    func testStoppingAndUnstartedRecordingsClearPause() async throws {
        var liveEnabled = true
        let unstarted = DualSourceRecorder()
        var foundUnstarted = false
        let (settings, coordinator) = try await makeCustomCoordinator(
            overlay: true,
            liveEnabled: { liveEnabled },
            recorderStarted: { recorder in
                guard recorder === unstarted else { return true }
                foundUnstarted = true
                return false
            },
            makeController: { engine, captions, language, verbose in
                let isVerbose: () -> Bool = { verbose() }
                return LiveTranscriptionController(
                    engine: engine, vad: FluidVAD(threshold: 0.5), captions: captions,
                    speakerMatcher: FakeLiveSpeakerMatcher(), engineLanguage: language,
                    verboseDiagnostics: isVerbose,
                )
            },
        )

        // Idle toggle does not pause when no recording is running.
        settings.liveCaptionsOverlayEnabled = false
        await afterOverlayObserver()
        XCTAssertFalse(coordinator.captionsPaused)

        _ = await startRecording(coordinator)
        XCTAssertTrue(coordinator.captionsPaused)
        await coordinator.flush()
        XCTAssertFalse(coordinator.captionsPaused, "stopping a recording must clear the pause")

        // A call split into a recording without captions runs no flush, so attachSinks clears it.
        _ = await startRecording(coordinator)
        XCTAssertTrue(coordinator.captionsPaused)
        liveEnabled = false
        _ = await startRecording(coordinator)
        XCTAssertFalse(coordinator.captionsPaused, "a captionless call split must clear the pause")

        liveEnabled = true
        await coordinator.attachSinks(to: unstarted)
        // The pause is not applied yet: the reset that applies it waits for the split's flush. Both
        // that reset and the check that finds the start failed are over before the pause is read.
        await coordinator.waitForCaptionBacklog()
        await waitFor({ foundUnstarted }, timeout: .seconds(5))
        XCTAssertTrue(foundUnstarted, "precondition: the start was found failed")
        XCTAssertFalse(coordinator.captionsPaused, "a recorder that never started must clear the pause")
    }

    func testHidingTheOverlayAfterARecordingStoppedDoesNotPause() async throws {
        let (settings, coordinator, _) = try await makeCoordinator(overlay: true, transcriptFile: false)
        _ = await startRecording(coordinator)
        await coordinator.flush()

        settings.liveCaptionsOverlayEnabled = false
        await afterOverlayObserver()
        XCTAssertFalse(coordinator.captionsPaused, "nothing records once stopped, so there is nothing to pause")
    }

    func testARecordingAfterAPausedOneIsCaptioned() async throws {
        let (settings, coordinator, pipelines) = try await makeCoordinator(overlay: false, transcriptFile: false)
        _ = await startRecording(coordinator)
        XCTAssertTrue(coordinator.captionsPaused)
        await coordinator.flush()

        settings.liveCaptionsOverlayEnabled = true
        let recorder = await startRecording(coordinator)
        XCTAssertFalse(coordinator.captionsPaused)

        let events = await appEvents(recorder, pipelines, marker: 1)
        XCTAssertEqual(events.filter { $0 != .reset }, [.buffer(1)], "the controller paused at idle must resume for the next recording")
    }

    func testAnAutoDetectRecordingAfterAPausedOneShowsTheBanner() async throws {
        let harness = AutoDetectHarness()
        let (settings, coordinator) = try await makeCustomCoordinator(
            overlay: false, captions: harness.captions, engine: harness.engine,
        ) { _, _, _, _ in harness.controller() }
        _ = await startRecording(coordinator)
        XCTAssertFalse(harness.captions.isDetectingLanguage)
        await coordinator.flush()

        settings.liveCaptionsOverlayEnabled = true
        _ = await startRecording(coordinator)

        XCTAssertTrue(harness.captions.isDetectingLanguage, "the next recording detects its language in view")
    }

    func testCallSplitWhilePausedKeepsTheDetectionBannerDown() async throws {
        let harness = AutoDetectHarness()
        let (_, coordinator) = try await makeCustomCoordinator(
            overlay: false, captions: harness.captions, engine: harness.engine,
        ) { _, _, _, _ in harness.controller() }

        _ = await startRecording(coordinator)
        XCTAssertTrue(coordinator.captionsPaused)
        XCTAssertFalse(harness.captions.isDetectingLanguage)
        _ = await startRecording(coordinator)
        await coordinator.waitForCaptionBacklog()

        XCTAssertTrue(coordinator.captionsPaused)
        XCTAssertFalse(harness.captions.isDetectingLanguage, "the next call's probe must not show the banner while paused")
    }

    func testDroppingThePausedRecordingsControllerClearsThePause() async throws {
        let (settings, coordinator, _) = try await makeCoordinator(
            overlay: false, transcriptFile: false, observeLiveSetting: true,
        )
        _ = await startRecording(coordinator)
        XCTAssertTrue(coordinator.captionsPaused)

        settings.liveTranscriptionEnabled = false
        await waitFor({ !coordinator.captionsPaused }, timeout: .seconds(5))
        XCTAssertFalse(coordinator.captionsPaused, "a dropped controller pauses nothing")
    }

    func testAnOpenTranscriptFileKeepsAHiddenOverlayRecordingCaptioned() async throws {
        let (_, coordinator, pipelines) = try await makeCoordinator(overlay: false, transcriptFile: true)
        let recorder = await startRecording(coordinator)
        XCTAssertFalse(coordinator.captionsPaused)

        recorder.appLiveSink?(buffer(value: 1))
        let events = await appEvents(recorder, pipelines, marker: 2)
        XCTAssertEqual(events, [.buffer(1), .buffer(2)])
    }

    // MARK: - Helpers

    /// The overlay observer queues its main-actor task as the setting changes; this one runs after it.
    private func afterOverlayObserver() async {
        await Task { @MainActor in }.value
    }

    private func buffer(value: Float, count: Int = 16) -> LiveAudioBuffer {
        // Captured now, as from a capture: a resumed feed drops what is older than the resume.
        LiveAudioBuffer(
            samples: [Float](repeating: value, count: count), channelCount: 1, sampleRate: 16000, hostTime: mach_absolute_time(),
        )
    }

    private func makeCoordinator(
        overlay: Bool, transcriptFile: Bool, observeLiveSetting: Bool = false,
    ) async throws -> (AppSettings, LiveTranscriptionCoordinator, PipelineLog) {
        let log = PipelineLog()
        let (settings, coordinator) = try await makeCustomCoordinator(
            overlay: overlay, transcriptFile: transcriptFile, observeLiveSetting: observeLiveSetting,
        ) { engine, captions, language, verbose in
            LiveTranscriptionController(
                engine: engine, vad: FluidVAD(threshold: 0.5), captions: captions,
                speakerMatcher: FakeLiveSpeakerMatcher(), engineLanguage: language,
                reTranscribePipelineFactory: { channel, _, _ in
                    let pipeline = RecordingCaptionPipeline(blockFirst: false)
                    if channel == .app { log.app.append(pipeline) }
                    return pipeline
                },
                verboseDiagnostics: { verbose() },
            )
        }
        return (settings, coordinator, log)
    }

    private func makeCustomCoordinator(
        overlay: Bool,
        transcriptFile: Bool = false,
        captions: LiveCaptionsState = LiveCaptionsState(),
        engine: any TranscribingEngine = MockStreamingEngine(),
        liveEnabled: @escaping () -> Bool = { true },
        observeLiveSetting: Bool = false,
        recorderStarted: @escaping @MainActor (DualSourceRecorder) -> Bool = { _ in true },
        makeController: @escaping LiveTranscriptionCoordinator.ControllerFactory,
    ) async throws -> (AppSettings, LiveTranscriptionCoordinator) {
        let suiteName = "LiveCaptionsHiddenOverlay-\(getpid())-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suiteName) }
        let settings = try AppSettings(defaults: XCTUnwrap(DefaultsSuite.open(suiteName)))
        settings.liveCaptionsOverlayEnabled = overlay
        settings.liveTranscriptionEnabled = true
        let coordinator = LiveTranscriptionCoordinator(
            captions: captions,
            liveEnabled: observeLiveSetting ? { settings.liveTranscriptionEnabled } : liveEnabled,
            engineSupportsLive: { true },
            verboseDiagnostics: { false },
            transcriptFileEnabled: { transcriptFile },
            transcriptDirectory: makeTempFile(suffix: "-HiddenOverlay"),
            overlayEnabled: { settings.liveCaptionsOverlayEnabled },
            recorderStarted: recorderStarted,
            makeController: makeController,
        )
        coordinator.beginPrewarm { engine }
        await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(10))
        return (settings, coordinator)
    }

    private func startRecording(_ coordinator: LiveTranscriptionCoordinator) async -> DualSourceRecorder {
        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        return recorder
    }

    /// Sends `marker`, waits for it, and returns the recording's app-pipeline events.
    private func appEvents(
        _ recorder: DualSourceRecorder, _ log: PipelineLog, marker: Float,
    ) async -> [RecordingCaptionPipeline.Event] {
        recorder.appLiveSink?(buffer(value: marker))
        guard let pipeline = log.app.last else { return [] }
        await waitFor({ await pipeline.events.contains(.buffer(marker)) }, timeout: .seconds(5))
        return await pipeline.events
    }
}

/// A recording that starts while the last one's captions still flush.
extension LiveCaptionsHiddenOverlayTests {
    func testFastRestartDuringFlushKeepsNewRecordingsPause() async throws {
        let flushGate = ProbeGate()
        let secondApp = RecordingCaptionPipeline(blockFirst: false)
        var useSecond = false
        let (settings, coordinator) = try await makeCustomCoordinator(overlay: false) { engine, captions, language, verbose in
            LiveTranscriptionController(
                engine: engine, vad: FluidVAD(threshold: 0.5), captions: captions,
                speakerMatcher: FakeLiveSpeakerMatcher(), engineLanguage: language,
                reTranscribePipelineFactory: { channel, _, _ in
                    if channel == .mic { return RecordingCaptionPipeline(blockFirst: false) }
                    return useSecond ? secondApp : FlushGatedPipeline(gate: flushGate)
                },
                verboseDiagnostics: { verbose() },
            )
        }
        _ = await startRecording(coordinator)
        XCTAssertTrue(coordinator.captionsPaused)

        let firstFlush = Task { await coordinator.flush() }
        let entered = await flushGate.waitUntilEntered()
        XCTAssertTrue(entered)
        XCTAssertFalse(coordinator.captionsPaused, "stopping clears pause before flush finishes")

        useSecond = true
        // The start does not wait for the held flush, so it attaches while that runs.
        let secondRecorder = DualSourceRecorder()
        let attached = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
            await coordinator.attachSinks(to: secondRecorder)
        }, onTimeout: {
            Task { await flushGate.release() }
        })
        XCTAssertTrue(attached, "the recorder starts while the last recording's captions still flush")
        await flushGate.release()
        await firstFlush.value
        // That reset is not what the stop waits for.
        await coordinator.waitForCaptionBacklog()

        XCTAssertTrue(coordinator.captionsPaused, "the old flush finishing must not clear the next recording's pause")
        secondRecorder.appLiveSink?(buffer(value: 1))
        settings.liveCaptionsOverlayEnabled = true
        await waitFor({ !coordinator.captionsPaused }, timeout: .seconds(5))
        secondRecorder.appLiveSink?(buffer(value: 2))
        await waitFor({ await secondApp.events.contains(.buffer(2)) }, timeout: .seconds(5))
        let events = await secondApp.events
        XCTAssertEqual(events, [.reset, .buffer(2)], "the next recording's feeds must still drop pre-resume audio")
    }
}

private actor ScriptedDecodePipeline: LiveCaptionPipeline {
    private let sink: StreamingTranscriber.EventSink
    private let decodeGate: ProbeGate
    private let postGate: ProbeGate

    init(sink: @escaping StreamingTranscriber.EventSink, decodeGate: ProbeGate, postGate: ProbeGate) {
        self.sink = sink
        self.decodeGate = decodeGate
        self.postGate = postGate
    }

    func ingest(_ buffer: LiveAudioBuffer, backlog _: @Sendable () -> TimeInterval) async {
        switch buffer.samples.first {
        case 1:
            sink(.partial("before pause"))

        case 2:
            await decodeGate.park()
            sink(.finalized(text: "stale pre-pause", audio: []))

        case 3:
            await postGate.park()
            sink(.finalized(text: "after resume", audio: []))

        default:
            break
        }
    }

    func reset() {}
    func flush() {}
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

/// Records the app-channel pipelines a re-transcribe controller builds, one per recording.
private final class PipelineLog {
    var app: [RecordingCaptionPipeline] = []
}
