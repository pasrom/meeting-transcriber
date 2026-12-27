@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// What the watch loop does with a call of a process that only has the name of
/// a watched app.
@MainActor
final class UnknownProcessConsentTests: XCTestCase {
    private static let otherPID: Int32 = 701

    /// A Teams call of a process nobody at Microsoft signed.
    private static func otherCall(id: Int) -> [Int32: [[String: Any]]] {
        [otherPID: AskFirstRig.teamsCall(id: id)[700] ?? []]
    }

    private func start(_ rig: AskFirstRig) throws -> WatchLoop {
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: [])
        loop.start()
        return loop
    }

    func testTheKnownAppIsRecordedWithoutAQuestion() async throws {
        let rig = AskFirstRig()
        let loop = try start(rig)
        defer { loop.stop() }
        rig.assertions = AskFirstRig.teamsCall(id: 1)
        await rig.waitForPolls(4)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"])
        XCTAssertEqual(rig.prompt.count, 0)
    }

    func testAnUnknownProcessIsAskedAboutAndRecordedOnYes() async throws {
        for signer in [ProcessSigner.team(PowerAssertionFixture.zoom), .nobody] {
            let rig = AskFirstRig()
            rig.signers[Self.otherPID] = signer
            let loop = try start(rig)
            defer { loop.stop() }
            rig.assertions = Self.otherCall(id: 1)
            await rig.waitForPolls(4)
            XCTAssertEqual(rig.recorded, [], "\(signer)")
            XCTAssertEqual(rig.prompt.bodies, ["A call is active in an app that goes by the name Microsoft Teams."])
            XCTAssertEqual(rig.prompt.offeredNever, [false])

            rig.prompt.answer(.granted)
            await rig.waitForPolls(4)
            XCTAssertEqual(rig.recorded, ["Microsoft Teams"], "\(signer)")
            XCTAssertEqual(rig.prompt.count, 1, "asked once about the call")
        }
    }

    func testANoToAnUnknownProcessDoesNotSilenceTheApp() async throws {
        let rig = AskFirstRig()
        let loop = try start(rig)
        defer { loop.stop() }
        rig.assertions = Self.otherCall(id: 1)
        await rig.waitForPolls(4)
        rig.prompt.answer(.declined)
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.recorded, [])
        XCTAssertEqual(rig.prompt.count, 1, "the no holds for the call")

        rig.assertions.merge(AskFirstRig.teamsCall(id: 2)) { first, _ in first }
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"])
        XCTAssertEqual(rig.prompt.count, 1)
    }

    /// Read again by the next detection, it could be the app after all.
    func testANoHoldsWhenTheProcessIsKnownAfterAShortGapInTheCall() async throws {
        let rig = AskFirstRig()
        let loop = try start(rig)
        defer { loop.stop() }
        rig.assertions = Self.otherCall(id: 1)
        await rig.waitForPolls(4)
        rig.prompt.answer(.declined)
        await rig.waitForPolls(3)

        rig.signers[Self.otherPID] = .team(PowerAssertionFixture.microsoft)
        rig.assertions = [:]
        await rig.waitForPolls(4)
        rig.assertions = Self.otherCall(id: 1)
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.recorded, [])
        XCTAssertEqual(rig.prompt.count, 1)

        await rig.endCall { rig.assertions = [:] }
        rig.assertions = Self.otherCall(id: 2)
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"], "checked again for the next call")
        XCTAssertEqual(rig.prompt.count, 1)
    }

    /// Watching that comes back after a recording started by hand has checked
    /// no process yet.
    func testANoToAnUnknownProcessHoldsInTheLoopThatTakesOver() async throws {
        let rig = AskFirstRig()
        let first = try start(rig)
        rig.assertions = Self.otherCall(id: 1)
        await rig.waitForPolls(4)
        rig.prompt.answer(.declined)
        await rig.waitForPolls(3)
        let answered = first.answeredCalls
        first.stop()

        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: [])
        loop.start(knowing: answered)
        defer { loop.stop() }
        await rig.waitForPolls(3)
        rig.now += AskFirstRig.grace + 1
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.prompt.count, 1)

        rig.assertions = Self.otherCall(id: 2)
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.prompt.count, 2, "the next call is asked about")
        XCTAssertEqual(rig.recorded, [])
    }

    /// A loop that took over the answer about a call, after the process was
    /// checked again with another result.
    private func loopTakingOver(
        _ answer: ConsentAnswer, _ rig: AskFirstRig, asked: ProcessSigner, now: ProcessSigner, asksFirst: Bool = false,
    ) async throws -> WatchLoop {
        let askingFirst = asksFirst ? ["Microsoft Teams"] : []
        rig.signers[Self.otherPID] = asked
        let first = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: askingFirst)
        first.start()
        rig.assertions = Self.otherCall(id: 1)
        await rig.waitForPolls(4)
        rig.now += KnownProcesses.retryDelay
        await waitUntil(rig.prompt.isOpen)
        rig.prompt.answer(answer)
        await waitUntil(!first.answeredCalls.calls.isEmpty)
        let answered = first.answeredCalls
        first.stop()

        rig.signers[Self.otherPID] = now
        let loop = try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: askingFirst)
        loop.start(knowing: answered)
        return loop
    }

    func testANoHoldsForItsCallWhenTheNextLoopKnowsTheProcess() async throws {
        let rig = AskFirstRig()
        let loop = try await loopTakingOver(.declined, rig, asked: .unreadable(-1), now: .team(PowerAssertionFixture.microsoft))
        defer { loop.stop() }
        await rig.waitForPolls(6)
        rig.now += 700
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.recorded, [])
        XCTAssertEqual(rig.prompt.count, 1)

        rig.assertions = Self.otherCall(id: 2)
        await waitUntil(rig.recorded == ["Microsoft Teams"], "the next call is the app's, which records automatically")
        XCTAssertEqual(rig.prompt.count, 1)
    }

    /// The declined call drops out while the app records a call of its own, and
    /// is what is left when that one ends.
    func testANoHoldsWhenItsCallFollowsARecordedOne() async throws {
        let rig = AskFirstRig()
        let loop = try await loopTakingOver(.declined, rig, asked: .unreadable(-1), now: .team(PowerAssertionFixture.microsoft))
        defer { loop.stop() }
        rig.assertions = AskFirstRig.teamsCall(id: 2)
        await waitUntil(rig.recorded == ["Microsoft Teams"])
        await rig.waitForPolls(3)

        rig.assertions = Self.otherCall(id: 1)
        await waitUntil(loop.state == .watching)
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"])
        XCTAssertEqual(rig.prompt.count, 1)
    }

    /// The question comes back as one about the app, and a yes records the
    /// call to its end.
    func testSilenceIsAskedAboutAgainWhenTheNextLoopKnowsTheProcess() async throws {
        let rig = AskFirstRig()
        let loop = try await loopTakingOver(.expired, rig, asked: .unreadable(-1), now: .team(PowerAssertionFixture.microsoft))
        defer { loop.stop() }
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.recorded, [])
        rig.now += WatchLoop.unansweredPause + 1
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.bodies.last, "A call is active in Microsoft Teams.")

        rig.prompt.answer(.granted)
        await waitUntil(rig.recorded == ["Microsoft Teams"])
        await rig.waitForPolls(3)
        rig.now += AskFirstRig.grace + 1
        await rig.waitForPolls(3)
        XCTAssertEqual(loop.state, .recording, "the call goes on")
    }

    /// The app was replaced on disk, so its signature cannot be read any more.
    func testANoHoldsForItsCallWhenTheNextLoopDoesNotKnowTheProcess() async throws {
        let rig = AskFirstRig()
        let loop = try await loopTakingOver(
            .declined, rig, asked: .team(PowerAssertionFixture.microsoft), now: .unreadable(-1), asksFirst: true,
        )
        defer { loop.stop() }
        await rig.waitForPolls(3)
        rig.now += KnownProcesses.retryDelay
        await rig.waitForPolls(6)
        XCTAssertEqual(rig.prompt.count, 1)

        rig.assertions = Self.otherCall(id: 2)
        await rig.waitForPolls(3)
        rig.now += KnownProcesses.retryDelay
        await waitUntil(rig.prompt.count == 2, "the next call is asked about")
        XCTAssertEqual(rig.recorded, [])
    }

    func testAProcessNotReadableAtFirstIsRecordedWithoutAQuestionOnceItIsKnown() async throws {
        let rig = AskFirstRig()
        rig.signers[Self.otherPID] = .unreadable(-1)
        let loop = try start(rig)
        defer { loop.stop() }
        rig.assertions = Self.otherCall(id: 1)
        await rig.waitForPolls(4)
        XCTAssertEqual(rig.recorded, [])
        XCTAssertEqual(rig.prompt.count, 0)

        rig.signers[Self.otherPID] = .team(PowerAssertionFixture.microsoft)
        rig.now += KnownProcesses.retryDelay
        await rig.waitForPolls(4)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"])
        XCTAssertEqual(rig.prompt.count, 0)
    }
}
