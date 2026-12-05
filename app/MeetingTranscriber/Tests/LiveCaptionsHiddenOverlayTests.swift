import AudioTapLib
@testable import MeetingTranscriber
import XCTest

/// A hidden caption bar with no transcript file open leaves nothing reading the
/// captions, so the recording's caption audio is paused before any model runs.
@MainActor
final class LiveCaptionsHiddenOverlayTests: XCTestCase {
    // MARK: - Feed

    func testPausedFeedDropsCaptureAndResetsBeforeTheFirstBufferAfterIt() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 10)
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await feed.bind(to: pipeline)

        feed.sink(buffer(value: 1))
        feed.setPaused(true)
        feed.sink(buffer(value: 2))
        feed.sink(buffer(value: 3))
        feed.setPaused(false)
        feed.sink(buffer(value: 4))
        feed.sink(buffer(value: 5))
        let drops = await feed.retire()

        let events = await pipeline.events
        XCTAssertEqual(events, [.buffer(1), .reset, .buffer(4), .buffer(5)], "one reset per pause")
        XCTAssertEqual(drops, CaptionQueueDrops(), "skipped audio is not an overflow drop")
    }

    func testPauseHoldsAcrossARebind() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 10)
        feed.setPaused(true)
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await feed.bind(to: pipeline)

        feed.sink(buffer(value: 1))
        feed.setPaused(false)
        feed.sink(buffer(value: 2))
        await feed.retire()

        let events = await pipeline.events
        XCTAssertEqual(events, [.reset, .buffer(2)])
    }

    /// Caption and language-probe feeds of both channels, behind the recorder's sinks.
    func testControllerPausePausesEveryFeedBehindTheSinks() async {
        let controller = LiveTranscriptionController(
            engine: nil, vad: FluidVAD(threshold: 0.5), captions: LiveCaptionsState(),
            speakerMatcher: FakeLiveSpeakerMatcher(),
        )
        let feeds = [controller.micFeed, controller.appFeed, controller.micProbeFeed, controller.appProbeFeed]
        var pipelines: [RecordingCaptionPipeline] = []
        for feed in feeds {
            let pipeline = RecordingCaptionPipeline(blockFirst: false)
            await feed.bind(to: pipeline)
            pipelines.append(pipeline)
        }

        controller.setPaused(true)
        controller.micSink(buffer(value: 1))
        controller.appSink(buffer(value: 1))
        controller.setPaused(false)
        controller.micSink(buffer(value: 2))
        controller.appSink(buffer(value: 2))
        for feed in feeds {
            await feed.retire()
        }

        for (name, pipeline) in zip(["mic", "app", "mic probe", "app probe"], pipelines) {
            let events = await pipeline.events
            XCTAssertEqual(events, [.reset, .buffer(2)], name)
        }
    }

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

    func testHidingTheOverlayMidRecordingPausesIt() async throws {
        let (settings, coordinator, pipelines) = try await makeCoordinator(overlay: true, transcriptFile: false)
        let recorder = await startRecording(coordinator)
        XCTAssertFalse(coordinator.captionsPaused)

        recorder.appLiveSink?(buffer(value: 1))
        settings.liveCaptionsOverlayEnabled = false
        await waitFor({ coordinator.captionsPaused }, timeout: .seconds(5))
        recorder.appLiveSink?(buffer(value: 2))
        settings.liveCaptionsOverlayEnabled = true
        await waitFor({ !coordinator.captionsPaused }, timeout: .seconds(5))

        let events = await appEvents(recorder, pipelines, marker: 3)
        XCTAssertEqual(events, [.buffer(1), .reset, .buffer(3)])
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

    private func buffer(value: Float) -> LiveAudioBuffer {
        LiveAudioBuffer(samples: [Float](repeating: value, count: 16), channelCount: 1, sampleRate: 16000, hostTime: 0)
    }

    /// Records the app-channel pipelines a re-transcribe controller builds, one per recording.
    private final class PipelineLog {
        var app: [RecordingCaptionPipeline] = []
    }

    private func makeCoordinator(
        overlay: Bool, transcriptFile: Bool,
    ) async throws -> (AppSettings, LiveTranscriptionCoordinator, PipelineLog) {
        let suiteName = "LiveCaptionsHiddenOverlay-\(getpid())-\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suiteName) }
        let settings = try AppSettings(defaults: XCTUnwrap(DefaultsSuite.open(suiteName)))
        settings.liveCaptionsOverlayEnabled = overlay
        let log = PipelineLog()
        let coordinator = LiveTranscriptionCoordinator(
            captions: LiveCaptionsState(),
            liveEnabled: { true },
            engineSupportsLive: { true },
            verboseDiagnostics: { false },
            transcriptFileEnabled: { transcriptFile },
            transcriptDirectory: makeTempFile(suffix: "-HiddenOverlay"),
            overlayEnabled: { settings.liveCaptionsOverlayEnabled },
            recorderStarted: { _ in true },
            makeController: { engine, captions, language, verbose in
                LiveTranscriptionController(
                    engine: engine,
                    vad: FluidVAD(threshold: 0.5),
                    captions: captions,
                    speakerMatcher: FakeLiveSpeakerMatcher(),
                    engineLanguage: language,
                    reTranscribePipelineFactory: { channel, _, _ in
                        let pipeline = RecordingCaptionPipeline(blockFirst: false)
                        if channel == .app { log.app.append(pipeline) }
                        return pipeline
                    },
                    verboseDiagnostics: { verbose() },
                )
            },
        )
        coordinator.beginPrewarm { MockStreamingEngine() }
        await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(10))
        return (settings, coordinator, log)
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
