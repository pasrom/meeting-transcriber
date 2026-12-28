@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// The task that follows the asked calls while the loop is busy: it lets the
/// main actor go on every round, and ends with the watching.
@MainActor
final class ConsentFollowerTests: XCTestCase {
    /// A sleep that does not suspend, up to a limit: past it the test has
    /// failed, and the sleep suspends so that it can say so.
    @MainActor
    private final class InstantSleep {
        static let limit = 1000
        private(set) var count = 0

        func sleep(for _: TimeInterval) async throws {
            count += 1
            if count > Self.limit { try await Task.sleep(for: .milliseconds(1)) }
        }
    }

    private final class LiveCall: MeetingDetecting {
        func checkOnce() -> DetectedMeeting? {
            nil
        }

        func isMeetingActive(_: DetectedMeeting) -> Bool {
            true
        }

        func reset(appName _: String?) {}
    }

    func testItLetsTheMainActorGoOnEvenIfTheSleepReturnsAtOnce() async throws {
        let sleep = InstantSleep()
        let loop = WatchLoop(detector: LiveCall(), sleepProvider: sleep.sleep(for:))
        loop.followCall(of: makeTestMeeting(pid: 1))
        let follower = try XCTUnwrap(loop.followConsentCallsWhileBusy())
        defer { follower.cancel() }

        var roundsBeforeOthersRan: Int?
        Task { roundsBeforeOthersRan = sleep.count }
        await waitUntil(roundsBeforeOthersRan != nil)

        XCTAssertLessThan(try XCTUnwrap(roundsBeforeOthersRan), InstantSleep.limit)
    }

    /// The stop leaves the running recording to be finished, which can take
    /// long; nothing is asked meanwhile.
    func testItEndsWithTheWatchingAlthoughTheRecordingIsStillBeingMixed() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchBrowserMeetings, \.watchWhatsApp], askingFirst: [])
        rig.assertions = AskFirstRig.browserCall
        loop.start()
        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.declined)
        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.recorded == ["WhatsApp"])
        defer { rig.releaseStop() }
        rig.holdStops = true

        loop.stop()
        await waitUntil(rig.heldStop != nil)
        await rig.waitUntilIdle()
        let polls = rig.polls
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(rig.polls, polls, "nothing is left to poll for")
    }

    func testItEndsWithTheLastOfTheCalls() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: ["Microsoft Teams"])
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        loop.start()
        await waitUntil(rig.prompt.isOpen)
        rig.prompt.answer(.declined)
        await waitUntil(!loop.answeredCalls.calls.isEmpty)
        loop.stop()
        loop.followAnsweredCalls()
        let follower = try XCTUnwrap(loop.consentFollower)
        var hasEnded = false
        Task {
            await follower.value
            hasEnded = true
        }
        await rig.waitForPolls(3)
        XCTAssertFalse(hasEnded, "the call goes on")

        rig.assertions = [:]
        await rig.waitForPolls(3)
        rig.now += AskFirstRig.grace + 1
        await waitUntil(hasEnded)
    }

    /// Not even until its sleep is over.
    func testAReleasedLoopIsNotKeptByIt() async throws {
        var isAsleep = false
        let longSleep: (TimeInterval) async throws -> Void = { _ in
            isAsleep = true
            try await Task.sleep(for: .seconds(60))
        }
        var loop: WatchLoop? = WatchLoop(detector: LiveCall(), sleepProvider: longSleep)
        loop?.followCall(of: makeTestMeeting(pid: 1))
        let follower = try XCTUnwrap(loop?.followConsentCallsWhileBusy())
        defer { follower.cancel() }
        weak let released = loop
        await waitUntil(isAsleep)

        loop = nil
        await waitUntil(released == nil)
        XCTAssertNil(released)
    }
}
