@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// "Ask before recording" for native call apps, driven through the production
/// wiring: the stored setting, `WatchingController.defaultDetectors`, the real
/// `MicInputDetector` and `PowerAssertionDetector`, and `WatchLoop`.
/// `AskBeforeRecordingStartTests` covers a yes on its way to the recorder.
@MainActor
final class AskBeforeRecordingTests: XCTestCase {
    // MARK: - Waiting for the answer

    func testAnAppSetToAskWaitsForTheAnswerBeforeRecording() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        await rig.waitForPolls(5)
        XCTAssertEqual(rig.recorded, [], "nothing may be recorded while the question is open")
        XCTAssertEqual(rig.prompt.count, 1, "one question, not one per poll")
        XCTAssertEqual(rig.prompt.bodies.first?.contains("WhatsApp"), true)
        XCTAssertEqual(loop.pendingConsentApp, "WhatsApp", "the menu bar mirrors the question")

        try loop.answerParkedConsent(granted: true, to: XCTUnwrap(loop.pendingQuestion?.id))
        await waitUntil(rig.recorded == ["WhatsApp"])
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
    }

    func testAnAppNotSetToAskStillRecordsOnItsOwn() async throws {
        // Asking is set for the other watched app: a switch that applied to all
        // apps would pass the test above and fail here.
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp, \.watchFaceTime], askingFirst: ["FaceTime"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.recorded == ["WhatsApp"])
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
        XCTAssertEqual(rig.prompt.count, 0)
    }

    // MARK: - A "no" is about this call

    func testARefusalHoldsForThatCallHoweverLongItLasts() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.declined)
        await rig.waitForPolls(5)
        // Well past the browser's ten-minute decline cooldown.
        rig.now += 3600
        await rig.waitForPolls(10)

        XCTAssertEqual(rig.prompt.count, 1, "the same call is not asked about twice")
        XCTAssertEqual(rig.recorded, [])
    }

    func testARefusalDoesNotCarryOverToTheNextCall() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.declined)

        await rig.endCalls()
        rig.microphone = [AskFirstRig.whatsAppID]

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2, "a new call seconds later is asked about")
        XCTAssertEqual(rig.recorded, [])
    }

    func testAShortDropoutIsNotANewCall() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.declined)

        rig.microphone = []
        await rig.waitForPolls(3)
        rig.now += AskFirstRig.grace / 3
        await rig.waitForPolls(3)
        rig.microphone = [AskFirstRig.whatsAppID]
        await rig.waitForPolls(10)

        XCTAssertEqual(rig.prompt.count, 1)
        XCTAssertEqual(rig.recorded, [])
    }

    func testSwitchingAskingOffDoesNotRecordACallAlreadyRefused() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.declined)
        try XCTUnwrap(rig.settings).askBeforeRecordingApps = []
        await rig.waitForPolls(10)
        XCTAssertEqual(rig.recorded, [], "the no stands for the call it was about")

        await rig.endCalls()
        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.recorded == ["WhatsApp"])
        XCTAssertEqual(rig.recorded, ["WhatsApp"], "the switch applies from the next call")
    }

    func testSwitchingAskingOffWhileUnansweredStillAsksAboutThatCall() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.expired)
        try XCTUnwrap(rig.settings).askBeforeRecordingApps = []
        await rig.waitForPolls(5)
        rig.now += 61

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, [], "silence is not a yes, whatever the switch says now")
    }

    func testTheGateKeepsToAnAskedCallWhateverTheDetectorReturns() throws {
        // The detector normally leaves an asked call out of its poll; the gate
        // does not rely on that to keep a refused call unrecorded.
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: [])
        let meeting = DetectedMeeting(
            pattern: .whatsApp, windowTitle: "WhatsApp Call", ownerName: "WhatsApp", windowPID: 100,
        )
        XCTAssertTrue(loop.recordsWithoutAsking(meeting))

        loop.followCall(of: meeting)
        loop.consentCalls["WhatsApp"]?.answer = .refused

        XCTAssertFalse(loop.recordsWithoutAsking(meeting))
        XCTAssertTrue(loop.requestConsentIfNeeded(for: meeting))
        XCTAssertNil(loop.pendingConsentApp, "and it is not asked about again")
    }

    func testNeverIsNotOfferedAndCountsAsANoAboutThisCall() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        XCTAssertEqual(rig.prompt.offeredNever, [false], "the switch under Apps to Watch is the never")
        rig.prompt.answer(.never)
        await rig.waitForPolls(10)
        XCTAssertEqual(rig.prompt.count, 1)
        XCTAssertEqual(rig.settings?.consentDeniedApps, [])

        await rig.endCalls()
        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2, "the next call is asked about")
        XCTAssertEqual(rig.recorded, [])
    }

    // MARK: - No answer

    func testAnUnansweredQuestionRecordsNothingAndIsAskedAgain() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.expired)
        await rig.waitForPolls(5)
        XCTAssertEqual(rig.prompt.count, 1, "quiet for a minute after silence")
        XCTAssertEqual(rig.recorded, [])

        rig.now += 61
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2, "silence is not a no: asked again while the call goes on")
        XCTAssertEqual(rig.recorded, [])
    }

    func testTheQuestionIsWithdrawnWhenTheCallEndsAndTheNextCallIsAsked() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        await rig.endCalls()
        XCTAssertFalse(rig.prompt.isOpen, "a question about a finished call is taken back")
        XCTAssertNil(loop.pendingConsentApp)

        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, [])
    }

    // MARK: - Other apps keep being detected

    func testAnOpenQuestionDoesNotHoldUpAnotherApp() async throws {
        // FaceTime sorts before WhatsApp, so WhatsApp gets through only if the
        // call being asked about no longer takes the poll's one meeting.
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp, \.watchFaceTime], askingFirst: ["FaceTime"])
        rig.microphone = [AskFirstRig.faceTimeID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        XCTAssertEqual(rig.prompt.bodies, ["A call is active in FaceTime and Phone."], "named as in Settings")
        XCTAssertEqual(loop.pendingQuestion?.call, .faceTime, "the menu bar words the question for a call")
        rig.microphone = [AskFirstRig.faceTimeID, AskFirstRig.whatsAppID]

        await waitUntil(rig.recorded == ["WhatsApp"])
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
    }

    func testAnotherAskingAppWaitingItsTurnDoesNotHoldUpACallEither() async throws {
        // One question at a time. Slack, which also asks and sorts before
        // WhatsApp, must not take the poll's one meeting while it waits.
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(
            rig,
            watching: [\.watchWhatsApp, \.watchFaceTime, \.watchSlack],
            askingFirst: ["FaceTime", "Slack"],
        )
        rig.microphone = [AskFirstRig.faceTimeID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.microphone = [AskFirstRig.faceTimeID, AskFirstRig.slackID, AskFirstRig.whatsAppID]

        await waitUntil(rig.recorded == ["WhatsApp"])
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
        XCTAssertEqual(rig.prompt.count, 1)
    }

    func testAnOpenTeamsQuestionDoesNotHoldUpACallOfTheOtherDetector() async throws {
        // Teams comes from the assertion detector, which the composite asks
        // first; WhatsApp from the microphone detector.
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams, \.watchWhatsApp], askingFirst: ["Microsoft Teams"])
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.microphone = [AskFirstRig.whatsAppID]

        await waitUntil(rig.recorded == ["WhatsApp"])
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
    }

    func testARefusedCallDoesNotStopAnotherAppFromBeingAskedAbout() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp, \.watchFaceTime], askingFirst: ["FaceTime", "WhatsApp"])
        rig.microphone = [AskFirstRig.faceTimeID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.declined)
        rig.microphone = [AskFirstRig.faceTimeID, AskFirstRig.whatsAppID]

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.bodies.last?.contains("WhatsApp"), true)
        XCTAssertEqual(rig.recorded, [])
    }

    // MARK: - No recording on an answer about another call

    func testTheNextTeamsCallIsAskedAboutBeforeItIsRecorded() async throws {
        // A Teams call replaced by another one is split without a fresh
        // detection round (issue #765), which must not skip the question.
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: ["Microsoft Teams"])
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.granted)
        await waitUntil(rig.recorded == ["Microsoft Teams"])
        await rig.waitForPolls(3)

        rig.assertions = AskFirstRig.teamsCall(id: 2)

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"], "the second call waits for its own answer")
        XCTAssertFalse(rig.resets.contains(nil), "its count stands, so it is asked about on the next poll")
    }

    func testACallThatReachesTheDurationCapIsAskedAboutAgain() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: ["Microsoft Teams"], maxDuration: 100)
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.granted)
        await waitUntil(rig.recorded == ["Microsoft Teams"])
        await rig.waitForPolls(3)
        rig.now += 101
        await waitUntil(loop.state == .watching)
        rig.now += AskFirstRig.cooldown

        await waitUntil(rig.prompt.count == 2)
        await rig.waitForPolls(5)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"], "nothing records until the answer")
        rig.prompt.answer(.granted)
        await waitUntil(rig.recorded.count == 2)
        XCTAssertEqual(rig.recorded.count, 2)
    }

    func testAYesForACallThatEndedDoesNotRecordTheNextOne() async throws {
        // WhatsApp call A is asked about, a Teams call records meanwhile, the
        // yes for A arrives, A ends and B starts before Teams is over.
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams, \.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        await waitUntil(rig.recorded == ["Microsoft Teams"])
        rig.prompt.answer(.granted)
        await rig.waitForPolls(3)

        await rig.endCall { rig.microphone = [] }
        rig.microphone = [AskFirstRig.whatsAppID]
        await rig.waitForPolls(3)
        await rig.endCall { rig.assertions = [:] }

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"])
    }

    func testAYesDoesNotCarryToACallThatBeganWhileARecordingWasMixed() async throws {
        // Mixing takes seconds and the loop does not poll meanwhile: call A
        // ends and call B starts during it.
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams, \.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }
        defer { rig.releaseStop() }

        await waitUntil(rig.prompt.count == 1)
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        await waitUntil(rig.recorded == ["Microsoft Teams"])
        rig.prompt.answer(.granted)
        await rig.waitForPolls(3)

        rig.holdStops = true
        await rig.endCall { rig.assertions = [:] }
        await waitUntil(rig.heldStop != nil)
        await rig.endCalls()
        rig.microphone = [AskFirstRig.whatsAppID]
        await rig.waitForPolls(3)
        rig.releaseStop()

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"])
    }

    /// Two calls of one app, one question after the other: the menu still shows
    /// the first when the second is asked.
    func testAnAnswerFromTheMenuDoesNotReachTheNextCallOfTheSameApp() async throws {
        let rig = AskFirstRig()
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: ["Microsoft Teams"])
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        let shown = try XCTUnwrap(loop.pendingQuestion?.id)
        rig.assertions = AskFirstRig.teamsCall(id: 2)
        await waitUntil(rig.prompt.count == 2)

        XCTAssertFalse(loop.answerParkedConsent(granted: true, to: shown))
        await rig.waitForPolls(5)
        XCTAssertTrue(rig.prompt.isOpen)
        XCTAssertEqual(rig.recorded, [])
    }

    // MARK: - Production wiring

    func testTheLoopTheControllerBuildsAsksAboutAnAppSetToAsk() async throws {
        let prompt = AskFirstPrompt()
        func makeDetector() -> any MeetingDetecting {
            OneWhatsAppCallDetector()
        }
        let controller = try makeWatchingController(
            logDir: makeTempDirectory(prefix: "ask_first_controller"),
            notifier: prompt,
            makeDetector: makeDetector,
        )
        controller.settings.askBeforeRecordingApps = ["WhatsApp"]

        controller.toggleWatching()
        defer { controller.watchLoop?.stop() }

        await waitUntil(prompt.count == 1)
        XCTAssertEqual(prompt.count, 1)
        XCTAssertEqual(controller.watchLoop?.pendingConsentApp, "WhatsApp")
        XCTAssertNotEqual(controller.watchLoop?.state, .recording)
    }

    /// The menu-bar item as the app wires it, from the loop's question back to it.
    func testTheMenuAnswersTheQuestionItShows() async throws {
        let rig = AskFirstRig()
        let state = try AppState(
            pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: makeIsolatedSettings(), notifier: rig.prompt,
        )
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        state.watching.watchLoop = loop
        defer { loop.stop() }
        func ask(about app: AppMeetingPattern) async throws -> ConsentQuestion.ID {
            let count = rig.prompt.count
            let meeting = DetectedMeeting(pattern: app, windowTitle: "Call", ownerName: app.appName, windowPID: 100)
            XCTAssertTrue(loop.requestConsentIfNeeded(for: meeting))
            await waitUntil(rig.prompt.count == count + 1)
            return try XCTUnwrap(state.pendingConsent?.question)
        }

        let browser = AppMeetingPattern(appName: "Google Chrome", ownerNames: [], meetingPatterns: [], requiresRecordingConsent: true)
        let shown = try await ask(about: browser)
        let open = try await ask(about: .whatsApp)
        state.answerPendingConsent(shown, granted: true)
        XCTAssertTrue(rig.prompt.isOpen)
        XCTAssertEqual(state.pendingConsent?.question, open)
        state.answerPendingConsent(open, granted: true)
        XCTAssertFalse(rig.prompt.isOpen)
    }
}

private final class OneWhatsAppCallDetector: MeetingDetecting {
    func checkOnce() -> DetectedMeeting? {
        DetectedMeeting(pattern: .whatsApp, windowTitle: "WhatsApp Call", ownerName: "WhatsApp", windowPID: getpid())
    }

    func isMeetingActive(_: DetectedMeeting) -> Bool {
        true
    }

    func reset(appName _: String?) {}
}
