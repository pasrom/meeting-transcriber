@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// "Ask before recording" for native call apps, driven through the production
/// wiring: the stored setting, `WatchingController.defaultDetectors`, the real
/// `MicInputDetector` and `PowerAssertionDetector`, and `WatchLoop`.
///
/// Time is virtual (`Rig.now`), and the loop's sleeps only count the polls, so
/// "the call ended" is a number of polls with the clock moved past the grace
/// period, not a real wait.
@MainActor
final class AskBeforeRecordingTests: XCTestCase {
    private static let whatsAppID = "net.whatsapp.WhatsApp"
    private static let faceTimeID = "com.apple.avconferenced"
    private static let slackID = "com.tinyspeck.slackmacgap"
    private static let grace: TimeInterval = 15

    // MARK: - Waiting for the answer

    func testAnAppSetToAskWaitsForTheAnswerBeforeRecording() async throws {
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        await polls(5, rig)
        XCTAssertEqual(rig.recorded, [], "nothing may be recorded while the question is open")
        XCTAssertEqual(rig.prompt.count, 1, "one question, not one per poll")
        XCTAssertEqual(rig.prompt.bodies.first?.contains("WhatsApp"), true)
        XCTAssertEqual(loop.pendingConsentApp, "WhatsApp", "the menu bar mirrors the question")

        loop.answerParkedConsent(granted: true)
        await waitFor(rig.recorded == ["WhatsApp"], timeout: .seconds(5))
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
    }

