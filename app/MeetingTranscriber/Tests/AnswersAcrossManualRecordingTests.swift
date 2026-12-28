@testable import Audio
@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// "Don't Record", or no answer, about a native call that goes on while a
/// recording started by hand takes the place of watching. Watching comes back
/// as a new loop, which must know the answer, and only for that call.
@MainActor
final class AnswersAcrossManualRecordingTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!
    private let recorder = makeMockRecorder()
    private let prompt = AskFirstPrompt()
    private let calls = Calls()

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "AnswersAcrossManualRecordingTests")
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    /// What every detector of a test sees.
    private final class Calls {
        var live: [DetectedMeeting] = []
        var polls = 0
    }

    private struct CallsDetector: MeetingDetecting {
        let calls: Calls

        func checkOnce() -> DetectedMeeting? {
            calls.polls += 1
            return calls.live.first
        }

        func isMeetingActive(_ meeting: DetectedMeeting) -> Bool {
            calls.live.contains { $0.pattern == meeting.pattern }
        }

        func reset(appName _: String?) {}
    }

    private static let call = DetectedMeeting(
        pattern: .whatsApp, windowTitle: "Call", ownerName: "WhatsApp", windowPID: 5632,
    )

    /// Watching, with a call in progress whose question was answered.
    private func makeController(answered answer: ConsentAnswer) async -> WatchingController {
        let makeRecorder: @MainActor () -> any RecordingProvider = { [recorder] in recorder }
        let controller = makeWatchingController(
            logDir: tmpDir, notifier: prompt, makeDetector: { [calls] in CallsDetector(calls: calls) },
            makeRecorder: makeRecorder,
        )
        addTeardownBlock { await controller.finishForQuit() }
        controller.settings.askBeforeRecordingApps = [Self.call.pattern.identity]
        controller.settings.pollInterval = 1
        controller.settings.endGrace = 1
        calls.live = [Self.call]
        await controller.startWatching()
        await waitUntil(prompt.isOpen)
        XCTAssertTrue(prompt.answer(answer), "precondition: asked about the call")
        await waitUntil(controller.watchLoop?.answeredCalls.calls.isEmpty == false)
        return controller
    }

    /// Waits until watching is back and has looked for calls.
    private func waitForAPoll(of controller: WatchingController, not first: WatchLoop?) async {
        await waitUntil(controller.isWatching && controller.watchLoop !== first)
        let before = calls.polls
        await waitUntil(calls.polls > before)
        XCTAssertGreaterThan(calls.polls, before, "watching is back")
    }

    // MARK: - The same call

    func testAnAnsweredCallIsNotAskedAboutAgainAfterAStartThatRecordedNothing() async throws {
        for (answer, isRefused) in [(ConsentAnswer.declined, true), (.declined, false), (.expired, true), (.expired, false)] {
            let asked = prompt.count
            let controller = await makeController(answered: answer)
            let first = controller.watchLoop
            controller.settings.noMic = isRefused
            recorder.onStart = { if !isRefused { throw RecorderError.noAudioData } }

            let result = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value

            XCTAssertEqual(result, isRefused ? .permissionRefused : .failed)
            await waitForAPoll(of: controller, not: first)
            XCTAssertNil(controller.watchLoop?.pendingConsentApp, "\(answer), refused: \(isRefused)")
            XCTAssertEqual(prompt.count, asked + 1, "\(answer), refused: \(isRefused)")
            controller.watchLoop?.stop()
        }
    }

    func testAnAnsweredCallIsNotAskedAboutAgainAfterARecordingThatEndedByItself() async throws {
        let controller = await makeController(answered: .declined)
        let first = controller.watchLoop

        // No process has this ID, so the recording ends at the first look.
        let result = try await XCTUnwrap(
            controller.beginManualRecording(.app(pid: pid_t.max, appName: "Zoom", title: "Standup")),
        ).value

        XCTAssertEqual(result, .started)
        await waitForAPoll(of: controller, not: first)
        // Set by the poll itself; the prompt is counted a moment later.
        XCTAssertNil(controller.watchLoop?.pendingConsentApp)
        XCTAssertEqual(prompt.count, 1)
    }

    // MARK: - The next call

    /// The recording outlasts the call. Without call IDs only somebody who
    /// kept looking can tell the next call from it.
    func testACallThatBeganAfterTheDeclinedOneEndedDuringTheRecordingIsAskedAbout() async throws {
        let controller = await makeController(answered: .declined)
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        XCTAssertTrue(controller.isManualRecording, "precondition")

        calls.live = []
        await waitUntil(controller.watchingToRestore?.stoppedLoop?.answeredCalls.calls.isEmpty == true)
        await controller.stopManualRecording()
        calls.live = [Self.call]

        await waitUntil(prompt.count == 2)
        XCTAssertEqual(prompt.count, 2)
    }

    // MARK: - Over the production detectors

    /// What a loop answers with after the question about a Teams call was
    /// answered and the loop was stopped for a recording by hand.
    private func answeredCalls(_ rig: AskFirstRig, _ answer: ConsentAnswer) async throws -> WatchLoop.AnsweredCalls {
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: ["Microsoft Teams"])
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        loop.start()
        await waitUntil(rig.prompt.isOpen)
        XCTAssertTrue(rig.prompt.answer(answer))
        await waitUntil(!loop.answeredCalls.calls.isEmpty)
        loop.stop()
        loop.followAnsweredCalls()
        return loop.answeredCalls
    }

    /// The choice is changed during the recording. A "no" stands for its call,
    /// whatever the app is set to by then.
    func testTheNoStandsForItsCallAndTheNextOneGoesByTheNewChoice() async throws {
        for choice in WatchChoice.allCases {
            let rig = AskFirstRig()
            let answered = try await answeredCalls(rig, .declined)
            let loop = try makeAskFirstLoop(
                rig, watching: choice == .off ? [] : [\.watchTeams], askingFirst: choice == .automatic ? [] : ["Microsoft Teams"],
            )
            loop.start(knowing: answered)
            defer { loop.stop() }
            await rig.waitForPolls(6)
            rig.now += 700
            await rig.waitForPolls(6)
            XCTAssertEqual(rig.prompt.count, 1, "\(choice)")
            XCTAssertEqual(rig.recorded, [], "\(choice)")

            rig.assertions = AskFirstRig.teamsCall(id: 2)
            await rig.waitForPolls(8)
            XCTAssertEqual(rig.prompt.count, choice == .askFirst ? 2 : 1, "\(choice)")
            XCTAssertEqual(rig.recorded.count, choice == .automatic ? 1 : 0, "\(choice)")
        }
    }

    /// Off and back on during the call. The new loop's detector never found the
    /// call, so with the app off it would take it for over, and the "no" with it.
    func testTheNoOutlastsTurningTheAppOffAndOnDuringItsCall() async throws {
        let rig = AskFirstRig()
        let answered = try await answeredCalls(rig, .declined)
        let loop = try makeAskFirstLoop(rig, watching: [], askingFirst: [])
        loop.start(knowing: answered)
        defer { loop.stop() }
        await rig.waitForPolls(3)
        rig.now += AskFirstRig.grace + 1
        await rig.waitForPolls(3)

        rig.settings?.watchTeams = true
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.recorded, [], "it is the call that was declined")

        rig.assertions = AskFirstRig.teamsCall(id: 2)
        await waitUntil(rig.recorded == ["Microsoft Teams"])
        XCTAssertEqual(rig.prompt.count, 1)
    }

    func testAQuitFollowsNoCalls() async throws {
        let controller = await makeController(answered: .declined)
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        XCTAssertNotNil(controller.watchingToRestore?.stoppedLoop, "precondition")

        await controller.finishForQuit()

        XCTAssertNil(controller.watchingToRestore)
    }

    /// Silence is no refusal: the pause goes on in the new loop, then it asks.
    func testAnUnansweredCallIsAskedAboutAgainAfterItsPause() async throws {
        let rig = AskFirstRig()
        let answered = try await answeredCalls(rig, .expired)
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: ["Microsoft Teams"])
        loop.start(knowing: answered)
        defer { loop.stop() }

        await rig.waitForPolls(6)
        XCTAssertEqual(rig.prompt.count, 1, "the minute is not over")
        rig.now += WatchLoop.unansweredPause + 1
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
    }
}
