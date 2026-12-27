@testable import Audio
@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// The loop tells the recorder what it records while it records, not only at
/// the stop, so the recording of a process that dies is still named.
@MainActor
final class WatchLoopRecordingContextTests: XCTestCase {
    private func meeting(origin: MeetingTitleOrigin = .meeting) -> DetectedMeeting {
        DetectedMeeting(
            pattern: .teams, windowTitle: "Weekly Sync | Microsoft Teams", ownerName: "Microsoft Teams", windowPID: 9999,
            titleOrigin: origin,
        )
    }

    func testAMeetingIsDescribedBeforeTheRecordingStarts() async throws {
        let (loop, recorder) = try makeTestWatchLoop(detector: ImmediatelyInactiveDetector(), pipelineQueue: makeIsolatedQueue())
        loop.readParticipants = { _ in nil }

        try await loop.handleMeeting(meeting())

        XCTAssertEqual(recorder.contextsBeforeStart, 1)
        let job = try XCTUnwrap(loop.pipelineQueue?.jobs.first)
        XCTAssertEqual(recorder.contexts, [RecordingContext(
            title: MeetingTitle(text: job.meetingTitle, origin: .meeting), appName: "Microsoft Teams", trigger: .auto,
        )])
    }

    func testAPlaceholderTitleIsMarkedAsOne() async throws {
        let (loop, recorder) = try makeTestWatchLoop(detector: ImmediatelyInactiveDetector(), pipelineQueue: makeIsolatedQueue())
        loop.readParticipants = { _ in nil }

        try await loop.handleMeeting(meeting(origin: .placeholder))

        XCTAssertEqual(recorder.contexts.map(\.titleOrigin), [.placeholder])
    }

    /// The roster is read once the recording runs, so it comes in a second step.
    func testTheRosterFollowsOnceItIsRead() async throws {
        let (loop, recorder) = try makeTestWatchLoop(detector: ImmediatelyInactiveDetector(), pipelineQueue: makeIsolatedQueue())
        loop.readParticipants = { $0 == 9999 ? ["Speaker A", "Speaker B"] : nil }

        try await loop.handleMeeting(meeting())

        XCTAssertEqual(recorder.contexts.map(\.participants), [[], ["Speaker A", "Speaker B"]])
        XCTAssertEqual(loop.pipelineQueue?.jobs.first?.participants, ["Speaker A", "Speaker B"])
    }

    func testAManualRecordingIsDescribedBeforeItStarts() async throws {
        let (loop, recorder) = makeTestWatchLoop()

        try await loop.startManualRecording(pid: 42, appName: "Safari", title: "Standup")
        defer { loop.stop() }

        XCTAssertEqual(recorder.contextsBeforeStart, 1)
        XCTAssertEqual(recorder.contexts, [RecordingContext(
            title: MeetingTitle(text: "Standup", origin: .meeting), appName: "Safari", trigger: .manual,
        )])
    }
}
