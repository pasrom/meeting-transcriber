@testable import Audio
@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// "Ask before recording" between the yes and the recorder: the answer belongs
/// to one call, and it is that call, still going on, that has to be recorded.
@MainActor
final class AskBeforeRecordingStartTests: XCTestCase {
    /// A loop whose question about the call in `rig` is on screen.
    private func askedLoop(_ rig: AskFirstRig, about app: ReferenceWritableKeyPath<AppSettings, Bool>, named name: String) async throws -> WatchLoop {
        let loop = try makeAskFirstLoop(rig, watching: [app], askingFirst: [name])
        loop.start()
        await waitUntil(rig.prompt.count == 1)
        return loop
    }

    // MARK: - The recorder takes a while

    func testAYesDoesNotRecordTheCallThatBeganWhileTheRecorderWasBuilt() async throws {
        let rig = AskFirstRig()
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        let loop = try await askedLoop(rig, about: \.watchTeams, named: "Microsoft Teams")
        defer { loop.stop() }
        defer { rig.releaseFactory() }

        rig.holdFactory = true
        rig.prompt.answer(.granted)
        await waitUntil(rig.heldFactory != nil)
        rig.assertions = AskFirstRig.teamsCall(id: 2)
        rig.releaseFactory()

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2, "the second call gets a question of its own")
        XCTAssertEqual(rig.recorded, [])
        rig.prompt.answer(.granted)
        await waitUntil(!rig.recorded.isEmpty)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"], "and is recorded on its own yes")
    }

    func testNothingIsRecordedWhenTheApprovedCallEndsWhileTheRecorderIsBuilt() async throws {
        let rig = AskFirstRig()
        rig.microphone = [AskFirstRig.whatsAppID]
        let loop = try await askedLoop(rig, about: \.watchWhatsApp, named: "WhatsApp")
        defer { loop.stop() }
        defer { rig.releaseFactory() }

        rig.holdFactory = true
        rig.prompt.answer(.granted)
        await waitUntil(rig.heldFactory != nil)
        await rig.endCalls()
        rig.releaseFactory()
        await rig.waitForPolls(5)

        XCTAssertEqual(rig.recorded, [], "the microphone must not start after the call")
        XCTAssertEqual(loop.state, .watching)
        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2, "the next call is asked about")
    }

    /// The recorder's start blocks, so the loop cannot poll during it: what it
    /// started for is known from the question, not from the first poll after.
    func testACallThatBeginsDuringTheStartIsSplitOffAndAskedAbout() async throws {
        let rig = AskFirstRig()
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        let loop = try await askedLoop(rig, about: \.watchTeams, named: "Microsoft Teams")
        defer { loop.stop() }

        var causes: [PhaseChangeCause] = []
        loop.onStateChange = { causes.append($2) }
        rig.onStart = { rig.assertions = AskFirstRig.teamsCall(id: 2) }
        rig.prompt.answer(.granted)

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"])
        XCTAssertEqual(rig.recorders.first?.stopCalled, true)
        XCTAssertFalse(causes.isEmpty)
        XCTAssertFalse(causes.contains(.callSplit), "a call that waits for its answer is not the next recording")
    }

    func testSwitchingAskingOnWhileTheRecorderIsBuiltStillAsks() async throws {
        let rig = AskFirstRig()
        rig.microphone = [AskFirstRig.whatsAppID]
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: [])
        rig.holdFactory = true
        loop.start()
        defer { loop.stop() }
        defer { rig.releaseFactory() }

        await waitUntil(rig.heldFactory != nil)
        try XCTUnwrap(rig.settings).askBeforeRecordingApps = ["WhatsApp"]
        rig.releaseFactory()

        await waitUntil(rig.prompt.count == 1)
        XCTAssertEqual(rig.prompt.count, 1)
        XCTAssertEqual(rig.recorded, [])
    }

    // MARK: - The recorder cannot start

    func testAYesHoldsForTheRetryOfAStartThatFailed() async throws {
        let rig = AskFirstRig()
        rig.microphone = [AskFirstRig.whatsAppID]
        let loop = try await askedLoop(rig, about: \.watchWhatsApp, named: "WhatsApp")
        defer { loop.stop() }

        rig.onStart = {
            rig.onStart = nil
            throw RecorderError.noAudioData
        }
        rig.prompt.answer(.granted)

        await waitUntil(rig.recorded == ["WhatsApp"])
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
        XCTAssertEqual(rig.prompt.count, 1, "the user has said yes to this call")
    }

    func testAYesDoesNotCarryPastAFailedStartToTheNextCall() async throws {
        let rig = AskFirstRig()
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        let loop = try await askedLoop(rig, about: \.watchTeams, named: "Microsoft Teams")
        defer { loop.stop() }

        rig.onStart = {
            rig.onStart = nil
            rig.assertions = AskFirstRig.teamsCall(id: 2)
            throw RecorderError.noAudioData
        }
        rig.prompt.answer(.granted)

        await waitUntil(rig.onStart == nil)
        await rig.waitForPolls(3)
        rig.now += AskFirstRig.cooldown
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, [])
    }

    // MARK: - The call drops out for a moment

    func testAYesGivenDuringAShortDropoutRecordsOnceTheCallIsBack() async throws {
        let rig = AskFirstRig()
        rig.microphone = [AskFirstRig.whatsAppID]
        let loop = try await askedLoop(rig, about: \.watchWhatsApp, named: "WhatsApp")
        defer { loop.stop() }

        rig.microphone = []
        await rig.waitForPolls(2)
        rig.prompt.answer(.granted)
        await rig.waitForPolls(3)
        XCTAssertEqual(rig.recorded, [], "nothing to record while the call is gone")

        rig.now += AskFirstRig.grace / 3
        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.recorded == ["WhatsApp"])
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
        XCTAssertEqual(rig.prompt.count, 1)
    }

    func testAYesOutlivesADropoutThatFallsOnTheLoopsNextPoll() async throws {
        // The yes waits for a Teams recording to end, and WhatsApp is silent at
        // just that moment.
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
        await rig.endCall {
            rig.assertions = [:]
        } beforeTheLastPolls: {
            rig.microphone = []
        }
        await waitUntil(loop.state == .watching)
        await rig.waitForPolls(3)

        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.recorded.count == 2)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams", "WhatsApp"])
        XCTAssertEqual(rig.prompt.count, 1)
    }

    func testAYesGivenDuringADropoutEndsWithTheGracePeriod() async throws {
        let rig = AskFirstRig()
        rig.microphone = [AskFirstRig.whatsAppID]
        let loop = try await askedLoop(rig, about: \.watchWhatsApp, named: "WhatsApp")
        defer { loop.stop() }

        rig.microphone = []
        await rig.waitForPolls(2)
        rig.prompt.answer(.granted)
        rig.now += AskFirstRig.grace + 1
        await rig.waitForPolls(3)
        rig.microphone = [AskFirstRig.whatsAppID]

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, [])
    }

    /// The detector found the call, and it is gone when the question is about
    /// to be asked: with no call ID to follow, the next call would pass for it.
    func testACallGoneBeforeTheQuestionIsNotAskedAbout() throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: ["Microsoft Teams"])
        let call = DetectedMeeting(
            pattern: .teams, windowTitle: "Microsoft Teams Call", ownerName: "MSTeams", windowPID: 700,
        )

        XCTAssertTrue(loop.requestConsentIfNeeded(for: call), "and it is not recorded either")
        XCTAssertNil(loop.pendingConsentApp)

        rig.assertions = AskFirstRig.teamsCall(id: 1)
        XCTAssertTrue(loop.requestConsentIfNeeded(for: call))
        XCTAssertEqual(loop.pendingConsentApp, "Microsoft Teams")
        loop.stop()
    }

    // MARK: - Watching stops and starts

    /// Stopping is not an answer about the call, so watching it again asks
    /// again, and the browser's ten minutes of quiet have no part in it.
    func testStoppingTakesTheQuestionBackAndTheNextSessionAsksAgain() async throws {
        let rig = AskFirstRig()
        rig.microphone = [AskFirstRig.whatsAppID]
        let loop = try await askedLoop(rig, about: \.watchWhatsApp, named: "WhatsApp")

        loop.stop()
        XCTAssertFalse(rig.prompt.isOpen)
        XCTAssertTrue(loop.consentCalls.isEmpty, "taken back, not answered")
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, [])
    }

    /// The added app and the browser of one name share the policy's key.
    func testABrowsersQuietPeriodDoesNotSilenceANativeCall() async throws {
        let rig = AskFirstRig()
        rig.microphone = [AskFirstRig.whatsAppID]
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        loop.consentPolicy.recordDecline(app: "WhatsApp", now: rig.now)
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        XCTAssertEqual(rig.prompt.count, 1)
    }

    func testAYesDoesNotCarryIntoTheNextWatchSession() async throws {
        let rig = AskFirstRig()
        rig.microphone = [AskFirstRig.whatsAppID]
        let loop = try await askedLoop(rig, about: \.watchWhatsApp, named: "WhatsApp")
        rig.microphone = []
        await rig.waitForPolls(2)
        rig.prompt.answer(.granted)
        await rig.waitForPolls(2)

        loop.stop()
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, [])
    }

    /// Starting a recording by hand is the user's own yes to that recording,
    /// and it ends the watching the open question was asked for.
    func testAManualRecordingNeedsNoAnswerAndTakesTheOpenQuestionBack() async throws {
        let rig = AskFirstRig()
        rig.microphone = [AskFirstRig.whatsAppID]
        let loop = try await askedLoop(rig, about: \.watchWhatsApp, named: "WhatsApp")

        try await loop.startManualRecording(pid: getpid(), appName: "WhatsApp", title: "")
        XCTAssertFalse(rig.prompt.isOpen)
        await rig.waitUntilIdle()
        XCTAssertTrue(loop.consentCalls.isEmpty, "taken back, which is no answer about the call")
        XCTAssertEqual(rig.recorders.count, 1)
        await loop.stopManualRecording()
        XCTAssertEqual(rig.recorders.count, 1, "nothing else records behind it")
    }

    // MARK: - Mute

    func testAMuteWaitsForTheNextCallsAnswer() async throws {
        let rig = AskFirstRig()
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        let loop = try await askedLoop(rig, about: \.watchTeams, named: "Microsoft Teams")
        defer { loop.stop() }

        rig.prompt.answer(.granted)
        await waitUntil(loop.canMuteMic)
        loop.toggleMicMute()
        rig.assertions = AskFirstRig.teamsCall(id: 2)
        await waitUntil(rig.prompt.count == 2)
        await rig.waitForPolls(3)
        rig.prompt.answer(.granted)

        await waitUntil(rig.recorders.count == 2)
        XCTAssertEqual(rig.recorders.map(\.startedMicMuted), [false, true])
    }

    func testARecordingInBetweenUsesTheMuteUp() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams, \.watchWhatsApp], askingFirst: ["Microsoft Teams"])
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 1)
        rig.prompt.answer(.granted)
        await waitUntil(loop.canMuteMic)
        loop.toggleMicMute()
        rig.assertions = AskFirstRig.teamsCall(id: 2)
        await waitUntil(rig.prompt.count == 2)
        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.recorders.count == 2)
        rig.prompt.answer(.granted)
        await rig.endCalls()

        await waitUntil(rig.recorders.count == 3)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams", "WhatsApp", "Microsoft Teams"])
        XCTAssertEqual(rig.recorders.map(\.startedMicMuted), [false, false, false])
    }

    /// The user's stop of a manual recording was the answer for this call.
    func testACallLeftAloneIsNotAskedAboutButTheNextOneIs() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: ["Microsoft Teams"])
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        let call = DetectedMeeting(pattern: .teams, windowTitle: "Call", ownerName: "MSTeams", windowPID: 700)
        loop.callsLeftAlone = [CallLeftAlone(meeting: call, callIDsSeen: ["1"])]
        loop.start()
        defer { loop.stop() }

        await rig.waitForPolls(5)
        XCTAssertEqual(rig.prompt.count, 0)

        rig.assertions = AskFirstRig.teamsCall(id: 2)
        await rig.waitForPolls(2)
        rig.now += AskFirstRig.cooldown
        await waitUntil(rig.prompt.count == 1)
        XCTAssertEqual(rig.prompt.count, 1)
        XCTAssertEqual(rig.recorded, [], "nothing records until the answer")
    }
}
