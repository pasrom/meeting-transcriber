@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// The answer to a browser question is about the call it was asked about. A call
/// nobody said yes to has ended once the browser was inactive for a minute.
@MainActor
final class ConsentPerBrowserCallTests: XCTestCase {
    /// A loop whose question about the call in Google Chrome is on screen.
    private func askedLoop(
        _ rig: AskFirstRig, watching: [ReferenceWritableKeyPath<AppSettings, Bool>] = [],
    ) async throws -> WatchLoop {
        let loop = try makeAskFirstLoop(rig, watching: [\.watchBrowserMeetings] + watching, askingFirst: [])
        rig.assertions = AskFirstRig.browserCall
        loop.start()
        await waitUntil(rig.prompt.count == 1)
        XCTAssertEqual(loop.pendingConsentApp, "Google Chrome")
        return loop
    }

    private func endCall(_ rig: AskFirstRig) async {
        rig.assertions = [:]
        await rig.waitForPolls(3)
        rig.now += 60
        await rig.waitForPolls(3)
    }

    // MARK: - No answer outlives its call

    func testANoOrSilenceEndsWithTheCall() async throws {
        for answer in [ConsentAnswer.declined, .expired] {
            let rig = AskFirstRig()
            let loop = try await askedLoop(rig)
            defer { loop.stop() }
            rig.prompt.answer(answer)
            await rig.waitForPolls(5)
            XCTAssertEqual(rig.prompt.count, 1, "\(answer): not asked again during the call")

            await endCall(rig)
            rig.assertions = AskFirstRig.browserCall
            await waitUntil(rig.prompt.count == 2)
            XCTAssertEqual(rig.prompt.count, 2, "\(answer): the next call is asked about, seconds after the first")
            XCTAssertEqual(rig.recorded, [])
        }
    }

    func testAShortGapIsTheSameCall() async throws {
        let rig = AskFirstRig()
        let loop = try await askedLoop(rig)
        defer { loop.stop() }
        rig.prompt.answer(.declined)
        await rig.waitForPolls(3)

        rig.assertions = [:]
        await rig.waitForPolls(3)
        // Past the time that ends a recording, which is a setting.
        rig.now += 59
        await rig.waitForPolls(3)
        XCTAssertEqual(loop.consentCalls.values.map(\.hasLoggedPause), [false])
        rig.assertions = AskFirstRig.browserCall
        await rig.waitForPolls(5)
        XCTAssertEqual(loop.consentCalls.values.map(\.hasLoggedPause), [true])
        rig.now += AskFirstRig.grace + 1
        await rig.waitForPolls(5)

        XCTAssertEqual(rig.prompt.count, 1)
        XCTAssertEqual(rig.recorded, [])
    }

    /// A page that holds a connection hides every other call in that browser,
    /// so a no is not taken for the rest of the day.
    func testANoIsAskedAboutAgainAfterTenMinutesOfTheSameCall() async throws {
        let rig = AskFirstRig()
        let loop = try await askedLoop(rig)
        defer { loop.stop() }
        rig.prompt.answer(.declined)
        await rig.waitForPolls(3)

        rig.now += 599
        await rig.waitForPolls(5)
        XCTAssertEqual(rig.prompt.count, 1)
        rig.now += 1
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
    }

    func testSilenceIsAskedAboutAgainAfterAMinuteOfTheSameCall() async throws {
        let rig = AskFirstRig()
        let loop = try await askedLoop(rig)
        defer { loop.stop() }
        rig.prompt.answer(.expired)
        await rig.waitForPolls(3)

        rig.now += 59
        await rig.waitForPolls(5)
        XCTAssertEqual(rig.prompt.count, 1)
        rig.now += 1
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
    }

    /// The loop does not poll while it records.
    func testACallThatEndsDuringAnotherRecordingTakesItsNoAlong() async throws {
        let rig = AskFirstRig()
        let loop = try await askedLoop(rig, watching: [\.watchWhatsApp])
        defer { loop.stop() }
        rig.prompt.answer(.declined)
        await rig.waitForPolls(3)
        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.recorded == ["WhatsApp"])

        await endCall(rig)
        rig.assertions = AskFirstRig.browserCall
        await rig.waitForPolls(3)
        XCTAssertEqual(rig.prompt.count, 1, "nothing is asked while the loop records")
        await rig.endCalls()

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
    }

    func testTheQuestionIsTakenBackWhenTheCallEnds() async throws {
        let rig = AskFirstRig()
        let loop = try await askedLoop(rig)
        defer { loop.stop() }

        await endCall(rig)
        XCTAssertFalse(rig.prompt.isOpen)
        XCTAssertNil(loop.pendingQuestion)

        rig.assertions = AskFirstRig.browserCall
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2, "the next call gets its own")
    }

    func testANoDoesNotCarryIntoTheNextWatchSession() async throws {
        let rig = AskFirstRig()
        let loop = try await askedLoop(rig)
        rig.prompt.answer(.declined)
        await rig.waitForPolls(3)

        loop.stop()
        loop.start()
        defer { loop.stop() }

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
    }

    // MARK: - Whom an answer covers

    func testANoInOneBrowserLeavesAnotherAlone() async throws {
        let rig = AskFirstRig()
        let loop = try await askedLoop(rig)
        defer { loop.stop() }
        rig.prompt.answer(.declined)
        await rig.waitForPolls(3)

        rig.assertions[801] = [[
            "Process Name": "Brave Browser",
            "AssertName": "WebRTC has active PeerConnections",
            "AssertType": "NoIdleSleepAssertion",
            "AssertionId": 91,
        ]]
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.bodies.last, "A meeting is active in Brave Browser.")
    }

    /// "Never" ends with its entry in Settings, not with a quiet period of its own.
    func testNeverTakenBackInSettingsAsksAtOnce() async throws {
        let rig = AskFirstRig()
        let loop = try await askedLoop(rig)
        defer { loop.stop() }
        rig.prompt.answer(.never)
        await rig.waitForPolls(3)
        rig.now += 1200
        await rig.waitForPolls(5)
        XCTAssertEqual(rig.prompt.count, 1)

        rig.settings?.consentDeniedApps = []
        rig.now += AskFirstRig.cooldown
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.count, 2)
    }
}
