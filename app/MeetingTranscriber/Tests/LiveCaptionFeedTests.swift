import AudioTapLib
@preconcurrency import AVFoundation
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// Contract pins for the per-channel caption feed in
/// `LiveTranscriptionController`: the sink → pipeline handoff must deliver
/// buffers **in order**, process **everything delivered before `flush()`**
/// before the pipeline's flush runs, drop deliveries **after** flush, and
/// bound its buffering when the pipeline stalls (newest buffers win).
///
/// These properties used to be approximated inside the pipeline actors with
/// re-entrancy guards (the production driver spawned one unstructured `Task`
/// per buffer, so ordering and stop-completeness were scheduler luck). They
/// are now properties of the channel itself — one bounded feed per
/// channel with a single consumer — and this suite pins them at the boundary
/// where the recorder hands buffers over.
///
/// Observation point: the English-streaming path with a mock EOU manager —
/// every `ingest` lands as exactly one `appendAudio` on the manager, and
/// `flush()` lands as `finish()`, so append order/count vs. finish position
/// reads the feed's behavior without touching pipeline internals.
///
/// All scenarios share one `@MainActor` class; no CoreML, no fixtures —
/// fully deterministic.
@MainActor
final class LiveCaptionFeedTests: XCTestCase {
    // MARK: - 1. Ordering + completeness before flush

    /// Every buffer handed to the sink before `flush()` must reach the
    /// pipeline, in delivery order, BEFORE the pipeline's flush runs. With
    /// the old Task-per-buffer handoff, sink deliveries still sitting in
    /// unstarted tasks when `flush()` ran were finalized late or lost.
    func testFlushProcessesEveryBufferDeliveredBeforeItInOrder() async {
        let factory = ChannelMockFactory()
        let controller = makeController(factory: factory)
        await controller.prepare()

        let count = 200
        for i in 0 ..< count {
            controller.micSink(buffer(value: Float(i)))
        }
        await controller.flush()

        let appended = await factory.mic.appendedFirstSamples
        XCTAssertEqual(
            appended, (0 ..< count).map(Float.init),
            "every pre-flush buffer must reach the pipeline, in delivery order",
        )
        let atFinish = await factory.mic.appendedCountAtFinish
        XCTAssertEqual(
            atFinish, count,
            "the pipeline flush must run only after every delivered buffer was ingested",
        )
    }

    // MARK: - 2. Post-flush deliveries are dropped

    /// After `flush()` the recording is over — a straggler buffer from the
    /// stopping recorder must not be ingested into the flushed pipeline.
    func testSinkDeliveriesAfterFlushAreDropped() async {
        let factory = ChannelMockFactory()
        let controller = makeController(factory: factory)
        await controller.prepare()

        controller.micSink(buffer(value: 1))
        await controller.flush()
        let before = await factory.mic.appendedFirstSamples.count

        controller.micSink(buffer(value: 99))
        // Give a (hypothetical) stray ingest hop ample time to land.
        try? await Task.sleep(nanoseconds: 100_000_000)

        let after = await factory.mic.appendedFirstSamples.count
        XCTAssertEqual(
            after, before,
            "a buffer delivered after flush() must be dropped, not ingested into the flushed pipeline",
        )
    }

    // MARK: - 3. Bounded buffering under a stalled pipeline

    /// When the pipeline stalls (slow inference), the feed must NOT queue
    /// unboundedly — it keeps the newest buffers and drops the oldest, so a
    /// stall degrades captions instead of growing memory without limit.
    func testStalledPipelineBoundsBufferingAndKeepsNewest() async {
        let factory = ChannelMockFactory()
        let controller = makeController(factory: factory)
        await controller.prepare()

        // Park the pipeline inside its first ingest, then pile up deliveries.
        await factory.mic.setBlockNextProcess(true)
        controller.micSink(buffer(value: 0))
        await factory.mic.waitUntilBlocked()

        let total = 80
        for i in 1 ..< total {
            controller.micSink(buffer(value: Float(i), sampleCount: 16000))
        }
        await factory.mic.releaseProcess()
        await controller.flush()

        let appended = await factory.mic.appendedFirstSamples
        XCTAssertLessThan(
            appended.count, total,
            "a stalled pipeline must drop buffers instead of queueing without bound",
        )
        XCTAssertEqual(
            appended.last, Float(total - 1),
            "the newest delivery must survive the drop (oldest are discarded first)",
        )
        // Beyond the first (parked) buffer, the survivors must be the newest
        // contiguous run — proving drops happened at the old end only.
        let tail = Array(appended.dropFirst())
        if let first = tail.first {
            let expected = Array(stride(from: first, through: Float(total - 1), by: 1))
            XCTAssertEqual(tail, expected, "kept buffers must be the newest contiguous run, in order")
        } else {
            XCTFail("at least the newest buffers must have been ingested after release")
        }
    }

