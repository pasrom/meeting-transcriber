import AudioTapLib
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// The pieces a pause is made of: the feed that drops and discards audio, and the
/// captions state it clears.
@MainActor
final class LiveCaptionsPauseUnitTests: XCTestCase {
    // MARK: - Feed

    func testPausedFeedDropsCaptureAndResetsBeforeTheFirstBufferAfterIt() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 10)
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await feed.bind(to: pipeline)

        feed.sink(buffer(value: 1))
        await waitFor({ await pipeline.events == [.buffer(1)] }, timeout: .seconds(5))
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

    /// The capture hung in a slow write through the pause and hands its audio on
    /// after the resume. Also a buffer that began in the pause and ended after it.
    func testAudioCapturedInAPauseIsDroppedWhenItComesAfterTheResume() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 10)
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await feed.bind(to: pipeline)

        feed.sink(buffer(value: 1))
        await waitFor({ await pipeline.events == [.buffer(1)] }, timeout: .seconds(5))
        feed.setPaused(true)
        let duringThePause = mach_absolute_time()
        // Two readings in a row can be the same tick; the resume has to be a later one.
        while mach_absolute_time() == duringThePause {}
        feed.setPaused(false)
        feed.sink(buffer(value: 2, capturedSince: duringThePause))
        feed.sink(buffer(value: 3))
        await feed.retire()

        let events = await pipeline.events
        XCTAssertEqual(events, [.buffer(1), .reset, .buffer(3)])
    }

    func testPausedFeedDiscardsAlreadyQueuedAudio() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 10)
        let pipeline = RecordingCaptionPipeline(blockFirst: true)
        await feed.bind(to: pipeline)

        feed.sink(buffer(value: 1))
        await pipeline.waitUntilBlocked()
        feed.sink(buffer(value: 2))
        feed.sink(buffer(value: 3))
        feed.setPaused(true)
        feed.setPaused(false)
        feed.sink(buffer(value: 4))
        await pipeline.release()
        await feed.retire()

        let events = await pipeline.events
        XCTAssertEqual(events, [.buffer(1), .reset, .buffer(4)], "already-queued buffers must be discarded on pause")
    }

    /// A call split detaches the queue before a pause can discard it; a paused channel must not decode it.
    func testPausedFeedDoesNotDecodeAQueueDetachedBeforeThePause() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 10)
        let pipeline = RecordingCaptionPipeline(blockFirst: true)
        await feed.bind(to: pipeline)

        feed.sink(buffer(value: 1))
        await pipeline.waitUntilBlocked()
        feed.sink(buffer(value: 2))
        feed.closeAcceptance()
        feed.setPaused(true)
        await pipeline.release()
        await feed.retire()

        let events = await pipeline.events
        XCTAssertEqual(events, [.buffer(1)], "audio queued before the pause must not reach the model")
    }

    /// An overflow from before a pause must not hide the first overflow after it from `drops`.
    func testOverflowAfterAPauseCountsAsItsOwnGap() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 0.0025)
        let pipeline = RecordingCaptionPipeline(blockFirst: true)
        await feed.bind(to: pipeline)

        feed.sink(buffer(value: 1))
        await pipeline.waitUntilBlocked()
        for value in 2 ... 4 {
            feed.sink(buffer(value: Float(value)))
        }
        feed.setPaused(true)
        feed.setPaused(false)
        for value in 5 ... 7 {
            feed.sink(buffer(value: Float(value)))
        }
        await pipeline.release()
        let drops = await feed.retire()

        XCTAssertEqual(drops?.gaps, 2, "one gap before the pause and one after it")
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

    func testRetiringWhilePausedResetsThePipeline() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 10)
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await feed.bind(to: pipeline)

        feed.sink(buffer(value: 1))
        await waitFor({ await pipeline.events == [.buffer(1)] }, timeout: .seconds(5))
        feed.setPaused(true)
        await feed.retire()

        let events = await pipeline.events
        XCTAssertEqual(events, [.buffer(1), .reset], "ending while paused must still reset the pipeline")
    }

    func testPauseDropsEventAlreadyQueuedForMainActorHop() async {
        let captions = LiveCaptionsState()
        let controller = LiveTranscriptionController(
            engine: nil, vad: FluidVAD(threshold: 0.5), captions: captions,
            speakerMatcher: FakeLiveSpeakerMatcher(),
        )
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await controller.appFeed.bind(to: pipeline)
        let sink = controller.makeEventSink(channel: .app, logChannel: "app")

        // Emit while active so `captureActiveEventEpoch` passes and queues the MainActor hop,
        // then pause and resume before yielding so only `isActiveEventEpoch` can drop it.
        sink(.finalized(text: "queued before pause", audio: []))
        controller.setPaused(true)
        controller.setPaused(false)
        controller.appSink(buffer(value: 1))
        await waitFor({ await pipeline.events.contains(.buffer(1)) }, timeout: .seconds(5))
        sink(.finalized(text: "after resume", audio: []))
        await waitFor({ !captions.recentFinals.isEmpty }, timeout: .seconds(5))
        await controller.appFeed.retire()

        XCTAssertEqual(captions.recentFinals.map(\.text), ["after resume"])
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

    // MARK: - Captions state

    /// A pause takes both live lines and their voice hints down; the finals fade on their own reading hold.
    func testClearHypothesesEmptiesBothChannelsAndFadesOnTheFinalsHold() async {
        let clock = ManualClock()
        let state = LiveCaptionsState(clock: clock)
        defer { state.clear() }
        state.applyFinalized("hello", channel: .mic)
        state.applyPartial("still talking", channel: .mic)
        state.applyPartial("over here", channel: .app)
        state.voiceChanged(to: "Alice", channel: .app)

        state.clearHypotheses()

        XCTAssertEqual(state.hypothesisMic, "")
        XCTAssertEqual(state.hypothesisApp, "")
        XCTAssertNil(state.voiceHint(for: .app))
        XCTAssertEqual(state.recentFinals.map(\.text), ["hello"])
        await clock.advance(by: .seconds(4))
        await waitFor({ state.faded }, timeout: .seconds(1))
        XCTAssertTrue(state.faded)
    }

    // MARK: - Helpers

    /// Handed on just now, and captured just now if nothing else is said.
    private func buffer(value: Float, count: Int = 16, capturedSince: UInt64? = nil) -> LiveAudioBuffer {
        LiveAudioBuffer(
            samples: [Float](repeating: value, count: count), channelCount: 1, sampleRate: 16000,
            hostTime: mach_absolute_time(), capturedSince: capturedSince,
        )
    }
}
