@testable import Audio
import AudioTapLib
@testable import Core
import Foundation
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// A recording that starts while the last one's captions still decode: the recorder
/// starts at once, whatever that decode takes, and the two calls' captions stay apart.
@MainActor
final class RecordingStartCaptionBacklogTests: XCTestCase {
    /// Emits a final naming each buffer it ingests, and "tail" when flushed. Ingesting
    /// parks until `release()` when built to, like a decode that hangs.
    private actor Pipeline: LiveCaptionPipeline {
        private let sink: StreamingTranscriber.EventSink
        private var parks: Bool
        private var parksFlush = false
        private var parked: CheckedContinuation<Void, Never>?
        private(set) var isParked = false
        private(set) var heard: [Float] = []

        init(parks: Bool, sink: @escaping StreamingTranscriber.EventSink) {
            self.parks = parks
            self.sink = sink
        }

        func ingest(_ buffer: LiveAudioBuffer, backlog _: @Sendable () -> TimeInterval) async {
            if parks {
                isParked = true
                await withCheckedContinuation { parked = $0 }
            }
            heard.append(buffer.samples[0])
            sink(.finalized(text: "heard \(buffer.samples[0])", audio: []))
        }

        func reset() {}

        func flush() async {
            if !heard.isEmpty { sink(.finalized(text: "tail", audio: [])) }
            if parksFlush {
                isParked = true
                await withCheckedContinuation { parked = $0 }
            }
        }

        func park() {
            parks = true
        }

        /// Lets the buffer through and parks again once the flush emitted the tail.
        func releaseIntoFlush() {
            release()
            parksFlush = true
        }

        func release() {
            parks = false
            parksFlush = false
            isParked = false
            parked?.resume()
            parked = nil
        }
    }

    /// The app pipelines the coordinator built, and whether the next one parks.
    private final class Built {
        var app: [Pipeline] = []
        var parkNext = true

        func make(_ channel: LiveCaptionChannel, _ sink: @escaping StreamingTranscriber.EventSink) -> Pipeline {
            let pipeline = Pipeline(parks: channel == .app && parkNext, sink: sink)
            if channel == .app {
                app.append(pipeline)
                parkNext = false
            }
            return pipeline
        }
    }

    /// What the coordinator reads while a test runs.
    private final class Conditions {
        var recorderStarts = true
        /// A recorder that does not start, whatever `recorderStarts` says.
        var failing: DualSourceRecorder?
        var liveEnabled = true
        var overlayEnabled = true
        var transcriptFileEnabled = true
        /// Runs as a recording's reset opens its transcript.
        var onTranscriptOpen: (() -> Void)?
    }

    private let built = Built()
    private let captions = LiveCaptionsState()
    private let conditions = Conditions()
    private lazy var directory = makeTempFile(suffix: "-RecordingStartCaptionBacklog")

    override func setUp() async throws {
        try await super.setUp()
        built.parkNext = true
    }

    override func tearDown() async throws {
        for pipeline in built.app {
            await pipeline.release()
        }
        try await super.tearDown()
    }