    func testFeedKeepsFixtureBurstForSmallAndLargeBuffers() async {
        // 176 × 4530 and 1360 × 587 cover the 49.8 s fixture at 16 kHz with two buffer shapes.
        for (sampleCount, bufferCount) in [(176, 4530), (1360, 587)] {
            // The fixture arrives much faster than real time; keep its lossless contract.
            let feed = CaptionChannelFeed(maxQueuedSeconds: 60)
            let pipeline = RecordingCaptionPipeline()
            await feed.bind(to: pipeline)
            feed.sink(buffer(value: 0, sampleCount: sampleCount))
            await pipeline.waitUntilBlocked()

            for i in 1 ..< bufferCount {
                feed.sink(buffer(value: Float(i), sampleCount: sampleCount))
            }
            await pipeline.release()
            await feed.retire()

            let events = await pipeline.events
            XCTAssertEqual(events.count, bufferCount)
            XCTAssertEqual(events.first, .buffer(0))
            XCTAssertEqual(events.last, .buffer(Float(bufferCount - 1)))
        }
    }

    func testDurationOverflowResetsBeforeNewestAudioAndReportsBacklog() async {
        for sampleCount in [176, 1360] {
            let feed = CaptionChannelFeed(maxQueuedSeconds: 60)
            let pipeline = RecordingCaptionPipeline()
            await feed.bind(to: pipeline)
            feed.sink(buffer(value: 0, sampleCount: sampleCount))
            await pipeline.waitUntilBlocked()

            let bufferCount = 61 * 16000 / sampleCount + 1
            for i in 1 ..< bufferCount {
                feed.sink(buffer(value: Float(i), sampleCount: sampleCount))
            }
            await pipeline.release()
            await feed.retire()

            let events = await pipeline.events
            XCTAssertEqual(events.first, .buffer(0))
            XCTAssertEqual(events.dropFirst().first, .reset)
            let tail = events.dropFirst(2)
            let retainedSamples = tail.count * sampleCount
            XCTAssertLessThanOrEqual(retainedSamples, 60 * 16000)
            XCTAssertGreaterThan(retainedSamples, 60 * 16000 - sampleCount)
            let firstRetained = bufferCount - tail.count
            XCTAssertTrue(zip(tail, firstRetained ..< bufferCount).allSatisfy { event, index in
                event == .buffer(Float(index))
            })
            let backlog = await pipeline.peakBacklogSeconds
            XCTAssertGreaterThanOrEqual(backlog, 59)
        }
    }

