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
}
