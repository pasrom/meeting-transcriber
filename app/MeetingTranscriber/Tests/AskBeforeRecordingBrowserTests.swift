@testable import Core
@testable import Detection
@testable import Pipeline
import XCTest

/// "Ask before recording" next to an open browser question. There is one
/// question at a time, and the browser's stays open for minutes.
@MainActor
final class AskBeforeRecordingBrowserTests: XCTestCase {
    /// A loop whose question about the browser meeting is on screen.
    private func loopAskingAboutTheBrowser(_ rig: AskFirstRig, askingFirst: [String]) async throws -> WatchLoop {
        let loop = try makeAskFirstLoop(
            rig, watching: [\.watchBrowserMeetings, \.watchTeams, \.watchWhatsApp, \.watchFaceTime], askingFirst: askingFirst,
        )
        rig.assertions = AskFirstRig.browserCall
        loop.start()
        await waitUntil(rig.prompt.count == 1)
        XCTAssertEqual(loop.pendingConsentApp, "Google Chrome")
        XCTAssertNil(loop.pendingQuestion?.call)
        return loop
    }

    func testACallTakesThePlaceOfTheBrowserQuestionWhichComesBack() async throws {
        let rig = AskFirstRig()
        let loop = try await loopAskingAboutTheBrowser(rig, askingFirst: ["WhatsApp"])
        defer { loop.stop() }

        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.bodies.last, "A call is active in WhatsApp.")
        XCTAssertEqual(loop.pendingConsentApp, "WhatsApp")
        await rig.waitForPolls(5)
        XCTAssertEqual(rig.prompt.count, 2, "and the browser does not take it back meanwhile")
        XCTAssertEqual(rig.recorded, [])