    func testFeedDropsOldestOnOverflowWithOneResetAndCountsDrops() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 5)
        let pipeline = RecordingCaptionPipeline()
        await feed.bind(to: pipeline)
        feed.sink(buffer(value: 0, sampleCount: 16000))
        await pipeline.waitUntilBlocked()

        // A 0.5 s first buffer makes the count seconds, not buffers.
        feed.sink(buffer(value: 1, sampleCount: 8000))
        for i in 2 ... 7 {
            feed.sink(buffer(value: Float(i), sampleCount: 16000))
        }
        await pipeline.release()
        let drops = await feed.retire()

        let events = await pipeline.events
        XCTAssertEqual(events, [
            .buffer(0), .reset,
            .buffer(3), .buffer(4), .buffer(5), .buffer(6), .buffer(7),
        ])
        XCTAssertEqual(drops, CaptionQueueDrops(seconds: 1.5, gaps: 1))
    }

    // MARK: - 4. Feed rebinds for the next recording

    /// `flush()` retires the feed; `prepareForNextRecording()` must arm a
    /// fresh one so the next recording's sink deliveries flow again (the EOU
    /// sessions are kept across recordings, so this pins the re-arm, not a
    /// rebuild).
    func testFeedRebindsForNextRecording() async {
        let factory = ChannelMockFactory()
        let controller = makeController(factory: factory)
        await controller.prepare()

        controller.micSink(buffer(value: 1))
        await controller.flush()
        let before = await factory.mic.appendedFirstSamples.count

        await controller.prepareForNextRecording()
        controller.micSink(buffer(value: 7))

        await waitFor { await factory.mic.appendedFirstSamples.count > before }
        let appended = await factory.mic.appendedFirstSamples
        XCTAssertEqual(
            appended.last, 7,
            "after prepareForNextRecording() the sink must feed the (kept) pipeline again",
        )
    }

    // MARK: - 5. Dropping the controller stops the feed

    /// The coordinator drops the controller on a settings change
    /// (`controller = nil`), possibly mid-recording, while the recorder still
    /// holds the sink closures. The feed must die with its owner: no further
    /// deliveries may reach the pipeline (and no orphaned consumer may keep
    /// burning inference on discarded results). The old Task-per-buffer sinks
    /// got this via `[weak self]`; the slot-capturing sinks need the feed's
    /// deinit to cancel the consumer and finish the stream.
    func testDroppingControllerStopsTheFeed() async {
        let factory = ChannelMockFactory()
        var controller: LiveTranscriptionController? = makeController(factory: factory)
        await controller?.prepare()
        guard let sink = controller?.micSink else {
            XCTFail("controller must vend a mic sink after prepare()")
            return
        }

        sink(buffer(value: 1))
        await waitFor { await factory.mic.appendedFirstSamples.count == 1 }
        let before = await factory.mic.appendedFirstSamples.count
        XCTAssertEqual(before, 1, "the armed feed must deliver while the controller is alive")

        controller = nil // settings change: coordinator rebuilds the controller

        sink(buffer(value: 2))
        try? await Task.sleep(nanoseconds: 100_000_000)
        let after = await factory.mic.appendedFirstSamples.count
        XCTAssertEqual(
            after, before,
            "a dropped controller must stop its feed — no further buffers may reach the pipeline",
        )
    }

    /// The controller's default feed bound is what the app runs with: a
    /// stall of more than 10 s drops the oldest audio instead of letting captions lag.
    func testControllerDefaultBoundKeepsNewestTenSeconds() async {
        let factory = ChannelMockFactory()
        let controller = makeController(factory: factory)
        await controller.prepare()

        await factory.mic.setBlockNextProcess(true)
        controller.micSink(buffer(value: 0))
        await factory.mic.waitUntilBlocked()

        for i in 1 ... 16 {
            controller.micSink(buffer(value: Float(i), sampleCount: 16000))
        }
        await factory.mic.releaseProcess()
        await controller.flush()

        // Only the newest 10 s (7-16) survive the stall.
        let appended = await factory.mic.appendedFirstSamples
        XCTAssertEqual(appended, [0] + (7 ... 16).map(Float.init))
    }

    func testHoldingDeliversEverySampleExactlyOnce() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 5)
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await feed.hold()
        func numbered(_ range: Range<Int>) -> LiveAudioBuffer {
            LiveAudioBuffer(samples: range.map(Float.init), channelCount: 1, sampleRate: 16000, hostTime: 0)
        }
        feed.sink(numbered(0 ..< 20))
        feed.sink(numbered(20 ..< 40))
        feed.installHeld(to: pipeline)
        feed.sink(numbered(40 ..< 60))
        await feed.retire()
        let samples = await pipeline.samples
        XCTAssertEqual(samples, (0 ..< 60).map(Float.init))
    }

    func testHoldingKeepsNumberedSamplesDuringDetectionAndCatchUp() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 5)
        let pipeline = RecordingCaptionPipeline()
        await feed.hold()
        func numbered(_ range: Range<Int>) -> LiveAudioBuffer {
            LiveAudioBuffer(samples: range.map(Float.init), channelCount: 1, sampleRate: 16000, hostTime: 0)
        }
        // Twelve seconds of capture while detection/preparation is pending.
        for second in 0 ..< 12 {
            feed.sink(numbered(second * 16000 ..< (second + 1) * 16000))
        }
        feed.installHeld(to: pipeline)
        await pipeline.waitUntilBlocked()
        // Installing must not shrink the bound while held audio is catching up.
        feed.sink(numbered(12 * 16000 ..< 13 * 16000))
        await pipeline.release()
        await feed.retire()

        let samples = await pipeline.samples
        let expected: [Float] = (0 ..< 13 * 16000).map { Float($0) }
        XCTAssertEqual(samples.count, expected.count)
        XCTAssertEqual(samples, expected, "every held sample must arrive in order, exactly once")
        let events = await pipeline.events
        XCTAssertFalse(events.contains(.reset), "replay must not introduce an audio gap")
    }

    func testHoldingAppliesFreshTransformToReplayAndLiveAudio() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 5)
        let pipeline = RecordingCaptionPipeline()
        await feed.hold()
        feed.sink(buffer(value: 0))
        feed.sink(buffer(value: 10))
        feed.installHeld(to: pipeline) {
            var ordinal: Float = 0
            return { input in
                defer { ordinal += 1 }
                return LiveAudioBuffer(
                    samples: [input.samples[0] + ordinal], channelCount: 1,
                    sampleRate: input.sampleRate, hostTime: input.hostTime,
                )
            }
        }
        await pipeline.waitUntilBlocked()
        feed.sink(buffer(value: 20))
        await pipeline.release()
        await feed.retire()
        let events = await pipeline.events
        XCTAssertEqual(events, [.buffer(0), .buffer(11), .buffer(22)])
    }

    func testReplayingHeldTailResetsBeforeNewestSecondsThenLiveAudio() async {
        // The production bound: the replayed tail and the next buffer fit under it.
        let feed = CaptionChannelFeed(maxQueuedSeconds: 10)
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await feed.hold()
        for index in 1 ... 12 {
            feed.sink(buffer(value: Float(index), sampleCount: 16000))
        }
        feed.installHeld(to: pipeline, replayLast: 8)
        feed.sink(buffer(value: 13, sampleCount: 16000))
        await feed.retire()
        let events = await pipeline.events
        XCTAssertEqual(events, [.reset] + (5 ... 13).map { .buffer(Float($0)) })
    }

    func testReplayingNoHeldAudioResetsBeforeFirstLiveBuffer() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 5)
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await feed.hold()
        feed.sink(buffer(value: 1))
        feed.sink(buffer(value: 2))
        feed.installHeld(to: pipeline, replayLast: 0)
        feed.sink(buffer(value: 3))
        await feed.retire()
        let events = await pipeline.events
        XCTAssertEqual(events, [.reset, .buffer(3)])
    }

    func testHoldingQueueRemainsBoundedAtSixtySeconds() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 5)
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await feed.hold()
        for index in 1 ... 62 {
            feed.sink(buffer(value: Float(index), sampleCount: 16000))
        }
        feed.installHeld(to: pipeline)
        await feed.retire()
        let events = await pipeline.events
        // Overflow drops only the oldest excess, as in a bound feed.
        XCTAssertEqual(events, [.reset] + (3 ... 62).map { .buffer(Float($0)) })
    }

    func testHoldingRestoresNormalBoundAfterCatchUp() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 5)
        let pipeline = RecordingCaptionPipeline()
        await feed.hold()
        feed.sink(buffer(value: 0, sampleCount: 16000))
        feed.installHeld(to: pipeline)
        await pipeline.waitUntilBlocked() // Held queue is now empty.
        for index in 1 ... 7 {
            feed.sink(buffer(value: Float(index), sampleCount: 16000))
        }
        await pipeline.release()
        await feed.retire()
        let events = await pipeline.events
        XCTAssertEqual(events, [.buffer(0), .reset] + (3 ... 7).map { .buffer(Float($0)) })
    }

    func testStopDuringHoldingPreventsLateInstallation() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 5)
        let pipeline = RecordingCaptionPipeline(blockFirst: false)
        await feed.hold()
        feed.sink(buffer(value: 1))
        feed.closeAcceptance()
        feed.installHeld(to: pipeline)
        feed.sink(buffer(value: 2))
        await feed.retire()
        let events = await pipeline.events
        XCTAssertTrue(events.isEmpty)
    }

    func testCancelStopsQueuedProbeAudioBeforeRetirement() async {
        let feed = CaptionChannelFeed(maxQueuedSeconds: 5)
        let pipeline = RecordingCaptionPipeline()
        await feed.bind(to: pipeline)
        feed.sink(buffer(value: 1))
        await pipeline.waitUntilBlocked()
        feed.sink(buffer(value: 2))
        feed.cancel()
        feed.sink(buffer(value: 3))
        await pipeline.release()
        await feed.retire()
        let events = await pipeline.events
        XCTAssertEqual(events, [.buffer(1)])
    }

    // MARK: - Helpers

    private func makeController(factory: ChannelMockFactory) -> LiveTranscriptionController {
        let eouFactory: LiveTranscriptionController.EouSessionFactory = { factory.make() }
        return LiveTranscriptionController(
            engine: nil,
            vad: FluidVAD(threshold: 0.5),
            captions: LiveCaptionsState(),
            speakerMatcher: FakeLiveSpeakerMatcher(),
            engineLanguage: "en",
            eouSessionFactory: eouFactory,
        )
    }

    /// A 16-sample 16 kHz mono buffer whose samples all carry `value` so the
    /// mock can identify it by its first sample.
    private func buffer(value: Float, sampleCount: Int = 16) -> LiveAudioBuffer {
        LiveAudioBuffer(
            samples: [Float](repeating: value, count: sampleCount),
            channelCount: 1,
            sampleRate: 16000,
            hostTime: 0,
        )
    }
}

