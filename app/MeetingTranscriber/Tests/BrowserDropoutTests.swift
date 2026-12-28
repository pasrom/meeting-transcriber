@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// A browser loses its call signal when the network drops, and gets it back
/// when the page has connected again: the recording goes on for a minute without
/// it, or for the grace period where that is longer. A native app has only the
/// grace period.
@MainActor
final class BrowserDropoutTests: XCTestCase {
    private static let firefoxID = "org.mozilla.firefox"

    /// A loop that records an approved call, in Google Chrome or in Firefox.
    private func recordingLoop(
        _ rig: AskFirstRig, inFirefox: Bool = false, gracePeriod: TimeInterval = AskFirstRig.grace, askingFirst: [String] = [],
    ) async throws -> WatchLoop {
        let loop = try makeAskFirstLoop(
            rig, watching: [\.watchBrowserMeetings, \.watchWhatsApp, \.watchTeams], askingFirst: askingFirst, gracePeriod: gracePeriod,
        )
        if inFirefox { rig.microphone = [Self.firefoxID] } else { rig.assertions = AskFirstRig.browserCall }
        loop.start()
        await waitFor(rig.prompt.isOpen)
        rig.prompt.answer(.granted)
        await waitFor(rig.recorded == [inFirefox ? "Firefox" : "Google Chrome"])
        return loop
    }

    private func dropOut(_ rig: AskFirstRig, for seconds: TimeInterval) async {
        rig.assertions = [:]
        rig.microphone = []
        await rig.waitForPolls(3)
        rig.now += seconds
        await rig.waitForPolls(3)
    }

    // MARK: - The rule

    func testABrowserMeetingIsWaitedForAtLeastAMinute() {
        let browser = AppMeetingPattern.browserMeetings
        XCTAssertEqual([1, 15, 60, 120].map(browser.endGap(gracePeriod:)), [60, 60, 60, 120])
        XCTAssertEqual([1, 15, 60, 120].map(AppMeetingPattern.zoom.endGap(gracePeriod:)), [1, 15, 60, 120])
    }

    // MARK: - In the loop

    func testARecordingGoesOnThroughADropout() async throws {
        for inFirefox in [false, true] {
            let rig = AskFirstRig()
            let loop = try await recordingLoop(rig, inFirefox: inFirefox)
            defer { loop.stop() }

            await dropOut(rig, for: 40)
            XCTAssertEqual(loop.state, .recording)
            if inFirefox { rig.microphone = [Self.firefoxID] } else { rig.assertions = AskFirstRig.browserCall }
            await rig.waitForPolls(3)
            // The second dropout is counted from its own start.
            await dropOut(rig, for: 40)

            XCTAssertEqual(loop.state, .recording)
            XCTAssertEqual(rig.recorded.count, 1)
            XCTAssertEqual(rig.prompt.count, 1)
        }
    }

    func testARecordingEndsAfterAMinuteWithoutTheCall() async throws {
        for inFirefox in [false, true] {
            let rig = AskFirstRig()
            let loop = try await recordingLoop(rig, inFirefox: inFirefox)
            defer { loop.stop() }

            await dropOut(rig, for: 59)
            XCTAssertEqual(loop.state, .recording)
            rig.now += 2
            await waitFor(loop.state == .watching)
        }
    }

    func testALongerGracePeriodCounts() async throws {
        let rig = AskFirstRig()
        let loop = try await recordingLoop(rig, gracePeriod: 120)
        defer { loop.stop() }

        await dropOut(rig, for: 119)
        XCTAssertEqual(loop.state, .recording)
        rig.now += 2
        await waitFor(loop.state == .watching)
    }

