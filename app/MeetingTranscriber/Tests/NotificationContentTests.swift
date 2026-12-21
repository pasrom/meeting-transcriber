@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

final class NotificationContentTests: XCTestCase {
    private func makeStatus(
        state: TranscriberState,
        meeting: MeetingInfo? = nil,
        protocolPath: String? = nil,
        error: String? = nil,
    ) -> TranscriberStatus {
        TranscriberStatus(
            version: 1, timestamp: "2026-03-03T10:00:00",
            state: state, detail: "", meeting: meeting,
            protocolPath: protocolPath, error: error, audioPath: nil, pid: nil,
        )
    }

    // MARK: - Recording

    func testRecordingNotification() {
        let meeting = MeetingInfo(app: "Microsoft Teams", title: "Sprint Planning", pid: 42)
        let status = makeStatus(state: .recording, meeting: meeting)

        let content = NotificationManager.notificationContent(for: .recording, status: status)

        XCTAssertNotNil(content)
        XCTAssertEqual(content?.title, "Meeting Detected")
        XCTAssertEqual(content?.body, "Recording: Sprint Planning (Microsoft Teams)")
    }

    func testRecordingNoMeeting() {
        let status = makeStatus(state: .recording)

        let content = NotificationManager.notificationContent(for: .recording, status: status)

        XCTAssertNotNil(content)
        XCTAssertEqual(content?.body, "Recording: Unknown ()")
    }

    // MARK: - Meeting Notes Ready

    func testProtocolReadyNotification() {
        let meeting = MeetingInfo(app: "Zoom", title: "Design Review", pid: 99)
        let status = makeStatus(state: .protocolReady, meeting: meeting, protocolPath: "/tmp/protocol.md")

        let content = NotificationManager.notificationContent(for: .protocolReady, status: status)

        XCTAssertNotNil(content)
        XCTAssertEqual(content?.title, "Meeting Notes Ready")
        XCTAssertEqual(content?.body, "Meeting notes for \"Design Review\" are ready.")
    }

    func testProtocolReadyNoMeeting() {
        let status = makeStatus(state: .protocolReady)

        let content = NotificationManager.notificationContent(for: .protocolReady, status: status)

        XCTAssertNotNil(content)
        XCTAssertEqual(content?.body, "Meeting notes for \"Meeting\" are ready.")
    }

    // MARK: - Speaker Names

    func testSpeakerNamesNotification() {
        let status = makeStatus(state: .waitingForSpeakerNames)

        let content = NotificationManager.notificationContent(for: .waitingForSpeakerNames, status: status)

        XCTAssertNotNil(content)
        XCTAssertEqual(content?.title, "Name Speakers")
        XCTAssertEqual(content?.body, "Speakers detected — open the app to assign names")
    }

    // MARK: - Error

    func testErrorNotification() {
        let status = makeStatus(state: .error, error: "Whisper crashed")

        let content = NotificationManager.notificationContent(for: .error, status: status)

        XCTAssertNotNil(content)
        XCTAssertEqual(content?.title, "Transcriber Error")
        XCTAssertEqual(content?.body, "Whisper crashed")
    }

    func testErrorNoMessage() {
        let status = makeStatus(state: .error)

        let content = NotificationManager.notificationContent(for: .error, status: status)

        XCTAssertNil(content)
    }

    // MARK: - No Notification

    func testIdleNoNotification() {
        let status = makeStatus(state: .idle)

        let content = NotificationManager.notificationContent(for: .idle, status: status)

        XCTAssertNil(content)
    }

    func testRecordingDoneNoNotification() {
        let status = makeStatus(state: .recordingDone)
        XCTAssertNil(NotificationManager.notificationContent(for: .recordingDone, status: status))
    }

    // MARK: - No notification for intermediate states

    func testWatchingNoNotification() {
        let status = makeStatus(state: .watching)
        XCTAssertNil(NotificationManager.notificationContent(for: .watching, status: status))
    }

    func testTranscribingNoNotification() {
        let status = makeStatus(state: .transcribing)
        XCTAssertNil(NotificationManager.notificationContent(for: .transcribing, status: status))
    }

    func testGeneratingProtocolNoNotification() {
        let status = makeStatus(state: .generatingProtocol)
        XCTAssertNil(NotificationManager.notificationContent(for: .generatingProtocol, status: status))
    }

    func testWaitingForSpeakerCountNoNotification() {
        let status = makeStatus(state: .waitingForSpeakerCount)
        XCTAssertNil(NotificationManager.notificationContent(for: .waitingForSpeakerCount, status: status))
    }

    // MARK: - Recording with missing fields

    func testRecordingMissingApp() {
        let meeting = MeetingInfo(app: "", title: "Sprint", pid: 1)
        let status = makeStatus(state: .recording, meeting: meeting)
        let content = NotificationManager.notificationContent(for: .recording, status: status)
        XCTAssertEqual(content?.body, "Recording: Sprint ()")
    }

    // MARK: - Protocol ready with nil meeting fallback

    func testProtocolReadyFallbackTitle() {
        let status = makeStatus(state: .protocolReady)
        let content = NotificationManager.notificationContent(for: .protocolReady, status: status)
        XCTAssertEqual(content?.body, "Meeting notes for \"Meeting\" are ready.")
    }
}
