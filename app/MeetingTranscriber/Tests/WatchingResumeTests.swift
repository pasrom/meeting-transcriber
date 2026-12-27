@testable import Audio
@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// A manual recording takes the place of meeting watching. When it ends,
/// watching has to come back, or the next meetings are missed without a word.
@MainActor
final class WatchingResumeTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!
    private let recorder = makeMockRecorder()
    /// Every start, of watching or a recording, asks for the microphone first.
    private var starts = 0
    private var answerDelay = Duration.zero

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "WatchingResumeTests")
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    /// Reports the calls that are live, one a poll, without those just reset.
    private final class CallsDetector: MeetingDetecting {
        private let live: () -> [DetectedMeeting]
        private var reset: Set<String> = []

        init(_ live: @escaping () -> [DetectedMeeting]) {
            self.live = live
        }

        func checkOnce() -> DetectedMeeting? {
            live().first { !reset.contains($0.pattern.appName) }
        }

        func isMeetingActive(_ meeting: DetectedMeeting) -> Bool {
            live().contains { $0.pattern == meeting.pattern }
        }

        func reset(appName: String?) {
            if let appName { reset.insert(appName) }
        }
    }

    private static let zoomCall = DetectedMeeting(
        pattern: .zoom, windowTitle: "Zoom Meeting", ownerName: "zoom.us", windowPID: 4343,
    )
    private static let browserCall = DetectedMeeting(
        pattern: AppMeetingPattern(
            appName: "Fjordfox", ownerNames: ["Fjordfox"], meetingPatterns: [], requiresRecordingConsent: true,
        ),
        windowTitle: "Call", ownerName: "Fjordfox", windowPID: 5632,
    )
    /// No process has it, so a recording of it ends at the first look.
    private static let goneApp = ManualRecordingRequest.app(pid: pid_t.max, appName: "Zoom", title: "Standup")

    private func makeController(
        makeDetector: @escaping () -> any MeetingDetecting = { makeSilentDetector() },
    ) -> WatchingController {
        let makeRecorder: @MainActor () -> any RecordingProvider = { [recorder] in recorder }
        let controller = makeWatchingController(
            logDir: tmpDir,
            ensureMicAccess: { [weak self] in
                self?.starts += 1
                try? await Task.sleep(for: self?.answerDelay ?? .zero)
                return true
            },
            makeDetector: makeDetector, makeRecorder: makeRecorder,
        )
        addTeardownBlock { await controller.finishForQuit() }
        return controller
    }

    /// Without watching back, `watchLoop` is still the recording's own loop,
    /// which knows no answers and no calls left alone.
    private func waitForWatching(
        _ controller: WatchingController, file: StaticString = #filePath, line: UInt = #line,
    ) async {
        await waitFor(controller.isWatching, timeout: regressionCeiling)
        XCTAssertTrue(controller.isWatching, "watching is not back", file: file, line: line)
    }

    /// Records with watching on beforehand, and checks what is shown meanwhile.
    private func recordWhileWatching(
        _ controller: WatchingController, _ request: ManualRecordingRequest = .microphone,
    ) async throws {
        await controller.startWatching()
        XCTAssertTrue(controller.isWatching, "precondition")
        let result = try await XCTUnwrap(controller.beginManualRecording(request)).value
        XCTAssertEqual(result, .started, "precondition")
    }

    // MARK: - It comes back

    func testWatchingComesBackAfterTheUserStopsTheRecording() async throws {
        let controller = makeController()
        try await recordWhileWatching(controller)
        XCTAssertFalse(controller.isWatching, "no meeting is detected meanwhile, and nothing may say so")
        XCTAssertTrue(controller.isManualRecording)
        XCTAssertTrue(controller.resumesWatching)

        await controller.stopManualRecording()
        await waitForWatching(controller)
        XCTAssertFalse(controller.resumesWatching)
    }

    func testWatchingComesBackAfterAStopOverTheAPI() async throws {
        let controller = makeController()
        try await recordWhileWatching(controller)
        answerDelay = .milliseconds(100)

        let outcome = await controller.applyRecordAction(.stop)

        XCTAssertEqual(outcome, .changed)
        XCTAssertTrue(controller.isWatching, "the answer describes the state after it")
    }

    func testWatchingComesBackAfterTheRecordedAppQuit() async throws {
        let controller = makeController()
        try await recordWhileWatching(controller, Self.goneApp)

        await waitForWatching(controller)

        XCTAssertTrue(recorder.stopCalled, "test premise: the recording ended by itself")
        XCTAssertTrue(controller.isWatching)
    }

    /// A recording can be over before its start has reported back, and the end
    /// then leaves watching to the start.
    func testWatchingComesBackAfterARecordingThatWasOverAtOnce() async {
        let controller = makeController()
        controller.watchingToRestore = WatchingToRestore()

        await controller.restoreWatching(after: .started)

        XCTAssertTrue(controller.isWatching)
    }

    func testWatchingComesBackAfterARecordingThatWasLost() async throws {
        recorder.mixPath = nil // the stop finds no audio and throws
        let controller = makeController()
        try await recordWhileWatching(controller)

        await controller.stopManualRecording()
        await waitForWatching(controller)
    }

    func testWatchingComesBackAfterTwoRecordingsInARow() async throws {
        let controller = makeController()
        try await recordWhileWatching(controller)
        await controller.stopManualRecording()

        // At once, while watching is still on its way back.
        let second = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        XCTAssertEqual(second, .started)
        XCTAssertFalse(controller.isWatching)
        XCTAssertTrue(controller.resumesWatching)

        await controller.stopManualRecording()
        await waitForWatching(controller)
    }

    /// The meeting declined before the recording is still going on after it.
    func testTheAnswersToBrowserPromptsAreKept() async throws {
        let controller = makeController()
        await controller.startWatching()
        let first = try XCTUnwrap(controller.watchLoop)
        first.followCall(of: Self.browserCall)
        first.keepUnrecorded(Self.browserCall, answer: .declined)
        let answered = try XCTUnwrap(first.answeredBrowserCalls.calls.values.first?.askAgainAt)

        _ = try await XCTUnwrap(controller.beginManualRecording(Self.goneApp)).value
        await waitForWatching(controller)

        let restored = try XCTUnwrap(controller.watchLoop)
        XCTAssertNotIdentical(restored, first)
        XCTAssertEqual(restored.consentCall(in: Self.browserCall.pattern)?.askAgainAt, answered)
    }

    // MARK: - It stays off

    func testWatchingStaysOffWhenItWasOffBefore() async throws {
        let controller = makeController()
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        XCTAssertFalse(controller.resumesWatching)

        await controller.stopManualRecording()

        _ = await controller.joinStart()
        XCTAssertNil(controller.watchLoop)
    }

    func testWatchingStaysOffWhenSwitchedOffInTheMenuMeanwhile() async throws {
        let controller = makeController()
        try await recordWhileWatching(controller)

        controller.keepWatchingOff()
        XCTAssertFalse(controller.resumesWatching)
        await controller.stopManualRecording()

        _ = await controller.joinStart()
        XCTAssertNil(controller.watchLoop)
    }

    func testWatchingStaysOffWhenSwitchedOffOverTheAPIMeanwhile() async throws {
        let controller = makeController()
        try await recordWhileWatching(controller)

        let outcome = await controller.applyWatchAction(.stop)
        XCTAssertEqual(outcome, .unchanged)
        await controller.stopManualRecording()

        _ = await controller.joinStart()
        XCTAssertNil(controller.watchLoop)
    }

    func testWatchingStaysOffWhileTheAppQuits() async throws {
        let controller = makeController()
        try await recordWhileWatching(controller)
        let before = starts

        await controller.finishForQuit()

        XCTAssertTrue(recorder.stopCalled)
        _ = await controller.joinStart()
        XCTAssertNil(controller.watchLoop)
        XCTAssertEqual(starts, before)
    }

    // MARK: - The call that goes on

    /// The user stopped the recording of a call that is still running: it must
    /// not start over by itself.
    func testACallStillRunningAtTheUsersStopIsLeftAlone() async throws {
        var live: [DetectedMeeting] = []
        let controller = makeController { CallsDetector { live } }
        try await recordWhileWatching(controller)
        live = [Self.zoomCall]

        await controller.stopManualRecording()
        await waitForWatching(controller)

        XCTAssertEqual(controller.watchLoop?.callsLeftAlone.map(\.meeting), [Self.zoomCall])
    }

    /// Not asked about at once, but not kept quiet for good either.
    func testABrowserMeetingStillRunningAtTheUsersStopCountsAsDeclined() async throws {
        var live: [DetectedMeeting] = []
        let controller = makeController { CallsDetector { live } }
        try await recordWhileWatching(controller)
        live = [Self.browserCall]

        await controller.stopManualRecording()
        await waitForWatching(controller)

        let loop = try XCTUnwrap(controller.watchLoop)
        XCTAssertEqual(loop.callsLeftAlone.count, 0)
        let declined = try XCTUnwrap(loop.consentCall(in: Self.browserCall.pattern))
        XCTAssertEqual(declined.answer, .refused)
        XCTAssertFalse(declined.isDueAgain(at: Date()))
        XCTAssertTrue(declined.isDueAgain(at: Date().addingTimeInterval(700)))
    }

    /// A recording that ended by itself was not stopped by anybody.
    func testACallRunningWhenTheRecordingEndsByItselfIsNotLeftAlone() async throws {
        var live: [DetectedMeeting] = []
        let controller = makeController { CallsDetector { live } }
        try await recordWhileWatching(controller, Self.goneApp)
        live = [Self.zoomCall]

        await waitForWatching(controller)

        XCTAssertEqual(controller.watchLoop?.callsLeftAlone.count, 0)
    }
}
