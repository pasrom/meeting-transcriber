@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// "Ask before recording" while the app is set to Off under Apps to Watch,
/// which applies at once: its next calls are not detected, but the call already
/// asked about is still followed and can still be recorded on a yes.
@MainActor
final class AskBeforeRecordingTurnedOffTests: XCTestCase {
    /// A built-in app found by its power assertion, and an added one found by
    /// its microphone: the two detectors, and the two ways Off is stored.
    private enum Case: CaseIterable {
        case builtIn, added

        var identity: String {
            self == .builtIn ? "Microsoft Teams" : "com.example.calls"
        }
    }

    /// A loop whose question about a call in the app is on screen.
    private func askedLoop(_ rig: AskFirstRig, about app: Case) async throws -> WatchLoop {
        let loop = switch app {
        case .builtIn: try makeAskFirstLoop(rig, watching: [\.watchTeams], askingFirst: [app.identity])
        case .added: try makeAskFirstLoop(rig, watching: [], askingFirst: [app.identity], addedApps: [app.identity])
        }
        beginCall(rig, in: app)
        loop.start()
        await waitUntil(rig.prompt.count == 1)
        XCTAssertEqual(rig.prompt.count, 1)
        return loop
    }

    private func beginCall(_ rig: AskFirstRig, in app: Case) {
        switch app {
        case .builtIn: rig.assertions = AskFirstRig.teamsCall(id: 1)
        case .added: rig.microphone = [app.identity]
        }
    }

    /// Off, chosen as the picker in Settings does.
    private func turnOff(_ app: Case, _ rig: AskFirstRig) throws {
        let settings = try XCTUnwrap(rig.settings)
        let teams = try XCTUnwrap(BuiltInCallApp.all.first { $0.setting == .watchTeams })
        let row = switch app {
        case .builtIn: WatchedAppRow(builtIn: teams, added: [])
        case .added: WatchedAppRow(builtIn: nil, added: [AddedCallApp(bundleID: app.identity)])
        }
        settings.setWatchChoice(.off, for: row)
        XCTAssertEqual(settings.watchChoice(for: row), .off)
        XCTAssertTrue(settings.askBeforeRecordingApps.contains(app.identity), "Off keeps the entry")
    }

    func testAYesAfterTheAppWasTurnedOffRecordsThatCallOnce() async throws {
        for app in Case.allCases {
            let rig = AskFirstRig()
            let loop = try await askedLoop(rig, about: app)
            defer { loop.stop() }

            try turnOff(app, rig)
            // Longer than the grace period, after which a call not seen has ended.
            await rig.waitForPolls(3)
            rig.now += AskFirstRig.grace + 1
            await rig.waitForPolls(3)
            XCTAssertTrue(rig.prompt.isOpen, "\(app): the question is about a call that goes on")
            XCTAssertEqual(rig.recorded, [], "\(app)")

            rig.prompt.answer(.granted)
            await waitUntil(!rig.recorded.isEmpty)
            XCTAssertEqual(rig.recorded.count, 1, "\(app)")

            await rig.endCall { rig.assertions = [:]; rig.microphone = [] }
            await waitUntil(loop.state == .watching)
            rig.now += AskFirstRig.cooldown
            beginCall(rig, in: app)
            await rig.waitForPolls(6)
            XCTAssertEqual(rig.recorded.count, 1, "\(app): the yes was for one call")
            XCTAssertEqual(rig.prompt.count, 1, "\(app): and the next one is not detected")
        }
    }

    func testAnUnansweredCallIsNotAskedAboutAgainOnceItsAppIsOff() async throws {
        for app in Case.allCases {
            let rig = AskFirstRig()
            let loop = try await askedLoop(rig, about: app)
            defer { loop.stop() }

            try turnOff(app, rig)
            rig.prompt.answer(.expired)
            await rig.waitForPolls(3)
            // Past the minute after which an unanswered call is asked about again.
            rig.now += 61
            await rig.waitForPolls(6)

            XCTAssertEqual(rig.prompt.count, 1, "\(app)")
            XCTAssertNil(loop.pendingConsentApp, "\(app)")
            XCTAssertEqual(rig.recorded, [], "\(app)")
        }
    }

    func testAnApprovedCallIsRecordedWhenItsAppIsTurnedOffDuringTheStart() async throws {
        for app in Case.allCases {
            let rig = AskFirstRig()
            let loop = try await askedLoop(rig, about: app)
            defer { loop.stop() }
            defer { rig.releaseFactory() }

            rig.holdFactory = true
            rig.prompt.answer(.granted)
            await waitUntil(rig.heldFactory != nil)
            try turnOff(app, rig)
            await rig.waitForPolls(3)
            rig.now += AskFirstRig.grace + 1
            await rig.waitForPolls(3)
            XCTAssertEqual(rig.recorded, [], "\(app)")
            rig.releaseFactory()

            await waitUntil(!rig.recorded.isEmpty)
            await rig.waitForPolls(3)
            XCTAssertEqual(rig.recorded.count, 1, "\(app)")
            XCTAssertEqual(loop.state, .recording, "\(app): it goes on to the end of its call")
        }
    }

    // MARK: - The last check before a recording

    /// Says once that the app needs no question, and from then on that it does.
    private final class ChangingChoice: ConsentDenyListStoring {
        var denyList = ConsentDenyList(denied: [])
        private var wasAsked = false

        func asksFirst(_: AppMeetingPattern) -> Bool {
            defer { wasAsked = true }
            return wasAsked
        }
    }

    /// The loop asks before it gets that far. Should a way in be added that
    /// does not, a call that waits for a yes must not even get a recorder.
    func testAMeetingThatNeedsAnAnswerGetsNoRecorderWhicheverWayItArrives() async {
        let meeting = DetectedMeeting(pattern: .whatsApp, windowTitle: "Call", ownerName: "WhatsApp", windowPID: 100)
        let prompt = AskFirstPrompt()
        var recordersBuilt = 0
        let loop = WatchLoop(
            detector: FixedMeetingDetector(meeting),
            recorderFactory: {
                recordersBuilt += 1
                return makeMockRecorder()
            },
            pollInterval: 1, endGracePeriod: AskFirstRig.grace, notifier: prompt,
            sleepProvider: { _ in try await Task.sleep(for: .milliseconds(2)) },
            denyListStore: ChangingChoice(),
        )
        loop.permissionChecker = { .allHealthy }
        loop.start()
        defer { loop.stop() }

        await waitUntil(prompt.isOpen)
        XCTAssertTrue(prompt.isOpen, "the next poll asks")
        XCTAssertEqual(recordersBuilt, 0)
    }
}
