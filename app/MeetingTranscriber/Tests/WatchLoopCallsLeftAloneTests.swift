@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// A call the user stopped recording is not recorded again while it goes on;
/// the next one is. Driven by `TestClock`, so the timelines run instantly.
@MainActor
final class WatchLoopCallsLeftAloneTests: XCTestCase {
    /// The calls live at each moment, one reported a poll. No cooldown after a
    /// reset but for the next poll: the wall-clock one of the production
    /// detectors would outlast the virtual timeline.
    private final class TimelineDetector: MeetingDetecting {
        typealias Live = (meeting: DetectedMeeting, call: String?)

        private let live: () -> [Live]
        private var skipped: String?

        init(_ live: @escaping () -> [Live]) {
            self.live = live
        }

        func checkOnce() -> DetectedMeeting? {
            defer { skipped = nil }
            return live().first { $0.meeting.pattern.appName != skipped }?.meeting
        }

        func isMeetingActive(_ meeting: DetectedMeeting) -> Bool {
            live().contains { $0.meeting.pattern == meeting.pattern }
        }

        func activeCalls(_ meeting: DetectedMeeting) -> ActiveCalls {
            let calls = live().filter { $0.meeting.pattern == meeting.pattern }.map(\.call)
            return calls.contains(nil) ? .unidentified : .ids(Set(calls.compactMap(\.self)))
        }

        func reset(appName: String?) {
            skipped = appName
        }
    }

    private static let teams = DetectedMeeting(
        pattern: .teams, windowTitle: "Standup", ownerName: "MSTeams", windowPID: 1234,
    )
    private static let zoom = DetectedMeeting(
        pattern: .zoom, windowTitle: "Zoom Meeting", ownerName: "zoom.us", windowPID: 4343,
    )
    /// The virtual second each recording began in, over 10 s with a grace of 1 s.
    private func recordings(
        leavingAlone meeting: DetectedMeeting, _ timeline: [(from: TimeInterval, live: [TimelineDetector.Live])],
        callID: String? = nil,
    ) async -> [Int] {
        let clock = TestClock()
        let start = clock.now
        var starts: [Int] = []
        var loop: WatchLoop?
        defer { loop = nil }
        let finished = expectation(description: "the timeline ran")
        let elapsed = { clock.now.timeIntervalSince(start) }
        loop = WatchLoop(
            detector: TimelineDetector { timeline.last { $0.from <= elapsed() }?.live ?? [] },
            recorderFactory: {
                starts.append(Int(elapsed().rounded()))
                return makeMockRecorder()
            },
            pollInterval: 0.1, endGracePeriod: 1, nowProvider: { clock.now },
            sleepProvider: { interval in
                guard elapsed() < 10 else { return }
                await clock.sleep(for: interval)
                if elapsed() >= 10 {
                    loop?.stop()
                    finished.fulfill()
                }
            },
        )
        loop?.callsLeftAlone = [CallLeftAlone(meeting: meeting, callIDsSeen: callID.map { [$0] } ?? [])]
        loop?.start()
        await fulfillment(of: [finished], timeout: 10)
        return starts
    }

    func testACallThatGoesOnIsNotRecordedAgain() async {
        let starts = await recordings(leavingAlone: Self.zoom, [(0, [(Self.zoom, nil)])])
        XCTAssertEqual(starts, [])
    }

    func testTheNextCallOfTheAppIsRecorded() async {
        let starts = await recordings(leavingAlone: Self.zoom, [(0, [(Self.zoom, nil)]), (3, []), (6, [(Self.zoom, nil)])])
        XCTAssertEqual(starts, [6])
    }

    /// Shorter than the grace period, as a recording would bridge it too.
    func testADropoutDoesNotEndTheCall() async {
        let starts = await recordings(leavingAlone: Self.zoom, [(0, [(Self.zoom, nil)]), (3, []), (3.5, [(Self.zoom, nil)])])
        XCTAssertEqual(starts, [])
    }

    /// Teams tells its calls apart, so the next one needs no gap.
    func testAnotherCallIDIsTheNextCall() async {
        let starts = await recordings(
            leavingAlone: Self.teams, [(0, [(Self.teams, "1")]), (4, [(Self.teams, "2")])], callID: "1",
        )
        XCTAssertEqual(starts, [4])
    }

    func testAnotherAppsCallIsRecordedMeanwhile() async {
        let starts = await recordings(
            leavingAlone: Self.teams,
            [(0, [(Self.teams, "1")]), (2, [(Self.teams, "1"), (Self.zoom, nil)]), (5, [(Self.teams, "1")])],
            callID: "1",
        )
        XCTAssertEqual(starts, [2])
    }

    /// The call ends, and the app is in the next one, while Zoom is recorded.
    func testTheNextCallIsSeenAlsoWhenTheEndCameDuringARecording() async {
        let starts = await recordings(
            leavingAlone: Self.webex, [
                (0, [(Self.webex, nil)]), (1, [(Self.webex, nil), (Self.zoom, nil)]), (3, [(Self.zoom, nil)]),
                (5, [(Self.webex, nil), (Self.zoom, nil)]), (6, [(Self.webex, nil)]),
            ],
        )
        XCTAssertEqual(starts, [1, 7])
    }

    private static let webex = DetectedMeeting(
        pattern: .webex, windowTitle: "Webex", ownerName: "Webex", windowPID: 77,
    )

    /// Asked of the detectors production uses, whose confirmation count and
    /// one meeting a poll the snapshot has to get past.
    func testTheRunningCallsOfTheProductionDetectorsAreFound() throws {
        let rig = try makeWatchChoicesRig()
        XCTAssertEqual(rig.composite.runningCalls().count, 0)

        rig.assertions.assertionProvider = {
            WatchChoicesRig.teamsCall.merging(WatchChoicesRig.zoomCall) { first, _ in first }
        }
        let calls = rig.composite.runningCalls()

        XCTAssertEqual(Set(calls.map(\.meeting.pattern.appName)), ["Microsoft Teams", "Zoom"])
        XCTAssertEqual(calls.first { $0.meeting.pattern == .teams }?.callIDsSeen, ["1", "2"])
    }
}