        rig.prompt.answer(.declined)
        await waitUntil(rig.prompt.count == 3)
        XCTAssertEqual(rig.prompt.bodies.last, "A meeting is active in Google Chrome.", "no quiet period: nobody said no")
        XCTAssertEqual(rig.recorded, [])
    }

    /// The menu was opened on the browser question, and the call takes its place
    /// before the click.
    func testAnAnswerFromTheMenuDoesNotReachTheQuestionThatTookThePlace() async throws {
        for granted in [true, false] {
            let rig = AskFirstRig()
            let loop = try await loopAskingAboutTheBrowser(rig, askingFirst: ["WhatsApp"])
            defer { loop.stop() }
            let shown = try XCTUnwrap(loop.pendingQuestion?.id)
            rig.microphone = [AskFirstRig.whatsAppID]
            await waitUntil(rig.prompt.count == 2)
            let open = try XCTUnwrap(loop.pendingQuestion)

            XCTAssertFalse(loop.answerParkedConsent(granted: granted, to: shown))
            await rig.waitForPolls(5)
            XCTAssertTrue(rig.prompt.isOpen)
            XCTAssertEqual(loop.pendingQuestion, open)
            XCTAssertEqual(loop.consentCalls["WhatsApp"]?.answer, .pending)
            XCTAssertEqual(loop.consentCalls.count, 1, "nor is the browser refused")
            XCTAssertEqual(rig.recorded, [])

            XCTAssertTrue(loop.answerParkedConsent(granted: true, to: open.id))
            await waitUntil(rig.recorded == ["WhatsApp"])
            XCTAssertEqual(rig.recorded, ["WhatsApp"])
        }
    }

    /// Asked again and again, a call nobody answers about would keep the
    /// browser's question off the screen.
    func testAskingAgainAboutACallWaitsForTheBrowserQuestion() async throws {
        let rig = AskFirstRig()
        let loop = try await loopAskingAboutTheBrowser(rig, askingFirst: ["WhatsApp"])
        defer { loop.stop() }

        rig.microphone = [AskFirstRig.whatsAppID]
        await waitUntil(rig.prompt.count == 2)
        rig.prompt.answer(.expired)
        await waitUntil(rig.prompt.count == 3)
        rig.now += 61
        await rig.waitForPolls(5)
        XCTAssertEqual(rig.prompt.count, 3)
        XCTAssertEqual(loop.pendingConsentApp, "Google Chrome")

        rig.microphone = [AskFirstRig.whatsAppID, AskFirstRig.faceTimeID]
        await waitUntil(rig.recorded == ["FaceTime"])
        XCTAssertEqual(rig.recorded, ["FaceTime"], "nor does the waiting call hold up another app")
    }

    func testACallThatHasJustGoneLeavesTheBrowserQuestionUp() async throws {
        let rig = AskFirstRig()
        let loop = try await loopAskingAboutTheBrowser(rig, askingFirst: ["Microsoft Teams"])
        defer { loop.stop() }
        let shown = loop.pendingQuestion

        let gone = DetectedMeeting(pattern: .teams, windowTitle: "Call", ownerName: "MSTeams", windowPID: 700)
        XCTAssertTrue(loop.requestConsentIfNeeded(for: gone))
        XCTAssertEqual(loop.pendingQuestion, shown)
        XCTAssertTrue(rig.prompt.isOpen)
    }

    func testABrowserMeetingOfTheSameNameSettlesNothingAboutTheCall() throws {
        let rig = AskFirstRig()
        rig.microphone = [AskFirstRig.whatsAppID]
        let loop = try makeAskFirstLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        let call = DetectedMeeting(pattern: .whatsApp, windowTitle: "Call", ownerName: "WhatsApp", windowPID: 100)
        let page = DetectedMeeting(
            pattern: AppMeetingPattern(
                appName: "WhatsApp", ownerNames: [], meetingPatterns: [], requiresRecordingConsent: true,
            ),
            windowTitle: "Page", ownerName: "WhatsApp", windowPID: 101,
        )
        loop.followCall(of: call)
        loop.keepUnrecorded(call, answer: .declined)
        XCTAssertTrue(loop.requestConsentIfNeeded(for: page))
        XCTAssertNil(loop.pendingConsentApp, "while the no stands, the page is not asked about either")

        _ = loop.takeStartedCall(page)
        XCTAssertEqual(loop.consentCalls["WhatsApp"]?.answer, .refused)

        _ = loop.takeStartedCall(call)
        loop.followCall(of: page)
        loop.keepUnrecorded(page, answer: .declined)
        XCTAssertNil(loop.consentCall(in: .whatsApp), "nor does a no to the page answer for the call")
        XCTAssertNotNil(loop.consentCall(in: page.pattern))
    }

    /// The yes was given a moment before the poll that finds the call.
    func testAnAnswerToTheBrowserQuestionOnItsWayIsNotLost() async throws {
        let rig = AskFirstRig()
        let loop = try await loopAskingAboutTheBrowser(rig, askingFirst: ["WhatsApp"])
        defer { loop.stop() }

        rig.microphone = [AskFirstRig.whatsAppID]
        rig.prompt.answer(.granted)
        let call = DetectedMeeting(pattern: .whatsApp, windowTitle: "Call", ownerName: "WhatsApp", windowPID: 100)
        XCTAssertTrue(loop.requestConsentIfNeeded(for: call))
        XCTAssertNil(loop.consentCalls["WhatsApp"])

        await waitUntil(rig.recorded == ["Google Chrome"])
        XCTAssertEqual(rig.recorded, ["Google Chrome"])
    }

    /// The call was followed for a question that was not asked. Left so, it
    /// would wait for an answer to nothing and never be asked about.
    func testACallHeldBackByAnAnswerOnItsWayIsAskedAboutNext() async throws {
        let rig = AskFirstRig()
        let loop = try await loopAskingAboutTheBrowser(rig, askingFirst: ["WhatsApp"])
        defer { loop.stop() }

        rig.microphone = [AskFirstRig.whatsAppID]
        rig.prompt.answer(.declined)
        let call = DetectedMeeting(pattern: .whatsApp, windowTitle: "Call", ownerName: "WhatsApp", windowPID: 100)
        XCTAssertTrue(loop.requestConsentIfNeeded(for: call))
        XCTAssertNil(loop.consentCalls["WhatsApp"])
        XCTAssertEqual(loop.pendingConsentApp, "Google Chrome", "the answer has not landed yet")

        await waitUntil(rig.prompt.count == 2)
        XCTAssertEqual(rig.prompt.bodies.last, "A call is active in WhatsApp.")
        XCTAssertEqual(rig.recorded, [])
    }
}
