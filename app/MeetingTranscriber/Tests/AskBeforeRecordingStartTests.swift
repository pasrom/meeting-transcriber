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

        // The detector's cooldown after an error is 5 s of real time.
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
}
