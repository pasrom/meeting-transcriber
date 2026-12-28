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
    private lazy var fixture = RecordingStartCaptionFixture(self)

    override func setUp() async throws {
        try await super.setUp()
        _ = fixture
    }

    override func tearDown() async throws {
        await fixture.release()
        try await super.tearDown()
    }

    // MARK: - Stop, then the next recording

    func testTheNextRecordingStartsWhileTheLastOnesFlushHangs() async throws {
        let coordinator = await fixture.makeCoordinator()
        let (hanging, first) = try await fixture.startRecordingWithAHangingDecode(coordinator)
        let stop = Task { await coordinator.flush() }
        await waitFor(!coordinator.recordingCaptionsRunning)

        let second = await fixture.attachWithoutWaiting(coordinator, hanging: hanging)
        XCTAssertTrue(coordinator.recordingHasCaptions)

        await hanging.release()
        await stop.value
        try await fixture.assertCaptioned(0.3, by: second)
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertEqual(try fixture.lines(first), ["start", "heard 0.1", "tail", "end"])
    }

    /// The second recording is over before its captions could begin; the third gets its own.
    func testAStopDuringTheWaitLeavesTheRecordingAfterItCaptioned() async throws {
        let coordinator = await fixture.makeCoordinator()
        let (hanging, first) = try await fixture.startRecordingWithAHangingDecode(coordinator)
        let firstStop = Task { await coordinator.flush() }
        await waitFor(!coordinator.recordingCaptionsRunning)
        await fixture.attachWithoutWaiting(coordinator, hanging: hanging)
        XCTAssertTrue(coordinator.captionsWaiting)
        let secondStop = Task { await coordinator.flush() }
        await waitFor(!coordinator.recordingCaptionsRunning)
        XCTAssertFalse(coordinator.captionsWaiting, "a recording that ended waits for nothing")

        let third = await fixture.attachWithoutWaiting(coordinator, hanging: hanging)

        await hanging.release()
        await firstStop.value
        await secondStop.value
        try await fixture.assertCaptioned(0.3, by: third)
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertEqual(try fixture.transcripts().count, 2, "no file for the second")
        XCTAssertEqual(try fixture.lines(first), ["start", "heard 0.1", "tail", "end"])
        XCTAssertTrue(coordinator.hasOpenTranscriptFile)
    }

    /// The bar does not show the last recording's lines as the new one's, neither those
    /// already there nor those still decoded.
    func testTheBarIsClearedWhileTheCaptionsWait() async throws {
        let coordinator = await fixture.makeCoordinator()
        fixture.built.parkNext = false
        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        let first = try XCTUnwrap(fixture.transcripts().first)
        XCTAssertFalse(coordinator.captionsWaiting)
        let pipeline = try XCTUnwrap(fixture.built.app.last)
        recorder.appLiveSink?(RecordingStartCaptionFixture.buffer(0.1))
        await waitFor(fixture.captions.recentFinals.map(\.text) == ["heard 0.1"])
        XCTAssertEqual(fixture.captions.recentFinals.map(\.text), ["heard 0.1"], "precondition")
        await pipeline.park()
        recorder.appLiveSink?(RecordingStartCaptionFixture.buffer(0.2))
        await waitFor { await pipeline.isParked }

        let next = await fixture.attachWithoutWaiting(coordinator, hanging: pipeline)

        XCTAssertTrue(coordinator.captionsWaiting)
        XCTAssertTrue(fixture.captions.recentFinals.isEmpty)
        // Its late lines, before the reset behind the flush clears the bar again.
        await pipeline.releaseIntoFlush()
        await waitFor((try? fixture.lines(first))?.last == "tail")
        XCTAssertEqual(try fixture.lines(first), ["start", "heard 0.1", "heard 0.2", "tail"])
        XCTAssertTrue(coordinator.captionsWaiting)
        XCTAssertTrue(fixture.captions.recentFinals.isEmpty, "the last recording's late lines are not the new one's")
        await pipeline.release()
        try await fixture.assertCaptioned(0.3, by: next)
        XCTAssertFalse(coordinator.captionsWaiting)
        await waitFor(fixture.captions.recentFinals.last?.text == "heard 0.3")
        XCTAssertEqual(fixture.captions.recentFinals.last?.text, "heard 0.3")
    }

    /// Hidden bar and no transcript file: the captions will be paused, so none are announced.
    func testNothingIsAnnouncedWhenTheCaptionsWillBePaused() async throws {
        let coordinator = await fixture.makeCoordinator()
        let (hanging, _) = try await fixture.startRecordingWithAHangingDecode(coordinator)
        await fixture.attachWithoutWaiting(coordinator, hanging: hanging)
        XCTAssertTrue(coordinator.captionsWaiting)

        fixture.conditions.overlayEnabled = false
        XCTAssertTrue(coordinator.captionsWaiting, "the transcript file reads them")
        fixture.conditions.transcriptFileEnabled = false
        XCTAssertFalse(coordinator.captionsWaiting)

        await hanging.release()
        await coordinator.waitForCaptionBacklog()
        XCTAssertTrue(coordinator.captionsPaused)
    }

    /// The stop-time flush of a recording runs only after the next one attached.
    func testALateStopFlushLeavesTheNextRecordingsCaptionsRunning() async throws {
        let coordinator = await fixture.makeCoordinator()
        fixture.built.parkNext = false
        let firstRecorder = DualSourceRecorder()
        await coordinator.attachSinks(to: firstRecorder)
        let first = try XCTUnwrap(fixture.transcripts().first)
        try await fixture.assertCaptioned(0.1, by: firstRecorder)
        let ended = coordinator.recordingGeneration

        let next = DualSourceRecorder()
        await coordinator.attachSinks(to: next)
        await coordinator.flush(endingRecording: ended)

        try await fixture.assertCaptioned(0.3, by: next)
        XCTAssertTrue(coordinator.recordingHasCaptions)
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertTrue(coordinator.hasOpenTranscriptFile)
        let lines = try fixture.lines(first)
        XCTAssertEqual(lines.suffix(2), ["tail", "end"], "the recording that ended is complete")
    }

    /// Without a backlog there is nothing to wait for, so the captions miss nothing.
    func testAfterAFinishedFlushTheCaptionsAreReadyAtTheRecordersStart() async throws {
        let coordinator = await fixture.makeCoordinator()
        fixture.built.parkNext = false
        await coordinator.attachSinks(to: DualSourceRecorder())
        await coordinator.flush()

        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        recorder.appLiveSink?(RecordingStartCaptionFixture.buffer(0.2))

        let pipeline = try XCTUnwrap(fixture.built.app.last)
        await waitFor { await pipeline.heard == [0.2] }
        let heard = await pipeline.heard
        XCTAssertEqual(heard, [0.2], "the first buffer of the recording is captioned")
    }

    // MARK: - Call split

    /// The next call's first audio arrives while the last call's decode hangs. It is in
    /// neither transcript, and what comes after the reset is in its own.
    private func assertASplitKeepsTheCallsApart(kept: Bool) async throws {
        let coordinator = await fixture.makeCoordinator(kept: kept)
        let (hanging, first) = try await fixture.startRecordingWithAHangingDecode(coordinator)

        let recorder = await fixture.attachWithoutWaiting(coordinator, hanging: hanging)
        recorder.appLiveSink?(RecordingStartCaptionFixture.buffer(0.2))
        XCTAssertEqual(try fixture.transcripts(), [first], "the next call's file opens after the last call's lines")

        await hanging.release()
        try await fixture.assertCaptioned(0.3, by: recorder)
        await coordinator.flush()
        await coordinator.transcriptEnds.waitForAll()

        XCTAssertEqual(try fixture.lines(first), ["start", "heard 0.1", "tail", "end"], "the last call, whole and alone")
        let second = try XCTUnwrap(fixture.transcripts().first { $0 != first })
        let secondLines = try fixture.lines(second)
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
        XCTAssertEqual(fixture.built.app.count, 1, "the session is kept")
    }

    func testSeveralSplitsInARowDoNotWaitAndOnlyTheLastIsCaptioned() async throws {
        let coordinator = await fixture.makeCoordinator()
        let (hanging, first) = try await fixture.startRecordingWithAHangingDecode(coordinator)

        await fixture.attachWithoutWaiting(coordinator, hanging: hanging)
        await fixture.attachWithoutWaiting(coordinator, hanging: hanging)
        let last = await fixture.attachWithoutWaiting(coordinator, hanging: hanging)

        await hanging.release()
        try await fixture.assertCaptioned(0.4, by: last)
        await coordinator.flush()
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertEqual(try fixture.transcripts().count, 2, "no file for the calls that ended before their captions began")
        XCTAssertEqual(try fixture.lines(first), ["start", "heard 0.1", "tail", "end"])
    }

    /// The next recording attaches while the one before is still being set up, past the
    /// flush: two resets at once would mix up their feeds and leave a stray transcript.
    func testARecordingAttachedDuringAnothersResetWaitsItsTurn() async throws {
        // Its language detection makes the reset suspend after opening the transcript.
        let coordinator = await fixture.makeCoordinator(engine: ProbeEngine())
        await coordinator.attachSinks(to: DualSourceRecorder())
        var attached = false
        fixture.conditions.onTranscriptOpen = { [fixture] in
            fixture.conditions.onTranscriptOpen = nil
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
        XCTAssertEqual(try fixture.transcripts().count, 2, "the first and the last; the one between ended before its captions began")
    }

    /// The next call's start fails: what is removed is its own transcript, not the last call's.
    func testASplitWhoseNextStartFailsKeepsTheLastCallsTranscript() async throws {
        let coordinator = await fixture.makeCoordinator()
        let (hanging, first) = try await fixture.startRecordingWithAHangingDecode(coordinator)

        fixture.conditions.recorderStarts = false
        await fixture.attachWithoutWaiting(coordinator, hanging: hanging)
        await waitFor(!coordinator.recordingHasCaptions)
        XCTAssertFalse(coordinator.recordingHasCaptions, "precondition: the start failed")
        await hanging.release()
        await coordinator.waitForCaptionBacklog()
        await coordinator.transcriptEnds.waitForAll()

        XCTAssertEqual(try fixture.transcripts(), [first])
        XCTAssertEqual(try fixture.lines(first), ["start", "heard 0.1", "tail", "end"])
    }

    /// Nor does it cut the last call's transcript short.
    func testASplitIntoARecordingWithoutCaptionsDoesNotWait() async throws {
        let coordinator = await fixture.makeCoordinator()
        let (hanging, first) = try await fixture.startRecordingWithAHangingDecode(coordinator)
        fixture.conditions.liveEnabled = false

        let recorder = await fixture.attachWithoutWaiting(coordinator, hanging: hanging)

        XCTAssertNil(recorder.appLiveSink)
        XCTAssertFalse(coordinator.transcriptEnds.isEmpty, "a quit waits for the last call's lines")
        await hanging.release()
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertEqual(try fixture.lines(first), ["start", "heard 0.1", "tail", "end"])
        XCTAssertEqual(try fixture.transcripts(), [first])
    }

    // MARK: - Quit

    /// Quitting while the last call's decode hangs and the next call's reset waits for it:
    /// the quit has the last call's lines to wait for, and at the exit its file is ended.
    func testAQuitDuringTheDeferredResetEndsTheLastCallsTranscript() async throws {
        let coordinator = await fixture.makeCoordinator()
        let (hanging, first) = try await fixture.startRecordingWithAHangingDecode(coordinator)
        await fixture.attachWithoutWaiting(coordinator, hanging: hanging)
        XCTAssertFalse(coordinator.transcriptEnds.isEmpty, "a quit waits for the last call's lines")

        // The quit stops the running call, then its budget runs out.
        let stop = Task { await coordinator.flush() }
        await waitFor(!coordinator.recordingCaptionsRunning)
        coordinator.endTranscriptsNow()
        XCTAssertEqual(try fixture.lines(first), ["start", "end"])

        await hanging.release()
        await stop.value
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertEqual(try fixture.lines(first), ["start", "end"], "nothing follows the end")
        XCTAssertEqual(try fixture.transcripts(), [first], "no file for the call that ended before its captions began")
    }
}
