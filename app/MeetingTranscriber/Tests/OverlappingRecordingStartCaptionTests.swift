@testable import Audio
import AudioTapLib
@testable import Core
import Foundation
@testable import MeetingTranscriber
@testable import SpeechProcessing
import XCTest

/// A recording whose start failed or was abandoned, and the one that starts right after or
/// during it: only the second one's captions and transcript remain.
@MainActor
final class OverlappingRecordingStartCaptionTests: XCTestCase {
    private lazy var fixture = RecordingStartCaptionFixture(self)

    override func setUp() async throws {
        try await super.setUp()
        _ = fixture
    }

    override func tearDown() async throws {
        await fixture.release()
        try await super.tearDown()
    }

    /// No stop follows a start that failed, so its capture is still open for the next recording.
    func testARecordingAfterAFailedStartIsCaptioned() async throws {
        let coordinator = await fixture.makeCoordinator()
        fixture.built.parkNext = false
        fixture.conditions.recorderStarts = false
        await coordinator.attachSinks(to: DualSourceRecorder())
        await waitFor(!coordinator.recordingHasCaptions)
        XCTAssertFalse(coordinator.recordingHasCaptions, "precondition: the start failed")
        fixture.conditions.recorderStarts = true

        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)

        try await fixture.assertCaptioned(0.3, by: recorder)
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertFalse(coordinator.captionsWaiting)
        XCTAssertTrue(coordinator.hasOpenTranscriptFile)
        XCTAssertEqual(try fixture.transcripts().count, 1, "no file for the start that failed")
    }

    /// The next recording attaches before the failed start is noticed: what goes is the failed
    /// start's transcript, not the one open by then.
    func testAFailedStartNoticedLateRemovesOnlyItsOwnTranscript() async throws {
        let coordinator = await fixture.makeCoordinator()
        fixture.built.parkNext = false
        let failing = DualSourceRecorder()
        fixture.conditions.failing = failing
        await coordinator.attachSinks(to: failing)
        let own = try XCTUnwrap(fixture.transcripts().first)

        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        XCTAssertEqual(try fixture.transcripts(), [own], "precondition: the failed start is not noticed yet")

        try await fixture.assertCaptioned(0.3, by: recorder)
        await coordinator.waitForCaptionBacklog()
        await coordinator.transcriptEnds.waitForAll()
        XCTAssertTrue(coordinator.hasOpenTranscriptFile, "the running recording keeps its transcript")
        // By count: a file opened in the same second takes the removed one's name.
        XCTAssertEqual(try fixture.transcripts().count, 1, "nothing is left of the start that failed")
    }

    /// Watching is stopped while a detected meeting's recorder is still being built, and a
    /// manual recording starts at once: the first recorder never starts, and when that is
    /// noticed the second recording's transcript is already open.
    ///
    /// The test holds both halves of that order, which the scheduler alone gives or not: the
    /// second recording attaches inside the first one's reset, and the first start is found
    /// abandoned only once the second transcript is open.
    func testAnAbandonedStartRemovesItsOwnTranscriptAfterTheNextOneOpened() async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("needs Task.immediate") }
        let engine = ProbeEngine()
        let coordinator = await fixture.makeCoordinator(engine: engine)
        fixture.built.parkNext = false
        let abandoned = DualSourceRecorder()
        fixture.conditions.failing = abandoned
        let running = DualSourceRecorder()
        var openBeforeTheSecond: [URL] = []
        let secondOpens = MainActorGate()
        fixture.attachDuringNextReset(running, to: coordinator) { [fixture] in
            fixture.conditions.onTranscriptOpen = nil
            openBeforeTheSecond = (try? fixture.transcripts()) ?? []
            // The second is captioned without a detection, so its lines come at once.
            engine.multilingualAfterLoad = false
            // Its transcript opens in this turn, before anything the gate lets go on.
            secondOpens.open()
        }
        var foundAbandoned = false
        var openAtCheck: Set<URL> = []
        fixture.conditions.onStartCheck = { [fixture] recorder in
            guard recorder === abandoned else { return }
            await secondOpens.wait()
            openAtCheck = Set((try? fixture.transcripts()) ?? [])
            foundAbandoned = true
        }
        await coordinator.attachSinks(to: abandoned)
        await waitFor(foundAbandoned)
        XCTAssertTrue(foundAbandoned, "precondition: the first start was found abandoned")
        XCTAssertEqual(fixture.attachedDuringAReset, 1, "precondition: the second attached inside the first one's reset")
        await coordinator.waitForCaptionBacklog()
        await coordinator.transcriptEnds.waitForAll()

        XCTAssertEqual(openBeforeTheSecond.count, 1, "precondition: the abandoned start's transcript was the only one before")
        XCTAssertEqual(openAtCheck.count, 2, "precondition: both transcripts exist when the start is found abandoned")
        XCTAssertEqual(try Set(fixture.transcripts()), openAtCheck.subtracting(openBeforeTheSecond), "only the abandoned one is gone")
        XCTAssertTrue(coordinator.hasOpenTranscriptFile, "the running recording keeps its transcript")
        XCTAssertTrue(coordinator.recordingHasCaptions)
        try await fixture.assertCaptioned(0.3, by: running)
        await coordinator.flush()
        await coordinator.transcriptEnds.waitForAll()
        let lines = try fixture.lines(XCTUnwrap(fixture.transcripts().first))
        XCTAssertEqual(Set(lines), ["start", "heard 0.3", "tail", "end"])
        XCTAssertEqual(lines.first, "start")
        XCTAssertEqual(lines.last, "end")
    }

    /// As above, but the recording that takes over has no captions: the abandoned start,
    /// finished last, must not report its own as running.
    func testAnAbandonedStartLeavesARecordingWithoutCaptionsAlone() async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("needs Task.immediate") }
        let coordinator = await fixture.makeCoordinator(engine: ProbeEngine())
        let abandoned = DualSourceRecorder()
        fixture.conditions.failing = abandoned
        fixture.attachDuringNextReset(DualSourceRecorder(), to: coordinator, captioned: false)
        await coordinator.attachSinks(to: abandoned)
        XCTAssertEqual(fixture.attachedDuringAReset, 1, "precondition: the second attached inside the first one's reset")
        // Its transcript is open by now, and goes once the start is found abandoned.
        await waitFor((try? fixture.transcripts().isEmpty) ?? false)

        XCTAssertFalse(coordinator.recordingCaptionsRunning)
        XCTAssertFalse(coordinator.recordingHasCaptions)
        XCTAssertEqual(try fixture.transcripts(), [], "nothing is left of the abandoned start")
    }

    /// A start held up while standalone captions stop is overtaken by the next one.
    func testAnOvertakenStartLeavesTheNextRecordingsCaptionsRunning() async throws {
        let coordinator = await fixture.makeCoordinator()
        fixture.built.parkNext = false
        let gate = ProbeGate()
        coordinator.yieldStandaloneCapture = { if $0 == 1 { await gate.park() } }
        let overtaken = DualSourceRecorder()
        fixture.conditions.failing = overtaken
        let start = Task { await coordinator.attachSinks(to: overtaken) }
        let entered = await gate.waitUntilEntered()
        XCTAssertTrue(entered)

        let recorder = DualSourceRecorder()
        await coordinator.attachSinks(to: recorder)
        try await fixture.assertCaptioned(0.2, by: recorder)
        let open = try fixture.transcripts()
        await gate.release()
        await start.value
        await coordinator.waitForCaptionBacklog()

        XCTAssertNil(overtaken.appLiveSink)
        try await fixture.assertCaptioned(0.3, by: recorder)
        XCTAssertEqual(try fixture.transcripts(), open, "the running recording's transcript goes on")
        XCTAssertTrue(coordinator.recordingHasCaptions)
    }
}