    /// `kept`: one streaming session serves every recording (Nemotron) instead of
    /// pipelines rebuilt for each (re-transcribe).
    private func makeCoordinator(
        kept: Bool = false, engine: any TranscribingEngine = MockStreamingEngine(),
    ) async -> LiveTranscriptionCoordinator {
        let coordinator = LiveTranscriptionCoordinator(
            captions: captions,
            liveEnabled: { [conditions] in conditions.liveEnabled },
            engineSupportsLive: { true },
            engineLanguage: { kept ? "de" : nil },
            verboseDiagnostics: { false },
            transcriptFileEnabled: { [conditions] in
                conditions.onTranscriptOpen?()
                return conditions.transcriptFileEnabled
            },
            transcriptDirectory: directory,
            overlayEnabled: { [conditions] in conditions.overlayEnabled },
            recorderStarted: { [conditions] in conditions.recorderStarts && conditions.failing !== $0 },
            makeController: { [built] engine, captions, language, _ in
                LiveTranscriptionController(
                    engine: engine, vad: FluidVAD(threshold: 0.5), captions: captions,
                    speakerMatcher: FakeLiveSpeakerMatcher(), engineLanguage: language,
                    nemotronPipelineFactory: { _, _, makeSink in
                        (built.make(.mic, makeSink(.mic)), built.make(.app, makeSink(.app)))
                    },
                    reTranscribePipelineFactory: { channel, _, sink in built.make(channel, sink) },
                )
            },
        )
        // The pipelines `prepare()` builds serve no recording unless they are kept.
        built.parkNext = kept
        coordinator.beginPrewarm { engine }
        await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(5))
        XCTAssertEqual(coordinator.warmup, .ready, "precondition")
        built.parkNext = !kept
        return coordinator
    }

    /// Recording 1, its app pipeline parked on a buffer until released.
    private func startRecordingWithAHangingDecode(_ coordinator: LiveTranscriptionCoordinator) async throws -> (Pipeline, URL) {
        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        let pipeline = try XCTUnwrap(built.app.last)
        let sink = try XCTUnwrap(recorder.appLiveSink)
        sink(Self.buffer(0.1))
        await waitFor { await pipeline.isParked }
        let isParked = await pipeline.isParked
        XCTAssertTrue(isParked, "precondition: recording 1's decode hangs")
        return try (pipeline, XCTUnwrap(transcripts().first))
    }

    /// Fails, and releases `hanging` so the test ends, when the attach waits for it.
    @discardableResult
    private func attachWithoutWaiting(
        _ coordinator: LiveTranscriptionCoordinator, hanging: Pipeline, line: UInt = #line,
    ) async -> DualSourceRecorder {
        let recorder = DualSourceRecorder()
        let attached = await StandaloneCaptionsFixture.raceTimeout(.seconds(20), operation: {
            await coordinator.attachSinks(to: recorder)
        }, onTimeout: {
            Task { await hanging.release() }
        })
        XCTAssertTrue(attached, "the recorder starts while the last recording's captions still decode", line: line)
        return recorder
    }

    /// Sends `value` until the running pipeline heard it: its feeds open with the deferred reset.
    private func assertCaptioned(_ value: Float, by recorder: DualSourceRecorder, line: UInt = #line) async throws {
        let sink = try XCTUnwrap(recorder.appLiveSink, line: line)
        let pipelines = built
        await waitFor({
            sink(Self.buffer(value))
            return await pipelines.app.last?.heard.contains(value) == true
        }, timeout: .seconds(5))
        let heard = await pipelines.app.last?.heard ?? []
        XCTAssertTrue(heard.contains(value), "the new recording's captions run once the old ones are done", line: line)
    }

    // MARK: - Stop, then the next recording

    func testTheNextRecordingStartsWhileTheLastOnesFlushHangs() async throws {
        let coordinator = await makeCoordinator()
        let (hanging, first) = try await startRecordingWithAHangingDecode(coordinator)
        let stop = Task { await coordinator.flush() }
        await waitFor(!coordinator.recordingCaptionsRunning)

        let second = await attachWithoutWaiting(coordinator, hanging: hanging)
        XCTAssertTrue(coordinator.recordingHasCaptions)

        await hanging.release()
        await stop.value
        try await assertCaptioned(0.3, by: second)
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertEqual(try lines(first), ["start", "heard 0.1", "tail", "end"])
    }

    /// The second recording is over before its captions could begin; the third gets its own.
    func testAStopDuringTheWaitLeavesTheRecordingAfterItCaptioned() async throws {
        let coordinator = await makeCoordinator()
        let (hanging, first) = try await startRecordingWithAHangingDecode(coordinator)
        let firstStop = Task { await coordinator.flush() }
        await waitFor(!coordinator.recordingCaptionsRunning)
        await attachWithoutWaiting(coordinator, hanging: hanging)
        XCTAssertTrue(coordinator.captionsWaiting)
        let secondStop = Task { await coordinator.flush() }
        await waitFor(!coordinator.recordingCaptionsRunning)
        XCTAssertFalse(coordinator.captionsWaiting, "a recording that ended waits for nothing")

        let third = await attachWithoutWaiting(coordinator, hanging: hanging)

        await hanging.release()
        await firstStop.value
        await secondStop.value
        try await assertCaptioned(0.3, by: third)
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertEqual(try transcripts().count, 2, "no file for the second")
        XCTAssertEqual(try lines(first), ["start", "heard 0.1", "tail", "end"])
        XCTAssertTrue(coordinator.hasOpenTranscriptFile)
    }

    /// The bar does not show the last recording's lines as the new one's, neither those
    /// already there nor those still decoded.
    func testTheBarIsClearedWhileTheCaptionsWait() async throws {
        let coordinator = await makeCoordinator()
        built.parkNext = false
        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        let first = try XCTUnwrap(transcripts().first)
        XCTAssertFalse(coordinator.captionsWaiting)
        let pipeline = try XCTUnwrap(built.app.last)
        recorder.appLiveSink?(Self.buffer(0.1))
        await waitFor(captions.recentFinals.map(\.text) == ["heard 0.1"])
        XCTAssertEqual(captions.recentFinals.map(\.text), ["heard 0.1"], "precondition")
        await pipeline.park()
        recorder.appLiveSink?(Self.buffer(0.2))
        await waitFor { await pipeline.isParked }

        let next = await attachWithoutWaiting(coordinator, hanging: pipeline)

        XCTAssertTrue(coordinator.captionsWaiting)
        XCTAssertTrue(captions.recentFinals.isEmpty)
        // Its late lines, before the reset behind the flush clears the bar again.
        await pipeline.releaseIntoFlush()
        await waitFor((try? lines(first))?.last == "tail")
        XCTAssertEqual(try lines(first), ["start", "heard 0.1", "heard 0.2", "tail"])
        XCTAssertTrue(coordinator.captionsWaiting)
        XCTAssertTrue(captions.recentFinals.isEmpty, "the last recording's late lines are not the new one's")
        await pipeline.release()
        try await assertCaptioned(0.3, by: next)
        XCTAssertFalse(coordinator.captionsWaiting)
        await waitFor(captions.recentFinals.last?.text == "heard 0.3")
        XCTAssertEqual(captions.recentFinals.last?.text, "heard 0.3")
    }

    /// Hidden bar and no transcript file: the captions will be paused, so none are announced.
    func testNothingIsAnnouncedWhenTheCaptionsWillBePaused() async throws {
        let coordinator = await makeCoordinator()
        let (hanging, _) = try await startRecordingWithAHangingDecode(coordinator)
        await attachWithoutWaiting(coordinator, hanging: hanging)
        XCTAssertTrue(coordinator.captionsWaiting)

        conditions.overlayEnabled = false
        XCTAssertTrue(coordinator.captionsWaiting, "the transcript file reads them")
        conditions.transcriptFileEnabled = false
        XCTAssertFalse(coordinator.captionsWaiting)

        await hanging.release()
        await coordinator.waitForCaptionBacklog()
        XCTAssertTrue(coordinator.captionsPaused)
    }

    /// No stop follows a start that failed, so its capture is still open for the next recording.
    func testARecordingAfterAFailedStartIsCaptioned() async throws {
        let coordinator = await makeCoordinator()
        built.parkNext = false
        conditions.recorderStarts = false
        await coordinator.attachSinks(to: DualSourceRecorder())
        await waitFor(!coordinator.recordingHasCaptions)
        XCTAssertFalse(coordinator.recordingHasCaptions, "precondition: the start failed")
        conditions.recorderStarts = true

        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)

        try await assertCaptioned(0.3, by: recorder)
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertFalse(coordinator.captionsWaiting)
        XCTAssertTrue(coordinator.hasOpenTranscriptFile)
        XCTAssertEqual(try transcripts().count, 1, "no file for the start that failed")
    }

    /// The next recording attaches before the failed start is noticed: what goes is the failed
    /// start's transcript, not the one open by then.
    func testAFailedStartNoticedLateRemovesOnlyItsOwnTranscript() async throws {
        let coordinator = await makeCoordinator()
        built.parkNext = false
        let failing = DualSourceRecorder()
        conditions.failing = failing
        await coordinator.attachSinks(to: failing)
        let own = try XCTUnwrap(transcripts().first)

        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        XCTAssertEqual(try transcripts(), [own], "precondition: the failed start is not noticed yet")

        try await assertCaptioned(0.3, by: recorder)
        await coordinator.waitForCaptionBacklog()
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertTrue(coordinator.hasOpenTranscriptFile, "the running recording keeps its transcript")
        // By count: a file opened in the same second takes the removed one's name.
        XCTAssertEqual(try transcripts().count, 1, "nothing is left of the start that failed")
    }

    /// The stop-time flush of a recording runs only after the next one attached.
    func testALateStopFlushLeavesTheNextRecordingsCaptionsRunning() async throws {
        let coordinator = await makeCoordinator()
        built.parkNext = false
        let firstRecorder = DualSourceRecorder()
        await coordinator.attachSinks(to: firstRecorder)
        let first = try XCTUnwrap(transcripts().first)
        try await assertCaptioned(0.1, by: firstRecorder)
        let ended = coordinator.recordingGeneration

        let next = DualSourceRecorder()
        await coordinator.attachSinks(to: next)
        await coordinator.flush(endingRecording: ended)

        try await assertCaptioned(0.3, by: next)
        XCTAssertTrue(coordinator.recordingHasCaptions)
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertTrue(coordinator.hasOpenTranscriptFile)
        let lines = try lines(first)
        XCTAssertEqual(lines.suffix(2), ["tail", "end"], "the recording that ended is complete")
    }

    /// Without a backlog there is nothing to wait for, so the captions miss nothing.
    func testAfterAFinishedFlushTheCaptionsAreReadyAtTheRecordersStart() async throws {
        let coordinator = await makeCoordinator()
        built.parkNext = false
        await coordinator.attachSinks(to: DualSourceRecorder())
        await coordinator.flush()

        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        recorder.appLiveSink?(Self.buffer(0.2))

        let pipeline = try XCTUnwrap(built.app.last)
        await waitFor { await pipeline.heard == [0.2] }
        let heard = await pipeline.heard
        XCTAssertEqual(heard, [0.2], "the first buffer of the recording is captioned")
    }

    // MARK: - Call split

    /// The next call's first audio arrives while the last call's decode hangs. It is in
    /// neither transcript, and what comes after the reset is in its own.
    private func assertASplitKeepsTheCallsApart(kept: Bool) async throws {
        let coordinator = await makeCoordinator(kept: kept)
        let (hanging, first) = try await startRecordingWithAHangingDecode(coordinator)

        let recorder = await attachWithoutWaiting(coordinator, hanging: hanging)
        recorder.appLiveSink?(Self.buffer(0.2))
        XCTAssertEqual(try transcripts(), [first], "the next call's file opens after the last call's lines")

        await hanging.release()
        try await assertCaptioned(0.3, by: recorder)
        await coordinator.flush()
        await coordinator.transcriptEnds.waitForAll()

        XCTAssertEqual(try lines(first), ["start", "heard 0.1", "tail", "end"], "the last call, whole and alone")
        let second = try XCTUnwrap(transcripts().first { $0 != first })
        let secondLines = try lines(second)
        XCTAssertEqual(Set(secondLines), ["start", "heard 0.3", "tail", "end"])
        XCTAssertEqual(secondLines.first, "start")
        XCTAssertEqual(secondLines.last, "end")
    }

    func testASplitDoesNotWaitAndKeepsTheCallsApart() async throws {
        try await assertASplitKeepsTheCallsApart(kept: false)
    }

    /// A kept session holds the last call's tail itself until it is flushed.
    func testASplitOnAKeptSessionDoesNotWaitAndKeepsTheCallsApart() async throws {
        try await assertASplitKeepsTheCallsApart(kept: true)
        XCTAssertEqual(built.app.count, 1, "the session is kept")
    }

    func testSeveralSplitsInARowDoNotWaitAndOnlyTheLastIsCaptioned() async throws {
        let coordinator = await makeCoordinator()
        let (hanging, first) = try await startRecordingWithAHangingDecode(coordinator)

        await attachWithoutWaiting(coordinator, hanging: hanging)
        await attachWithoutWaiting(coordinator, hanging: hanging)
        let last = await attachWithoutWaiting(coordinator, hanging: hanging)

        await hanging.release()
        try await assertCaptioned(0.4, by: last)
        await coordinator.flush()
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertEqual(try transcripts().count, 2, "no file for the calls that ended before their captions began")
        XCTAssertEqual(try lines(first), ["start", "heard 0.1", "tail", "end"])
    }

    /// The next recording attaches while the one before is still being set up, past the
    /// flush: two resets at once would mix up their feeds and leave a stray transcript.
    func testARecordingAttachedDuringAnothersResetWaitsItsTurn() async throws {
        // Its language detection makes the reset suspend after opening the transcript.
        let coordinator = await makeCoordinator(engine: ProbeEngine())
        await coordinator.attachSinks(to: DualSourceRecorder())
        var attached = false
        conditions.onTranscriptOpen = { [conditions] in
            conditions.onTranscriptOpen = nil
            Task { @MainActor in
                await coordinator.attachSinks(to: DualSourceRecorder())
                attached = true
            }
        }
        await coordinator.attachSinks(to: DualSourceRecorder())
        await waitFor(attached)
        XCTAssertTrue(attached)
        await coordinator.waitForCaptionBacklog()
        await coordinator.transcriptEnds.waitForAll()

        XCTAssertTrue(coordinator.hasOpenTranscriptFile, "the last recording is captioned")
        XCTAssertEqual(try transcripts().count, 2, "the first and the last; the one between ended before its captions began")
    }

    /// The next call's start fails: what is removed is its own transcript, not the last call's.
    func testASplitWhoseNextStartFailsKeepsTheLastCallsTranscript() async throws {
        let coordinator = await makeCoordinator()
        let (hanging, first) = try await startRecordingWithAHangingDecode(coordinator)

        conditions.recorderStarts = false
        await attachWithoutWaiting(coordinator, hanging: hanging)
        await waitFor(!coordinator.recordingHasCaptions)
        XCTAssertFalse(coordinator.recordingHasCaptions, "precondition: the start failed")
        await hanging.release()
        await coordinator.waitForCaptionBacklog()
        await coordinator.transcriptEnds.waitForAll()

        XCTAssertEqual(try transcripts(), [first])
        XCTAssertEqual(try lines(first), ["start", "heard 0.1", "tail", "end"])
    }

    /// Nor does it cut the last call's transcript short.
    func testASplitIntoARecordingWithoutCaptionsDoesNotWait() async throws {
        let coordinator = await makeCoordinator()
        let (hanging, first) = try await startRecordingWithAHangingDecode(coordinator)
        conditions.liveEnabled = false

        let recorder = await attachWithoutWaiting(coordinator, hanging: hanging)

        XCTAssertNil(recorder.appLiveSink)
        XCTAssertFalse(coordinator.transcriptEnds.isEmpty, "a quit waits for the last call's lines")
        await hanging.release()
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertEqual(try lines(first), ["start", "heard 0.1", "tail", "end"])
        XCTAssertEqual(try transcripts(), [first])
    }

    // MARK: - Quit

    /// Quitting while the last call's decode hangs and the next call's reset waits for it:
    /// the quit has the last call's lines to wait for, and at the exit its file is ended.
    func testAQuitDuringTheDeferredResetEndsTheLastCallsTranscript() async throws {
        let coordinator = await makeCoordinator()
        let (hanging, first) = try await startRecordingWithAHangingDecode(coordinator)
        await attachWithoutWaiting(coordinator, hanging: hanging)
        XCTAssertFalse(coordinator.transcriptEnds.isEmpty, "a quit waits for the last call's lines")

        // The quit stops the running call, then its budget runs out.
        let stop = Task { await coordinator.flush() }
        await waitFor(!coordinator.recordingCaptionsRunning)
        coordinator.endTranscriptsNow()
        XCTAssertEqual(try lines(first), ["start", "end"])

        await hanging.release()
        await stop.value
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertEqual(try lines(first), ["start", "end"], "nothing follows the end")
        XCTAssertEqual(try transcripts(), [first], "no file for the call that ended before its captions began")
    }

    // MARK: - Helpers

    private static func buffer(_ value: Float) -> LiveAudioBuffer {
        LiveAudioBuffer(samples: [value, value], channelCount: 1, sampleRate: 16000, hostTime: 0)
    }

    private func transcripts() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).map(directory.appendingPathComponent)
    }

    /// Each line's text, or its type where it has none.
    private func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { line in
            let event = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            return try XCTUnwrap(event["text"] as? String ?? event["type"] as? String)
        }
    }
}