    func testANativeAppEndsAfterTheGracePeriod() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: [])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }
        await waitFor(rig.recorded == ["WhatsApp"])

        await dropOut(rig, for: AskFirstRig.grace - 1)
        XCTAssertEqual(loop.state, .recording)
        rig.now += 2
        await waitFor(loop.state == .watching)
    }

    // MARK: - Another app's call meanwhile

    /// The loop records one meeting at a time.
    func testTheWaitMakesWayForANativeCallAfterTheGracePeriod() async throws {
        let rig = AskFirstRig()
        let loop = try await recordingLoop(rig)
        defer { loop.stop() }

        await dropOut(rig, for: AskFirstRig.grace - 1)
        rig.microphone = [AskFirstRig.whatsAppID]
        await rig.waitForPolls(5)
        XCTAssertEqual(rig.recorded, ["Google Chrome"], "not before the grace period is over")

        rig.now += 2
        await waitFor(rig.recorded == ["Google Chrome", "WhatsApp"])
    }

    func testANativeCallThatAsksFirstIsAskedAboutAfterTheGracePeriod() async throws {
        let rig = AskFirstRig()
        let loop = try await recordingLoop(rig, askingFirst: ["WhatsApp"])
        defer { loop.stop() }

        await dropOut(rig, for: AskFirstRig.grace + 1)
        rig.microphone = [AskFirstRig.whatsAppID]
        await waitFor(rig.prompt.count == 2)
        XCTAssertEqual(loop.pendingConsentApp, "WhatsApp")
    }

    /// It is due to be asked about again after a minute, and not before.
    func testACallNobodyAnsweredAboutEndsTheWaitOnceItIsDueAgain() async throws {
        let rig = AskFirstRig()
        let loop = try makeAskFirstLoop(rig, watching: [\.watchBrowserMeetings, \.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [AskFirstRig.whatsAppID]
        loop.start()
        defer { loop.stop() }
        await waitFor(rig.prompt.isOpen)
        rig.prompt.answer(.expired)
        rig.assertions = AskFirstRig.browserCall
        await waitFor(rig.prompt.count == 2 && rig.prompt.isOpen)
        rig.prompt.answer(.granted)
        await waitFor(rig.recorded == ["Google Chrome"])

        rig.assertions = [:]
        await rig.waitForPolls(3)
        rig.now += WatchLoop.unansweredPause - 1
        rig.assertions = AskFirstRig.browserCall
        await rig.waitForPolls(3)
        rig.assertions = [:]
        await rig.waitForPolls(3)
        rig.now += AskFirstRig.grace + 1
        await waitFor(rig.prompt.count == 3)
        XCTAssertEqual(loop.pendingConsentApp, "WhatsApp")
    }

    /// Another browser's call waits: the signal of a page is no sure call.
    func testTheWaitDoesNotMakeWayForAnotherBrowser() async throws {
        let rig = AskFirstRig()
        let loop = try await recordingLoop(rig)
        defer { loop.stop() }

        await dropOut(rig, for: AskFirstRig.grace + 1)
        rig.microphone = [Self.firefoxID]
        await rig.waitForPolls(5)
        XCTAssertEqual(loop.state, .recording)
    }

    /// Nor does a process that only goes by the name of a native app.
    func testTheWaitDoesNotMakeWayForAnUnknownProcess() async throws {
        let rig = AskFirstRig()
        rig.signers[701] = .nobody
        let loop = try await recordingLoop(rig)
        defer { loop.stop() }

        await dropOut(rig, for: AskFirstRig.grace + 1)
        rig.assertions = [701: AskFirstRig.teamsCall(id: 1)[700] ?? []]
        await rig.waitForPolls(5)
        XCTAssertEqual(loop.state, .recording)
        XCTAssertEqual(rig.prompt.count, 1)
    }

    func testTheWaitDoesNotMakeWayForACallLeftAlone() async throws {
        let rig = AskFirstRig()
        let loop = try await recordingLoop(rig)
        defer { loop.stop() }
        rig.microphone = [AskFirstRig.whatsAppID]
        let call = DetectedMeeting(pattern: .whatsApp, windowTitle: "WhatsApp Call", ownerName: "WhatsApp", windowPID: 100)
        loop.callsLeftAlone = [CallLeftAlone(meeting: call, callIDsSeen: [])]

        rig.assertions = [:]
        await rig.waitForPolls(3)
        rig.now += AskFirstRig.grace + 1
        await rig.waitForPolls(5)
        XCTAssertEqual(loop.state, .recording)
    }
}
