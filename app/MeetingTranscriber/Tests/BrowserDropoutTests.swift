@testable import Core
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
            rig, watching: [\.watchBrowserMeetings, \.watchWhatsApp], askingFirst: askingFirst, gracePeriod: gracePeriod,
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
}
