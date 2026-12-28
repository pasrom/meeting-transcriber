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
        let answered = try XCTUnwrap(first.answeredCalls.calls.values.first?.askAgainAt)

        _ = try await XCTUnwrap(controller.beginManualRecording(Self.goneApp)).value
        await waitForWatching(controller)

        let restored = try XCTUnwrap(controller.watchLoop)
        XCTAssertNotIdentical(restored, first)
        XCTAssertEqual(restored.consentCall(in: Self.browserCall.pattern)?.askAgainAt, answered)
    }

    // MARK: - It starts because the user asked meanwhile

    func testWatchingStartsAfterTheRecordingWhenAskedForMeanwhile() async throws {
        let controller = makeController()
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        XCTAssertEqual(controller.afterRecording?.isOn, false, "watching was never on")

        controller.afterRecording?.onChoose()

        XCTAssertEqual(controller.afterRecording?.isOn, true)
        XCTAssertFalse(controller.isWatching, "not before the recording has ended")
        XCTAssertTrue(controller.isManualRecording, "which goes on")
        await controller.stopManualRecording()
        await waitForWatching(controller)
        XCTAssertNil(controller.afterRecording)
    }

    func testWatchingKeptOffCanBeAskedForAgain() async throws {
        let controller = makeController()
        try await recordWhileWatching(controller)
        controller.afterRecording?.onChoose()
        XCTAssertEqual(controller.afterRecording?.isOn, false)

        controller.afterRecording?.onChoose()
        await controller.stopManualRecording()

        await waitForWatching(controller)
    }

    /// The start can wait at the microphone prompt for as long as nobody
    /// answers. Start Watching would be refused then too.
    func testTheChoiceIsThereWhileTheRecordingStillStarts() async throws {
        let gate = AsyncGate()
        let makeRecorder: @MainActor () -> any RecordingProvider = { [recorder] in recorder }
        let controller = makeWatchingController(
            logDir: tmpDir,
            ensureMicAccess: {
                await gate.wait()
                return true
            },
            makeRecorder: makeRecorder,
        )
        addTeardownBlock { await controller.finishForQuit() }
        let start = try XCTUnwrap(controller.beginManualRecording(.microphone))
        await waitFor { await gate.hasWaiter }

        controller.afterRecording?.onChoose()
        XCTAssertEqual(controller.afterRecording?.isOn, true)
        await gate.open()
        _ = await start.value
        XCTAssertEqual(controller.afterRecording?.isOn, true, "the start keeps the choice")

        await controller.stopManualRecording()
        await waitForWatching(controller)
    }

    /// Chosen in a menu that was open when the recording ended.
    func testAChoiceThatComesAfterTheRecordingStartsWatchingAtOnce() async throws {
        let controller = makeController()
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        let shown = try XCTUnwrap(controller.afterRecording)
        await controller.stopManualRecording()
        XCTAssertNil(controller.watchLoop, "precondition")

        shown.onChoose()

        await waitForWatching(controller)
        shown.onChoose()
        XCTAssertTrue(controller.isWatching, "it only ever starts")
    }

    /// A recording takes a while to mix after the stop. Watching asked for only
    /// then has to know the same calls as watching asked for before the stop.
    func testTheRunningCallsAreLeftAloneWhetherWatchingIsAskedForBeforeOrAfterTheStop() async throws {
        for isAskedFirst in [true, false] {
            let controller = makeController { CallsDetector { [Self.zoomCall, Self.browserCall] } }
            _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
            let mixing = AsyncGate()
            recorder.stopGate = { await mixing.wait() }

            if isAskedFirst { controller.afterRecording?.onChoose() }
            let stop = Task { await controller.stopManualRecording() }
            await waitFor(controller.watchLoop?.activeRecorder == nil)
            XCTAssertTrue(controller.isManualRecording, "precondition: it still mixes")
            if !isAskedFirst { controller.afterRecording?.onChoose() }
            await mixing.open()
            await stop.value
            await waitForWatching(controller)

            let loop = try XCTUnwrap(controller.watchLoop)
            XCTAssertEqual(loop.callsLeftAlone.map(\.meeting), [Self.zoomCall], "asked first: \(isAskedFirst)")
            XCTAssertEqual(loop.consentCall(in: Self.browserCall.pattern)?.answer, .refused, "asked first: \(isAskedFirst)")
        }
    }

    /// The calls of a stop belong to that recording, not to the next one.
    func testTheCallsOfAnEarlierStopAreForgottenWithTheNextRecording() async throws {
        var live = [Self.zoomCall]
        let controller = makeController { CallsDetector { live } }
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        await controller.stopManualRecording()
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        live = []

        controller.afterRecording?.onChoose()

        XCTAssertEqual(controller.watchingToRestore?.callsLeftAlone.count, 0)
    }

    // MARK: - The start by itself at launch

    func testTheAutomaticStartWaitsForARecordingThatCameFirst() async throws {
        var askedForAccessibility = false
        let makeRecorder: @MainActor () -> any RecordingProvider = { [recorder] in recorder }
        let controller = makeWatchingController(
            logDir: tmpDir, requestAccessibility: { askedForAccessibility = true }, makeRecorder: makeRecorder,
        )
        addTeardownBlock { await controller.finishForQuit() }
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value

        controller.startWatchingAtLaunch()

        XCTAssertEqual(controller.afterRecording?.isOn, true)
        XCTAssertTrue(controller.isManualRecording, "which goes on")
        await controller.stopManualRecording()
        await waitForWatching(controller)
        XCTAssertFalse(askedForAccessibility, "nobody asked for it by hand")
    }

    func testTheAutomaticStartCanBeKeptOffDuringTheRecording() async throws {
        let controller = makeController()
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        controller.startWatchingAtLaunch()

        controller.afterRecording?.onChoose()
        await controller.stopManualRecording()

        _ = await controller.joinStart()
        XCTAssertNil(controller.watchLoop)
    }

    func testTheAutomaticStartWithoutARecordingStartsAtOnceAndNeverStops() async {
        let controller = makeController()
        controller.startWatchingAtLaunch()
        await waitForWatching(controller)

        controller.startWatchingAtLaunch()

        XCTAssertTrue(controller.isWatching)
        XCTAssertEqual(starts, 1)
    }

    // MARK: - It stays off

    /// Chosen in a menu that was open when the recording ended, with watching
    /// already on its way back: it goes off again, and until then the call that
    /// still runs is left alone.
    func testKeepingItOffAfterTheRecordingHasEndedSwitchesItOff() async throws {
        var live: [DetectedMeeting] = []
        let controller = makeController { CallsDetector { live } }
        await controller.startWatching()
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        let shown = try XCTUnwrap(controller.afterRecording)
        XCTAssertTrue(shown.isOn)
        live = [Self.zoomCall]
        answerDelay = .milliseconds(200)
        await controller.stopManualRecording()
        XCTAssertFalse(controller.isManualRecording, "precondition")
        XCTAssertFalse(controller.isWatching, "precondition: on its way")
        var recordings = 0
        recorder.onStart = { recordings += 1 }

        shown.onChoose()

        XCTAssertEqual(controller.watchingToRestore?.callsLeftAlone.map(\.meeting), [Self.zoomCall])
        _ = await controller.joinStart()
        await waitFor(controller.watchLoop == nil)
        XCTAssertNil(controller.watchLoop)
        XCTAssertEqual(recordings, 0, "the call that still runs")
    }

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