    func testAnAppNotSetToAskStillRecordsOnItsOwn() async throws {
        // Asking is set for the other watched app: a switch that applied to all
        // apps would pass the test above and fail here.
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp, \.watchFaceTime], askingFirst: ["FaceTime"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.recorded == ["WhatsApp"], timeout: .seconds(5))
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
        XCTAssertEqual(rig.prompt.count, 0)
    }

    // MARK: - A "no" is about this call

    func testARefusalHoldsForThatCallHoweverLongItLasts() async throws {
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.prompt.answer(.declined)
        await polls(5, rig)
        // Well past the browser's ten-minute decline cooldown.
        rig.now += 3600
        await polls(10, rig)

        XCTAssertEqual(rig.prompt.count, 1, "the same call is not asked about twice")
        XCTAssertEqual(rig.recorded, [])
    }

    func testARefusalDoesNotCarryOverToTheNextCall() async throws {
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.prompt.answer(.declined)

        await endCalls(rig)
        rig.microphone = [Self.whatsAppID]

        await waitFor(rig.prompt.count == 2, timeout: .seconds(5))
        XCTAssertEqual(rig.prompt.count, 2, "a new call seconds later is asked about")
        XCTAssertEqual(rig.recorded, [])
    }

    func testAShortDropoutIsNotANewCall() async throws {
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.prompt.answer(.declined)

        rig.microphone = []
        await polls(3, rig)
        rig.now += Self.grace / 3
        await polls(3, rig)
        rig.microphone = [Self.whatsAppID]
        await polls(10, rig)

        XCTAssertEqual(rig.prompt.count, 1)
        XCTAssertEqual(rig.recorded, [])
    }

    func testSwitchingAskingOffDoesNotRecordACallAlreadyRefused() async throws {
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.prompt.answer(.declined)
        try XCTUnwrap(rig.settings).askBeforeRecordingApps = []
        await polls(10, rig)
        XCTAssertEqual(rig.recorded, [], "the no stands for the call it was about")

        await endCalls(rig)
        rig.microphone = [Self.whatsAppID]
        await waitFor(rig.recorded == ["WhatsApp"], timeout: .seconds(5))
        XCTAssertEqual(rig.recorded, ["WhatsApp"], "the switch applies from the next call")
    }

    func testSwitchingAskingOffWhileUnansweredStillAsksAboutThatCall() async throws {
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.prompt.answer(.expired)
        try XCTUnwrap(rig.settings).askBeforeRecordingApps = []
        await polls(5, rig)
        rig.now += 61

        await waitFor(rig.prompt.count == 2, timeout: .seconds(5))
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, [], "silence is not a yes, whatever the switch says now")
    }

    func testTheGateKeepsToAnAskedCallWhateverTheDetectorReturns() throws {
        // The detector normally leaves an asked call out of its poll; the gate
        // does not rely on that to keep a refused call unrecorded.
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp], askingFirst: [])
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

    func testNeverStopsAskingAboutAndRecordingTheApp() async throws {
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.prompt.answer(.never)
        await endCalls(rig)
        rig.microphone = [Self.whatsAppID]
        await polls(10, rig)

        XCTAssertEqual(rig.prompt.count, 1)
        XCTAssertEqual(rig.recorded, [])
    }

    // MARK: - No answer

    func testAnUnansweredQuestionRecordsNothingAndIsAskedAgain() async throws {
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.prompt.answer(.expired)
        await polls(5, rig)
        XCTAssertEqual(rig.prompt.count, 1, "quiet for a minute after silence")
        XCTAssertEqual(rig.recorded, [])

        rig.now += 61
        await waitFor(rig.prompt.count == 2, timeout: .seconds(5))
        XCTAssertEqual(rig.prompt.count, 2, "silence is not a no: asked again while the call goes on")
        XCTAssertEqual(rig.recorded, [])
    }

    func testTheQuestionIsWithdrawnWhenTheCallEndsAndTheNextCallIsAsked() async throws {
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        await endCalls(rig)
        XCTAssertFalse(rig.prompt.isOpen, "a question about a finished call is taken back")
        XCTAssertNil(loop.pendingConsentApp)

        rig.microphone = [Self.whatsAppID]
        await waitFor(rig.prompt.count == 2, timeout: .seconds(5))
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, [])
    }

    // MARK: - Other apps keep being detected

    func testAnOpenQuestionDoesNotHoldUpAnotherApp() async throws {
        // FaceTime sorts before WhatsApp, so WhatsApp gets through only if the
        // call being asked about no longer takes the poll's one meeting.
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp, \.watchFaceTime], askingFirst: ["FaceTime"])
        rig.microphone = [Self.faceTimeID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.microphone = [Self.faceTimeID, Self.whatsAppID]

        await waitFor(rig.recorded == ["WhatsApp"], timeout: .seconds(5))
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
    }

    func testAnotherAskingAppWaitingItsTurnDoesNotHoldUpACallEither() async throws {
        // One question at a time. Slack, which also asks and sorts before
        // WhatsApp, must not take the poll's one meeting while it waits.
        let rig = Rig()
        let loop = try makeLoop(
            rig,
            watching: [\.watchWhatsApp, \.watchFaceTime, \.watchSlack],
            askingFirst: ["FaceTime", "Slack"],
        )
        rig.microphone = [Self.faceTimeID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.microphone = [Self.faceTimeID, Self.slackID, Self.whatsAppID]

        await waitFor(rig.recorded == ["WhatsApp"], timeout: .seconds(5))
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
        XCTAssertEqual(rig.prompt.count, 1)
    }

    func testAnOpenTeamsQuestionDoesNotHoldUpACallOfTheOtherDetector() async throws {
        // Teams comes from the assertion detector, which the composite asks
        // first; WhatsApp from the microphone detector.
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchTeams, \.watchWhatsApp], askingFirst: ["Microsoft Teams"])
        rig.assertions = teamsCall(id: 1)
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.microphone = [Self.whatsAppID]

        await waitFor(rig.recorded == ["WhatsApp"], timeout: .seconds(5))
        XCTAssertEqual(rig.recorded, ["WhatsApp"])
    }

    func testARefusedCallDoesNotStopAnotherAppFromBeingAskedAbout() async throws {
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchWhatsApp, \.watchFaceTime], askingFirst: ["FaceTime", "WhatsApp"])
        rig.microphone = [Self.faceTimeID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.prompt.answer(.declined)
        rig.microphone = [Self.faceTimeID, Self.whatsAppID]

        await waitFor(rig.prompt.count == 2, timeout: .seconds(5))
        XCTAssertEqual(rig.prompt.bodies.last?.contains("WhatsApp"), true)
        XCTAssertEqual(rig.recorded, [])
    }

    // MARK: - No recording on an answer about another call

    func testTheNextTeamsCallIsAskedAboutBeforeItIsRecorded() async throws {
        // A Teams call replaced by another one is split without a fresh
        // detection round (issue #765), which must not skip the question.
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchTeams], askingFirst: ["Microsoft Teams"])
        rig.assertions = teamsCall(id: 1)
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.prompt.answer(.granted)
        await waitFor(rig.recorded == ["Microsoft Teams"], timeout: .seconds(5))
        await polls(3, rig)

        rig.assertions = teamsCall(id: 2)

        await waitFor(rig.prompt.count == 2, timeout: .seconds(10))
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"], "the second call waits for its own answer")
    }

    func testAYesForACallThatEndedDoesNotRecordTheNextOne() async throws {
        // WhatsApp call A is asked about, a Teams call records meanwhile, the
        // yes for A arrives, A ends and B starts before Teams is over.
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchTeams, \.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.assertions = teamsCall(id: 1)
        await waitFor(rig.recorded == ["Microsoft Teams"], timeout: .seconds(5))
        rig.prompt.answer(.granted)
        await polls(3, rig)

        await endCall(rig) { rig.microphone = [] }
        rig.microphone = [Self.whatsAppID]
        await polls(3, rig)
        await endCall(rig) { rig.assertions = [:] }

        await waitFor(rig.prompt.count == 2, timeout: .seconds(10))
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"])
    }

    func testAYesDoesNotCarryToACallThatBeganWhileARecordingWasMixed() async throws {
        // Mixing takes seconds and the loop does not poll meanwhile: call A
        // ends and call B starts during it.
        let rig = Rig()
        let loop = try makeLoop(rig, watching: [\.watchTeams, \.watchWhatsApp], askingFirst: ["WhatsApp"])
        rig.microphone = [Self.whatsAppID]
        loop.start()
        defer { loop.stop() }
        defer { rig.releaseStop() }

        await waitFor(rig.prompt.count == 1, timeout: .seconds(5))
        rig.assertions = teamsCall(id: 1)
        await waitFor(rig.recorded == ["Microsoft Teams"], timeout: .seconds(5))
        rig.prompt.answer(.granted)
        await polls(3, rig)

        rig.holdStops = true
        await endCall(rig) { rig.assertions = [:] }
        await waitFor(rig.heldStop != nil, timeout: .seconds(5))
        await endCalls(rig)
        rig.microphone = [Self.whatsAppID]
        await polls(3, rig)
        rig.releaseStop()

        await waitFor(rig.prompt.count == 2, timeout: .seconds(5))
        XCTAssertEqual(rig.prompt.count, 2)
        XCTAssertEqual(rig.recorded, ["Microsoft Teams"])
    }

    // MARK: - Production wiring

    func testTheLoopTheControllerBuildsAsksAboutAnAppSetToAsk() async throws {
        let prompt = Prompt()
        func makeDetector() -> any MeetingDetecting {
            OneCallDetector()
        }
        let controller = try makeWatchingController(
            logDir: makeTempDirectory(prefix: "ask_first_controller"),
            notifier: prompt,
            makeDetector: makeDetector,
        )
        controller.settings.askBeforeRecordingApps = ["WhatsApp"]

        controller.toggleWatching()
        defer { controller.watchLoop?.stop() }

        await waitFor(prompt.count == 1, timeout: .seconds(5))
        XCTAssertEqual(prompt.count, 1)
        XCTAssertEqual(controller.watchLoop?.pendingConsentApp, "WhatsApp")
        XCTAssertNotEqual(controller.watchLoop?.state, .recording)
    }
}