// MARK: - Test doubles

/// Hands the mic mock to the first factory call and the app mock to the
/// second — matching `buildEnglishStreamingPipelines`' construction order.
@MainActor
private final class ChannelMockFactory {
    let mic = MockFeedAsrManager()
    let app = MockFeedAsrManager()
    private var calls = 0

    func make() -> any EouStreamingAsrManaging {
        calls += 1
        return calls == 1 ? mic : app
    }
}

/// EOU-manager mock that records the first sample of every `appendAudio`
/// buffer (the feed tests tag each buffer with a distinct constant value) and
/// the append count at the moment `finish()` runs. `processBufferedAudio()`
/// can park once on a gate so a test can pile deliveries onto a stalled
/// pipeline deterministically.
private actor MockFeedAsrManager: EouStreamingAsrManaging {
    private(set) var appendedFirstSamples: [Float] = []
    private(set) var appendedCountAtFinish = -1

    private var blockNextProcess = false
    private var processContinuation: CheckedContinuation<Void, Never>?
    private var blockedWaiters: [CheckedContinuation<Void, Never>] = []

    func setBlockNextProcess(_ value: Bool) {
        blockNextProcess = value
    }

    /// Suspends until `processBufferedAudio()` has actually parked.
    func waitUntilBlocked() async {
        if processContinuation != nil { return }
        await withCheckedContinuation { blockedWaiters.append($0) }
    }

    func releaseProcess() {
        processContinuation?.resume()
        processContinuation = nil
    }

    // MARK: EouStreamingAsrManaging

    func loadModels() {}

    func appendAudio(_ buffer: AVAudioPCMBuffer) {
        if let channel = buffer.floatChannelData, buffer.frameLength > 0 {
            appendedFirstSamples.append(channel[0][0])
        }
    }

    func processBufferedAudio() async {
        guard blockNextProcess else { return }
        blockNextProcess = false
        await withCheckedContinuation { continuation in
            processContinuation = continuation
            for waiter in blockedWaiters {
                waiter.resume()
            }
            blockedWaiters.removeAll()
        }
    }

    func finish() -> String {
        appendedCountAtFinish = appendedFirstSamples.count
        return ""
    }

    func reset() {}

    func setPartialCallback(_: @Sendable (String) -> Void) {}
    func setEouCallback(_: @Sendable (String) -> Void) {}

    func getEouTimestampsMs() -> [Int] {
        []
    }
}
