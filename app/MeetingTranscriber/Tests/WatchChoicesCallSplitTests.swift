@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Two calls of one app in quick succession (issue #765) while "Apps to Watch"
/// changes, and what else the detectors may report between them.
@MainActor
final class WatchChoicesCallSplitTests: XCTestCase {
    /// Through the loop: Teams is turned off during a call and a second call
    /// follows at once. The first recording must run to the end of its call,
    /// and the second call must neither join it nor get a recording.
    func testTurningTeamsOffKeepsTheRunningRecordingAndSkipsTheNextCall() async throws {
        let clock = TestClock()
        let start = clock.now
        var elapsed: TimeInterval {
            clock.now.timeIntervalSince(start)
        }
        let rig = try makeWatchChoicesRig()
        rig.assertions.assertionProvider = {
            switch elapsed {
            case ..<2: PowerAssertionFixture.teamsCall(1, 2)
            case ..<2.2: [:]
            default: PowerAssertionFixture.teamsCall(3, 4)
            }
        }
        let recorder = makeMockRecorder()
        var recordings = 0
        let loop = WatchLoop(
            detector: rig.composite,
            recorderFactory: {
                recordings += 1
                return recorder
            },
            pollInterval: 0.05, endGracePeriod: 0.5, maxDuration: 30,
            nowProvider: { clock.now },
            sleepProvider: { interval in
                await clock.sleep(for: interval)
                if elapsed >= 1 { rig.settings.watchTeams = false }
            },
        )
        loop.permissionChecker = { .allHealthy }
        var recordingEnded: TimeInterval?
        loop.onStateChange = { old, _, _ in
            if old == .recording, recordingEnded == nil { recordingEnded = elapsed }
        }

        loop.start()
        let deadline = Date().addingTimeInterval(10)
        while elapsed < 6, Date() < deadline {
            await Task.yield()
        }
        loop.stop()

        let ended = try XCTUnwrap(recordingEnded)
        XCTAssertGreaterThan(ended, 2, "the recording must last as long as its call")
        XCTAssertLessThan(ended, 2.5, "the next call must not run on in the same recording")
        XCTAssertEqual(recordings, 1, "the next call must not be recorded")
    }

    private struct SplitRun {
        /// The process each recording was started for.
        var recorded: [pid_t?] = []
        /// Seconds from the start of the second Teams call to a recording.
        var secondStart: TimeInterval?
        /// Seconds from the end of the first recording to the next one.
        var pause: TimeInterval?
        var causes: [PhaseChangeCause] = []
    }

    /// Two Teams calls, the second 0.2 s after the first, next to whatever
    /// else `rig` sees. Teams is turned off during the first call if asked to.
    private func runTwoTeamsCalls(
        on rig: WatchChoicesRig,
        turnTeamsOff: Bool,
        besides others: [Int32: [[String: Any]]] = [:],
        firstCallAt first: TimeInterval = 0,
        declined: String? = nil,
        prompt: OpenPrompt = OpenPrompt(),
    ) async -> SplitRun {
        let clock = TestClock()
        let start = clock.now
        var elapsed: TimeInterval {
            clock.now.timeIntervalSince(start)
        }
        rig.assertions.assertionProvider = {
            let teams: [Int32: [[String: Any]]] = switch elapsed {
            case ..<first: [:]
            case ..<(first + 2): PowerAssertionFixture.teamsCall(1, 2)
            case ..<(first + 2.2): [:]
            default: PowerAssertionFixture.teamsCall(3, 4)
            }
            return teams.merging(others) { first, _ in first }
        }
        var consentPolicy = BrowserConsentPolicy()
        if let declined { consentPolicy.recordDecline(app: declined, now: start) }
        var run = SplitRun()
        var firstEnded: TimeInterval?
        let loop = WatchLoop(
            detector: rig.composite,
            recorderFactory: {
                if elapsed >= first + 2.2, run.secondStart == nil { run.secondStart = elapsed - first - 2.2 }
                return makeMockRecorder()
            },
            pollInterval: 0.05, endGracePeriod: 0.5, maxDuration: 30, notifier: prompt,
            nowProvider: { clock.now },
            sleepProvider: { interval in
                await clock.sleep(for: interval)
                if turnTeamsOff, elapsed >= first + 1 { rig.settings.watchTeams = false }
            },
            consentPolicy: consentPolicy,
        )
        loop.permissionChecker = { .allHealthy }
        loop.onStateChange = { [weak loop] old, new, cause in
            run.causes.append(cause)
            if old == .recording, firstEnded == nil { firstEnded = elapsed }
            if new == .recording, run.pause == nil { run.pause = firstEnded.map { elapsed - $0 } }
            if new == .recording { run.recorded.append(loop?.currentMeeting?.windowPID) }
        }
        loop.start()
        await waitFor(elapsed > first + 5, timeout: .seconds(10))
        loop.stop()
        return run
    }

    /// The browser call has long been confirmed when the first Teams call
    /// ends, and with Teams off it is what the detectors report next. Nobody
    /// has said yes to it.
    func testABrowserCallWithAnOpenQuestionIsNotRecordedInPlaceOfTheNextTeamsCall() async throws {
        let rig = try makeWatchChoicesRig { $0.watchBrowserMeetings = true }
        let prompt = OpenPrompt()

        let run = await runTwoTeamsCalls(on: rig, turnTeamsOff: true, besides: WatchChoicesRig.chromeCall, firstCallAt: 1, prompt: prompt)

        XCTAssertEqual(run.recorded, [1234], "only the first Teams call may be recorded")
    }

    func testABrowserCallAnsweredWithNoIsNotRecordedInPlaceOfTheNextTeamsCall() async throws {
        let rig = try makeWatchChoicesRig { $0.watchBrowserMeetings = true }

        let run = await runTwoTeamsCalls(on: rig, turnTeamsOff: true, besides: WatchChoicesRig.chromeCall, declined: "Google Chrome")

        XCTAssertEqual(run.recorded, [1234], "only the first Teams call may be recorded")
    }

    #if !APPSTORE
        func testASafariCallIsNotRecordedInPlaceOfTheNextTeamsCall() async throws {
            let rig = try makeWatchChoicesRig { $0.watchBrowserMeetings = true }
            rig.mic.processProvider = holdingTheMic("com.apple.WebKit.GPU")

            let run = await runTwoTeamsCalls(on: rig, turnTeamsOff: true)

            XCTAssertEqual(run.recorded, [1234], "only the first Teams call may be recorded")
        }
    #endif

    /// Another app that needs no question is recorded, but as a meeting of its
    /// own: the step out of the Teams recording is a real stop.
    func testAnotherAppsCallAfterTheFirstTeamsCallIsNoSplit() async throws {
        let rig = try makeWatchChoicesRig()

        let run = await runTwoTeamsCalls(on: rig, turnTeamsOff: true, besides: WatchChoicesRig.zoomCall)

        XCTAssertEqual(run.recorded, [1234, 20])
        XCTAssertFalse(run.causes.contains(.callSplit))
        XCTAssertEqual(try XCTUnwrap(run.pause), 0.05, accuracy: 0.01, "its count must stand, so the very next poll records it")
    }

    func testTheNextTeamsCallIsStillRecordedAtOnceNextToAnOpenQuestion() async throws {
        let rig = try makeWatchChoicesRig { $0.watchBrowserMeetings = true }

        let run = await runTwoTeamsCalls(on: rig, turnTeamsOff: false, besides: WatchChoicesRig.chromeCall, firstCallAt: 1)

        XCTAssertEqual(run.recorded, [1234, 1234])
        XCTAssertTrue(run.causes.contains(.callSplit))
        XCTAssertLessThan(try XCTUnwrap(run.secondStart), 0.1)
    }

    /// A detector that tells calls apart for an app that asks: the yes was for
    /// the first call, so the second must be asked about again.
    private final class TwoBrowserCalls: MeetingDetecting {
        let meeting: DetectedMeeting
        let call: () -> String

        init(_ meeting: DetectedMeeting, call: @escaping () -> String) {
            self.meeting = meeting
            self.call = call
        }

        func checkOnce() -> DetectedMeeting? {
            meeting
        }

        func isMeetingActive(_: DetectedMeeting) -> Bool {
            true
        }

        func activeCalls(_: DetectedMeeting) -> ActiveCalls {
            .ids([call()])
        }

        func reset(appName _: String?) {}
    }

    func testASecondCallOfAnAppThatAsksIsNotRecordedOnTheFirstAnswer() async throws {
        let rig = try makeWatchChoicesRig { $0.watchBrowserMeetings = true }
        rig.assertions.assertionProvider = { WatchChoicesRig.chromeCall }
        let meeting = try XCTUnwrap(confirm(rig.assertions))
        let clock = TestClock()
        let prompt = OpenPrompt()
        var recordings = 0
        var causes: [PhaseChangeCause] = []
        var call = "first"
        let loop = WatchLoop(
            detector: TwoBrowserCalls(meeting) { call },
            recorderFactory: {
                recordings += 1
                return makeMockRecorder()
            },
            pollInterval: 0.05, endGracePeriod: 0.5, notifier: prompt,
            nowProvider: { clock.now }, sleepProvider: { await clock.sleep(for: $0) },
        )
        loop.permissionChecker = { .allHealthy }
        loop.onStateChange = { _, _, cause in causes.append(cause) }
        loop.start()
        defer { loop.stop() }
        await waitFor(prompt.isOpen, timeout: .seconds(10))
        XCTAssertTrue(loop.answerParkedConsent(granted: true))
        await waitFor(loop.activeRecorder != nil, timeout: .seconds(10))

        call = "second"
        await waitFor(prompt.isOpen || recordings > 1, timeout: .seconds(10))

        XCTAssertTrue(prompt.isOpen)
        XCTAssertEqual(recordings, 1)
        XCTAssertFalse(causes.contains(.callSplit), "with no recording to follow, the stop is a real one")
    }
}
