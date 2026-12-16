import AudioTapLib
import Foundation
@testable import MeetingTranscriber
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
        settings: AppSettings? = nil,
    ) async -> LiveTranscriptionCoordinator {
        let coordinator = fixture.makeCoordinator(
            recorderStarted: recorderStarted,
            captionRecordings: captionRecordings,
            engineLanguage: { "ja" },
            transcriptFile: transcriptFile,
            overlayEnabled: { settings?.liveCaptionsOverlayEnabled ?? true },
            reTranscribePipelineFactory: { [pipelines] channel, _, _ in
                let pipeline = RecordingCaptionPipeline(blockFirst: pipelines.blockNext)
                if channel == .app { pipelines.app.append(pipeline) }
                return pipeline
            },
        )
        await waitFor({ coordinator.warmup == .ready }, timeout: .seconds(5))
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

    /// Stopped before the backlog was decoded: its flush runs after the reset, so
    /// nothing is left bound to a recording that ended, and the capture comes back.
    func testARecordingStoppedBeforeTheBacklogIsDecodedHandsTheCaptureBack() async throws {
        let settings = fixture.makeSettings()
        let coordinator = await makeCoordinator(settings: settings)
        let (controller, standalone) = try await startBackloggedCaptions(coordinator: coordinator, settings: settings)
        let recorder = DualSourceRecorder()
        await attachWithoutWaiting(recorder, coordinator: coordinator, backlog: standalone)
        let sessionsBefore = fixture.stage.sessions.count

        let stop = Task { await coordinator.flush() }
        await standalone.release()
        await stop.value
        await controller.settled()

        let recording = try XCTUnwrap(pipelines.app.dropLast().last)
        let recordingFlushes = await recording.flushCount
        XCTAssertEqual(recordingFlushes, 1, "the recording's stop flushes the captions its reset bound")
        XCTAssertFalse(coordinator.recordingHasCaptions)
        XCTAssertFalse(coordinator.captionsPaused)
        XCTAssertEqual(fixture.stage.sessions.count, sessionsBefore + 1)
        XCTAssertTrue(controller.isCapturing, "back once the recording's captions ended")

        // The reset that ran after the stop left no recording behind: hiding the bar
        // now is no recording's pause.
        settings.liveCaptionsOverlayEnabled = false
        await controller.settled()
        await waitFor(!controller.isCapturing)
        XCTAssertFalse(coordinator.captionsPaused, "no recording is paused once it ended")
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
        await waitFor({ coordinator.warmup == .idle }, timeout: .seconds(5))
        await controller.settled()

        XCTAssertEqual(coordinator.warmup, .idle, "nothing captions any more, so the model goes")
        XCTAssertEqual(try Self.transcripts(in: directory).count, filesBefore, "no file left for the failed recording")
        XCTAssertEqual(fixture.stage.sessions.count, sessionsBefore)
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
