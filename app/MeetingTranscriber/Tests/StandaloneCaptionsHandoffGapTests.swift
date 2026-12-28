import AppKit
@testable import Audio
import AudioTapLib
@testable import Core
import Foundation
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// A recording taking over from standalone captions while their caption model
/// still decodes what it buffered: the recorder must not wait for that backlog,
/// which on a slow machine kept it from starting for 30 s and more.
@MainActor
final class StandaloneCaptionsHandoffGapTests: XCTestCase {
    /// The caption pipelines the coordinator built, and whether the next one parks
    /// its first ingest until released.
    private final class Pipelines {
        var blockNext = false
        var app: [RecordingCaptionPipeline] = []
    }

    // swiftlint:disable:next implicitly_unwrapped_optional
    private var fixture: StandaloneCaptionsFixture!
    private let pipelines = Pipelines()

    override func setUp() async throws {
        try await super.setUp()
        fixture = try StandaloneCaptionsFixture("StandaloneCaptionsHandoffGapTests")
    }

    override func tearDown() async throws {
        for pipeline in pipelines.app {
            await pipeline.release()
        }
        fixture?.remove()
        fixture = nil
        try await super.tearDown()
    }

    private func makeCoordinator(
        recorderStarted: Bool = true, captionRecordings: Bool = true, transcriptFile: URL? = nil,
        settings: AppSettings? = nil, engineLanguage: @escaping () -> String? = { "ja" },
    ) async -> LiveTranscriptionCoordinator {
        let coordinator = fixture.makeCoordinator(
            recorderStarted: recorderStarted,
            captionRecordings: captionRecordings,
            engineLanguage: engineLanguage,
            transcriptFile: transcriptFile,
            overlayEnabled: { settings?.liveCaptionsOverlayEnabled ?? true },
            reTranscribePipelineFactory: { [pipelines] channel, _, _ in
                let pipeline = RecordingCaptionPipeline(blockFirst: pipelines.blockNext)
                if channel == .app { pipelines.app.append(pipeline) }
                return pipeline
            },
        )
        // Uncaptioned recordings build no controller until standalone captions ask for
        // one, so `.ready` would only come after the full timeout.
        if captionRecordings {
            await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(5))
        }
        return coordinator
    }

    /// Standalone captions running, their app pipeline parked on a buffer, so their
    /// stop-time flush cannot finish until `release()`.
    private func startBackloggedCaptions(
        coordinator: LiveTranscriptionCoordinator, settings: AppSettings? = nil,
    ) async throws -> (StandaloneCaptionsController, RecordingCaptionPipeline) {
        let (controller, _) = fixture.make(settings: settings, coordinator: coordinator)
        controller.setEnabled(true)
        await controller.settled()
        // Restarted once warm, so the capture runs on pipelines built after the flag.
        await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(5))
        pipelines.blockNext = true
        controller.restartIfCapturing()
        await controller.settled()
        pipelines.blockNext = false
        XCTAssertTrue(controller.isCapturing)
        let standalone = try XCTUnwrap(pipelines.app.last)
        let sink = try XCTUnwrap(fixture.stage.configurations.last?.appLiveSink)
        sink(Self.buffer(0.1))
        await standalone.waitUntilBlocked()
        return (controller, standalone)
    }

    /// Fails while `attachSinks` waits for the parked backlog, the 30 s gap measured live.
    private func attachWithoutWaiting(
        _ recorder: DualSourceRecorder,
        coordinator: LiveTranscriptionCoordinator,
        backlog: RecordingCaptionPipeline,
    ) async {
        let attached = await StandaloneCaptionsFixture.raceTimeout(.seconds(2), operation: {
            await coordinator.attachSinks(to: recorder)
        }, onTimeout: {
            Task { await backlog.release() }
        })
        XCTAssertTrue(attached, "the recorder starts while the captions still decode their backlog")
    }

    func testARecordingTakingOverStartsBeforeTheCaptionBacklogIsDecoded() async throws {
        let coordinator = await makeCoordinator()
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator)

        let recorder = DualSourceRecorder()
        await attachWithoutWaiting(recorder, coordinator: coordinator, backlog: standalone)
        let recordingSink = try XCTUnwrap(recorder.appLiveSink, "the recording is captioned")
        XCTAssertFalse(controller.isCapturing)

        // Once the backlog is decoded, the standalone tail is flushed and the
        // recording's captions run from its own audio.
        await standalone.release()
        await waitFor({ self.pipelines.app.last !== standalone }, timeout: .seconds(5))
        let recording = try XCTUnwrap(pipelines.app.last)
        XCTAssertNotIdentical(recording, standalone)
        await waitFor { await standalone.flushCount == 1 }
        let flushed = await standalone.flushCount
        XCTAssertEqual(flushed, 1, "the standalone tail is flushed before the recording's feeds bind")
        await waitFor {
            recordingSink(Self.buffer(0.2))
            return await recording.samples.contains(0.2)
        }
        let samples = await recording.samples
        XCTAssertTrue(samples.contains(0.2), "the recording's captions run once the backlog is decoded")
        XCTAssertFalse(samples.contains(0.1), "the standalone backlog stays out of the recording's captions")
    }

    /// Stopped before the backlog was decoded: its reset no longer runs, so nothing
    /// is bound to a recording that ended, and the capture comes back.
    func testARecordingStoppedBeforeTheBacklogIsDecodedHandsTheCaptureBack() async throws {
        let settings = fixture.makeSettings()
        let coordinator = await makeCoordinator(settings: settings)
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator, settings: settings)
        let recorder = DualSourceRecorder()
        await attachWithoutWaiting(recorder, coordinator: coordinator, backlog: standalone)
        let sessionsBefore = fixture.stage.sessions.count
        let pipelinesBefore = pipelines.app.count
        XCTAssertTrue(coordinator.recordingCaptionsRunning)

        let stop = Task { await coordinator.flush() }
        // The stop has begun before the backlog is let go, or the reset could run first.
        await waitFor(!coordinator.recordingCaptionsRunning)
        await standalone.release()
        await stop.value
        await controller.settled()

        XCTAssertEqual(pipelines.app.count, pipelinesBefore + 1, "only the capture that comes back builds one")
        let standaloneFlushes = await standalone.flushCount
        XCTAssertEqual(standaloneFlushes, 1, "the standalone tail is still flushed, once")
        XCTAssertFalse(coordinator.recordingHasCaptions)
        XCTAssertFalse(coordinator.captionsPaused)
        XCTAssertEqual(fixture.stage.sessions.count, sessionsBefore + 1)
        XCTAssertTrue(controller.isCapturing, "back once the recording's captions ended")

        // The stop left no recording behind: hiding the bar now is no recording's pause.
        settings.liveCaptionsOverlayEnabled = false
        await controller.settled()
        await waitFor(!controller.isCapturing)
        XCTAssertFalse(coordinator.captionsPaused, "no recording is paused once it ended")
    }

    /// A recording that ended before its deferred reset got to run has no captions to
    /// write, so the reset opens no transcript for it.
    func testARecordingStoppedBeforeTheBacklogIsDecodedLeavesNoTranscript() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-gap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = await makeCoordinator(transcriptFile: directory)
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator)
        await attachWithoutWaiting(DualSourceRecorder(), coordinator: coordinator, backlog: standalone)
        // Off, so no capture that comes back opens a file of its own.
        controller.setEnabled(false)
        let filesBefore = try Self.transcripts(in: directory)
        XCTAssertTrue(coordinator.recordingCaptionsRunning)

        let stop = Task { await coordinator.flush() }
        await waitFor(!coordinator.recordingCaptionsRunning)
        await standalone.release()
        await stop.value
        await coordinator.waitForCaptionBacklog()
        await controller.settled()

        XCTAssertEqual(try Self.transcripts(in: directory), filesBefore, "no file for the recording that is over")
        XCTAssertFalse(coordinator.hasOpenTranscriptFile)
        let open = try XCTUnwrap(filesBefore.last)
        await waitFor({ Self.isEnded(open) }, timeout: .seconds(5))
        XCTAssertTrue(Self.isEnded(open), "the standalone transcript still gets its end")
    }

    /// A failed start during the gap, with captions turned off meanwhile: once the
    /// deferred work is done, its transcript is removed and the unused model dropped.
    func testAFailedStartDuringTheGapLeavesNoFileAndDropsTheUnusedModel() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-gap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = await makeCoordinator(recorderStarted: false, captionRecordings: false, transcriptFile: directory)
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator)
        let filesBefore = try Self.transcripts(in: directory).count
        let sessionsBefore = fixture.stage.sessions.count

        await attachWithoutWaiting(DualSourceRecorder(), coordinator: coordinator, backlog: standalone)
        controller.setEnabled(false)
        await standalone.release()
        // The recording's deferred reset and the discard queued behind it.
        await coordinator.waitForCaptionBacklog()
        await waitFor({ coordinator.warmup == .idle }, timeout: .seconds(5))
        await controller.settled()

        XCTAssertEqual(coordinator.warmup, .idle, "nothing captions any more, so the model goes")
        XCTAssertEqual(try Self.transcripts(in: directory).count, filesBefore, "no file left for the failed recording")
        XCTAssertEqual(fixture.stage.sessions.count, sessionsBefore)
    }

    /// Idle work that runs while the failed recording's deferred reset still waits
    /// for the backlog must not drop the controller under it: a reset without its
    /// controller does nothing, and a recording that did start would lose its captions.
    func testIdleWorkDuringTheGapWaitsForTheDeferredResetBeforeDroppingTheModel() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-gap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = await makeCoordinator(recorderStarted: false, captionRecordings: false, transcriptFile: directory)
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator)
        let filesBefore = try Self.transcripts(in: directory).count

        await attachWithoutWaiting(DualSourceRecorder(), coordinator: coordinator, backlog: standalone)
        controller.setEnabled(false)
        // The moment the standalone flush's own task calls the idle work: its side of
        // the flush is over, so the captions no longer count as audio in use, while the
        // recording's reset still waits. Pinned here because which of the two runs
        // first is up to the scheduler.
        fixture.stage.holdsCaptions = { false }
        coordinator.applyIdleWork()
        XCTAssertNotEqual(coordinator.warmup, .idle, "the deferred reset still needs the controller")

        await standalone.release()
        await coordinator.waitForCaptionBacklog()
        await waitFor({ coordinator.warmup == .idle }, timeout: .seconds(5))
        await controller.settled()

        XCTAssertEqual(coordinator.warmup, .idle, "dropped once the deferred reset ran")
        XCTAssertEqual(try Self.transcripts(in: directory).count, filesBefore, "no file left for the failed recording")
    }

    /// The same moment, from the coordinator alone: the standalone flush's own idle
    /// work is the only caller, so it must come back once the deferred reset and the
    /// discard behind it ran, or nothing drops the unused model.
    func testTheFlushsIdleWorkDropsTheUnusedModelOnceTheDeferredResetRan() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-gap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = await makeCoordinator(recorderStarted: false, captionRecordings: false, transcriptFile: directory)
        coordinator.standaloneRequested = true
        _ = await coordinator.prepareSinks(forRecording: false)
        await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(5))
        pipelines.blockNext = true
        let prepared = await coordinator.prepareSinks(forRecording: false)
        let sinks = try XCTUnwrap(prepared)
        pipelines.blockNext = false
        let standalone = try XCTUnwrap(pipelines.app.last)
        sinks.app(Self.buffer(0.1))
        await standalone.waitUntilBlocked()
        let filesBefore = try Self.transcripts(in: directory).count

        let flush = coordinator.beginFinishingCaptions()
        coordinator.yieldStandaloneCapture = { _ in }
        await attachWithoutWaiting(DualSourceRecorder(), coordinator: coordinator, backlog: standalone)
        coordinator.standaloneRequested = false
        await standalone.release()
        await flush.value
        await coordinator.waitForCaptionBacklog()
        await waitFor({ coordinator.warmup == .idle }, timeout: .seconds(5))

        XCTAssertEqual(coordinator.warmup, .idle, "dropped once the deferred reset ran")
        XCTAssertEqual(try Self.transcripts(in: directory).count, filesBefore, "no file left for the failed recording")
    }

    /// A settings change in that window, from the coordinator alone, with captions still wanted: nothing
    /// but the drained queue runs the idle work again, so the deferred rebuild must
    /// land there, not wait for a stop that never comes.
    func testASettingsChangeDuringTheGapRebuildsOnceTheDeferredResetRan() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-gap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = fixture.makeSettings()
        // Observed, so a change reaches the coordinator; the captions stay on "ja".
        let language: () -> String? = { [settings] in
            _ = settings.parakeetLanguage
            return "ja"
        }
        let coordinator = await makeCoordinator(
            recorderStarted: false, captionRecordings: false, transcriptFile: directory, engineLanguage: language,
        )
        coordinator.standaloneRequested = true
        _ = await coordinator.prepareSinks(forRecording: false)
        await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(5))
        pipelines.blockNext = true
        let prepared = await coordinator.prepareSinks(forRecording: false)
        let sinks = try XCTUnwrap(prepared)
        pipelines.blockNext = false
        let standalone = try XCTUnwrap(pipelines.app.last)
        sinks.app(Self.buffer(0.1))
        await standalone.waitUntilBlocked()
        let filesBefore = try Self.transcripts(in: directory).count

        let flush = coordinator.beginFinishingCaptions()
        coordinator.yieldStandaloneCapture = { _ in }
        await attachWithoutWaiting(DualSourceRecorder(), coordinator: coordinator, backlog: standalone)
        settings.parakeetLanguage = settings.parakeetLanguage == "de" ? "en" : "de"
        await waitFor(coordinator.needsRewarmWhenIdle || coordinator.warmup != .ready) // deferred, or dropped
        XCTAssertTrue(coordinator.needsRewarmWhenIdle, "deferred: the deferred reset still needs the controller")

        await standalone.release()
        await flush.value
        await coordinator.waitForCaptionBacklog()
        await waitFor({ !coordinator.needsRewarmWhenIdle && coordinator.warmup == .ready }, timeout: .seconds(5))

        XCTAssertFalse(coordinator.needsRewarmWhenIdle, "applied once the deferred reset ran")
        XCTAssertEqual(coordinator.warmup, .ready, "rebuilt, since standalone captions still want the model")
        XCTAssertEqual(try Self.transcripts(in: directory).count, filesBefore, "no file left for the failed recording")
    }

    /// A settings change in that window waits for the deferred reset like one during a
    /// recording: rebuilding the controller under it would cost a recording that
    /// did start its captions, as dropping it from the idle work would.
    func testASettingsChangeDuringTheGapWaitsForTheDeferredResetBeforeRebuilding() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-gap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = fixture.makeSettings()
        // Observed, so a change reaches the coordinator; the captions stay on "ja".
        let language: () -> String? = { [settings] in
            _ = settings.parakeetLanguage
            return "ja"
        }
        let coordinator = await makeCoordinator(
            recorderStarted: false, captionRecordings: false, transcriptFile: directory, settings: settings,
            engineLanguage: language,
        )
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator, settings: settings)
        let filesBefore = try Self.transcripts(in: directory).count

        await attachWithoutWaiting(DualSourceRecorder(), coordinator: coordinator, backlog: standalone)
        controller.setEnabled(false)
        // As above: the captions no longer count as audio in use, the reset still waits.
        fixture.stage.holdsCaptions = { false }
        settings.parakeetLanguage = settings.parakeetLanguage == "de" ? "en" : "de"
        await waitFor(coordinator.needsRewarmWhenIdle || coordinator.warmup == .idle) // deferred, or dropped
        XCTAssertTrue(coordinator.needsRewarmWhenIdle, "deferred: the deferred reset still needs the controller")
        XCTAssertNotEqual(coordinator.warmup, .idle)

        await standalone.release()
        await coordinator.waitForCaptionBacklog()
        await waitFor({ coordinator.warmup == .idle }, timeout: .seconds(5))
        await controller.settled()

        XCTAssertFalse(coordinator.needsRewarmWhenIdle, "applied once the deferred reset ran")
        XCTAssertEqual(coordinator.warmup, .idle, "nothing captions any more, so the rebuild builds nothing")
        XCTAssertEqual(try Self.transcripts(in: directory).count, filesBefore, "no file left for the failed recording")
    }

    /// A start that fails during the gap removes only its own transcript file:
    /// the standalone one gets its tail and `end`, and the capture comes back.
    func testARecordingThatFailsBeforeTheBacklogIsDecodedKeepsTheStandaloneTranscript() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-gap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = await makeCoordinator(recorderStarted: false, transcriptFile: directory)
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator)
        let filesBefore = try Self.transcripts(in: directory)
        let sessionsBefore = fixture.stage.sessions.count
        // By inode: the resumed capture's file can take the same per-second name.
        let open = try XCTUnwrap(filesBefore.first { !Self.isEnded($0) }, "the running capture's transcript")
        let standaloneInode = try Self.inode(of: open)

        await attachWithoutWaiting(DualSourceRecorder(), coordinator: coordinator, backlog: standalone)
        await standalone.release()
        await waitFor({ self.fixture.stage.sessions.count == sessionsBefore + 1 }, timeout: .seconds(5))
        await controller.settled()

        XCTAssertTrue(controller.isCapturing, "the capture comes back after the failed start")
        XCTAssertTrue(coordinator.hasOpenTranscriptFile, "the resumed capture keeps its own transcript")
        let files = try Self.transcripts(in: directory)
        XCTAssertEqual(files.count, filesBefore.count + 1, "the resumed capture's file, none for the failed recording")
        let first = try XCTUnwrap(
            files.first { (try? Self.inode(of: $0)) == standaloneInode },
            "the standalone transcript is not discarded",
        )
        await waitFor({ Self.isEnded(first) }, timeout: .seconds(5))
        XCTAssertTrue(Self.isEnded(first), "the standalone transcript is ended")
    }

    /// With Save captions on, turning captions off leaves the flush running;
    /// turning them back on makes their start wait on that flush. A recording
    /// taking over during that wait must still start without waiting.
    func testARecordingDoesNotWaitWhenCaptionsReenableDuringATranscriptFlush() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-gap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = await makeCoordinator(transcriptFile: directory)
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator)

        controller.setEnabled(false)
        await controller.settled()
        XCTAssertFalse(controller.isCapturing)
        XCTAssertTrue(controller.isFlushing, "stop did not wait for the flush while saving captions")

        controller.setEnabled(true)
        // Let the restart enter its backlog wait before the recording takes over.
        await Task.yield()
        await Task.yield()

        let recorder = DualSourceRecorder()
        await attachWithoutWaiting(recorder, coordinator: coordinator, backlog: standalone)
        let recordingSink = try XCTUnwrap(recorder.appLiveSink, "the recording is captioned")
        XCTAssertFalse(controller.isCapturing)

        await standalone.release()
        await waitFor({ self.pipelines.app.last !== standalone }, timeout: .seconds(5))
        let recording = try XCTUnwrap(pipelines.app.last)
        XCTAssertNotIdentical(recording, standalone)
        await waitFor {
            recordingSink(Self.buffer(0.3))
            return await recording.samples.contains(0.3)
        }
        let samples = await recording.samples
        XCTAssertTrue(samples.contains(0.3), "the recording's captions run once the backlog is decoded")
        XCTAssertFalse(controller.isCapturing, "standalone stays yielded while the recording runs")
    }

    /// Recording 1 takes over during the backlog and its start throws, so
    /// standalone captions restart and wait on `deferredResets`. Recording 2
    /// retrying before the backlog finishes must still start without waiting.
    func testARetryRecordingDoesNotWaitAfterAFailedStartDuringTheGap() async throws {
        let coordinator = await makeCoordinator()
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator)
        var starts = 0
        fixture.stage.recorderStarted = { _ in
            starts += 1
            return starts > 1
        }

        await attachWithoutWaiting(DualSourceRecorder(), coordinator: coordinator, backlog: standalone)
        // Let recording 1's failed-start task fire `recordingCaptionsEnded` and
        // standalone captions enter their backlog wait.
        await waitFor({ starts == 1 }, timeout: .seconds(5))
        await Task.yield()
        await Task.yield()

        let retry = DualSourceRecorder()
        await attachWithoutWaiting(retry, coordinator: coordinator, backlog: standalone)
        let retrySink = try XCTUnwrap(retry.appLiveSink, "recording 2 is captioned")
        XCTAssertFalse(controller.isCapturing)

        let pipelinesBeforeRelease = pipelines.app.count
        await standalone.release()
        await waitFor({ self.pipelines.app.count > pipelinesBeforeRelease }, timeout: .seconds(5))
        await coordinator.waitForCaptionBacklog()
        XCTAssertEqual(pipelines.app.count, pipelinesBeforeRelease + 1, "only recording 2 builds an app pipeline")
        let recording = try XCTUnwrap(pipelines.app.last)
        XCTAssertNotIdentical(recording, standalone)
        await waitFor {
            retrySink(Self.buffer(0.4))
            return await recording.samples.contains(0.4)
        }
        let samples = await recording.samples
        XCTAssertTrue(samples.contains(0.4), "recording 2's captions run once the backlog is decoded")
        XCTAssertFalse(controller.isCapturing, "standalone stays yielded while recording 2 runs")
    }

    /// Stopping collection during a flush keeps buffered reference audio for
    /// the draining mic backlog while dropping a taking-over recording's app audio.
    func testEchoReferenceStopsCollectingDuringFlushWithoutDroppingExistingAudio() throws {
        let reference = LiveCaptionEchoReference(collecting: true)
        reference.append(LiveAudioBuffer(samples: [0.5, 0.5], channelCount: 1, sampleRate: 16000, hostTime: 1_000_000_000))
        let endBeforeStop = try XCTUnwrap(reference.end)
        reference.stopCollecting()
        reference.append(LiveAudioBuffer(samples: [0.9, 0.9], channelCount: 1, sampleRate: 16000, hostTime: 25_000_000_000))

        XCTAssertEqual(reference.end, endBeforeStop, "buffers after stopCollecting do not advance or prune the reference")
        let retained = reference.samples(from: endBeforeStop - 2.0 / 16000, count: 2)
        XCTAssertEqual(retained.samples, [0.5, 0.5])
        XCTAssertEqual(retained.missing, 0)
    }

    private static func buffer(_ value: Float) -> LiveAudioBuffer {
        LiveAudioBuffer(samples: [value, value], channelCount: 1, sampleRate: 16000, hostTime: 0)
    }

    private static func isEnded(_ url: URL) -> Bool {
        (try? String(contentsOf: url, encoding: .utf8))?.contains("\"type\":\"end\"") == true
    }

    private static func inode(of url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
    }

    private static func transcripts(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix("_live.jsonl") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

/// Captions going off while their transcript is open.
extension StandaloneCaptionsHandoffGapTests {
    /// Turning captions off releases the model, but not before the stopped capture's
    /// flush wrote the tail and the `end` line, which nothing waits for while a file is open.
    func testTurningOffWithATranscriptOpenStillEndsIt() async throws {
        try await assertTheTranscriptIsEnded { $0.setEnabled(false) }
    }

    func testTheCapturedAppQuittingWithATranscriptOpenStillEndsIt() async throws {
        // Any running app stands in for the captured one; only the notification is posted.
        let app = try XCTUnwrap(NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil })
        let bundleID = try XCTUnwrap(app.bundleIdentifier)
        fixture.stage.runningPIDs[bundleID] = [42]
        let settings = fixture.makeSettings(appBundleID: bundleID)
        try await assertTheTranscriptIsEnded(settings: settings) { [fixture] _ in
            fixture?.workspaceCenter.post(
                name: NSWorkspace.didTerminateApplicationNotification, object: nil,
                userInfo: [NSWorkspace.applicationUserInfoKey: app],
            )
        }
    }

    func testAQuitWithATranscriptOpenStillEndsIt() async throws {
        try await assertTheTranscriptIsEnded { $0.stopForQuit() }
    }

    private func assertTheTranscriptIsEnded(
        settings: AppSettings? = nil, after turnOff: (StandaloneCaptionsController) -> Void,
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-gap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = await makeCoordinator(captionRecordings: false, transcriptFile: directory)
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator, settings: settings)
        let open = try XCTUnwrap(Self.transcripts(in: directory).first { !Self.isEnded($0) })

        turnOff(controller)
        await waitFor(!controller.isCapturing)
        XCTAssertFalse(controller.isCapturing)
        await standalone.release()
        await waitFor({ coordinator.warmup == .idle && Self.isEnded(open) }, timeout: .seconds(5))

        let flushes = await standalone.flushCount
        XCTAssertEqual(flushes, 1, "the caption tail is flushed")
        XCTAssertTrue(Self.isEnded(open), "the transcript gets its end")
        XCTAssertEqual(coordinator.warmup, .idle, "and then the model goes")
    }
}