// MARK: - Doubles and helpers

/// Outside the class body, which the type length limit counts.
extension AskBeforeRecordingTests {
    /// Parks every question, like the real notification, until it is answered.
    private final class Prompt: AppNotifying {
        private(set) var bodies: [String] = []
        private var continuation: CheckedContinuation<ConsentAnswer, Never>?

        var count: Int {
            bodies.count
        }

        var isOpen: Bool {
            continuation != nil
        }

        func notify(title _: String, body _: String, urgency _: NotificationUrgency) {}

        @MainActor
        func askToRecord(title _: String, body: String) async -> ConsentAnswer {
            bodies.append(body)
            return await withCheckedContinuation { continuation = $0 }
        }

        @discardableResult
        func answer(_ answer: ConsentAnswer) -> Bool {
            guard let continuation else { return false }
            self.continuation = nil
            continuation.resume(returning: answer)
            return true
        }

        func resolveBrowserConsent(granted: Bool) -> Bool {
            answer(granted ? .granted : .declined)
        }
    }

    /// What the fake Core Audio and IOKit report, and what the loop did with it.
    private final class Rig {
        /// Bundle IDs of the processes capturing the microphone.
        var microphone: Set<String> = []
        var assertions: [Int32: [[String: Any]]] = [:]
        var now = Date()
        var polls = 0
        /// App names of the recordings started, in order.
        var recorded: [String] = []
        var settings: AppSettings?
        let prompt = Prompt()
        /// Keeps the next stop from returning, as a long mix would.
        var holdStops = false
        var heldStop: CheckedContinuation<Void, Never>?

        func releaseStop() {
            holdStops = false
            heldStop?.resume()
            heldStop = nil
        }
    }

    private final class OneCallDetector: MeetingDetecting {
        func checkOnce() -> DetectedMeeting? {
            DetectedMeeting(pattern: .whatsApp, windowTitle: "WhatsApp Call", ownerName: "WhatsApp", windowPID: getpid())
        }

        func isMeetingActive(_: DetectedMeeting) -> Bool {
            true
        }

        func reset(appName _: String?) {}
    }

    /// A native Teams call, identified by its assertion ID.
    private func teamsCall(id: Int) -> [Int32: [[String: Any]]] {
        [700: [[
            "Process Name": "MSTeams",
            "AssertName": "Microsoft Teams Call in progress",
            "AssertType": "PreventUserIdleDisplaySleep",
            "AssertionId": id,
        ]]]
    }

    /// Let the loop poll `count` more times. Fails when it does not: "nothing
    /// was recorded" is also true of a loop that stalled.
    private func polls(_ count: Int, _ rig: Rig, file: StaticString = #filePath, line: UInt = #line) async {
        let target = rig.polls + count
        await waitFor(rig.polls >= target, timeout: .seconds(5))
        XCTAssertGreaterThanOrEqual(rig.polls, target, "the loop stopped polling", file: file, line: line)
    }

    /// Make a call go away for longer than the grace period.
    private func endCall(_ rig: Rig, _ remove: () -> Void) async {
        remove()
        await polls(3, rig)
        rig.now += Self.grace + 1
        await polls(3, rig)
    }

    /// The same for every call on the microphone.
    private func endCalls(_ rig: Rig) async {
        await endCall(rig) { rig.microphone = [] }
    }

    private func makeLoop(
        _ rig: Rig, watching: [ReferenceWritableKeyPath<AppSettings, Bool>], askingFirst: [String],
    ) throws -> WatchLoop {
        let settings = try makeIsolatedSettings()
        for app in [\.watchTeams, \.watchZoom, \.watchWebex] as [ReferenceWritableKeyPath<AppSettings, Bool>] {
            settings[keyPath: app] = false
        }
        for app in watching {
            settings[keyPath: app] = true
        }
        settings.askBeforeRecordingApps = askingFirst
        rig.settings = settings

        let detectors = WatchingController.defaultDetectors(settings: settings)
        let assertions = try XCTUnwrap(detectors.lazy.compactMap { $0 as? PowerAssertionDetector }.first)
        assertions.assertionProvider = { rig.assertions }
        assertions.windowListProvider = { [] }
        let microphone = try XCTUnwrap(detectors.lazy.compactMap { $0 as? MicInputDetector }.first)
        microphone.processProvider = {
            rig.microphone.sorted().enumerated().map { index, bundleID in
                .init(bundleID: bundleID, pid: pid_t(100 + index), isRunningInput: true)
            }
        }
        microphone.windowListProvider = { [] }
        microphone.mainAppPIDProvider = { _ in nil }

        let outputDir = try makeTempDirectory(prefix: "ask_first_audio")
        var built: WatchLoop?
        let loop = WatchLoop(
            detector: CompositeMeetingDetector(detectors),
            recorderFactory: {
                let recorder = MockRecorder()
                recorder.mixPath = outputDir.appendingPathComponent("\(UUID().uuidString).wav")
                recorder.stopGate = {
                    guard rig.holdStops else { return }
                    await withCheckedContinuation { rig.heldStop = $0 }
                }
                rig.recorded.append(built?.currentMeeting?.pattern.appName ?? "?")
                return recorder
            },
            pollInterval: 1,
            endGracePeriod: Self.grace,
            notifier: rig.prompt,
            nowProvider: { rig.now },
            sleepProvider: { _ in
                rig.polls += 1
                try await Task.sleep(for: .milliseconds(2))
            },
            denyListStore: ConsentDenyListStore(settings: settings),
        )
        loop.permissionChecker = {
            HealthCheckResult(screenRecording: .healthy, microphone: .healthy)
        }
        built = loop
        return loop
    }
}
