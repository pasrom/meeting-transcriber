@testable import Audio
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// What a start does when the user answers the microphone prompt with no. The
/// health check ran before that and still says the microphone is fine.
@MainActor
final class WatchingControllerMicPermissionTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!
    private let notifier = RecordingNotifier()
    private let recorder = makeMockRecorder()
    private var granted = false
    private lazy var permissions = PermissionsController(notifier: notifier)

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "WatchingControllerMicPermissionTests")
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    private func makeController(noMic: Bool = false, granted: Bool = false) -> WatchingController {
        self.granted = granted
        permissions.handle(.allHealthy)
        let makeRecorder: @MainActor () -> any RecordingProvider = { [recorder] in recorder }
        let controller = makeWatchingController(
            logDir: tmpDir, notifier: notifier, ensureMicAccess: { [weak self] in self?.granted ?? false }, noMic: noMic,
            permissions: permissions, makeRecorder: makeRecorder,
        )
        addTeardownBlock {
            await controller.stopManualRecording()
            await controller.watchLoop?.stop()
        }
        return controller
    }

    /// Without what the channel monitor says about the mock's silent channels.
    private var titles: [String] {
        notifier.calls.map(\.title).filter { $0 != "Capture Channel Silent" }
    }

    func testAMicrophoneRecordingIsRefusedAndTheUserIsTold() async throws {
        let controller = makeController()

        let result = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value

        XCTAssertEqual(result, .permissionRefused)
        XCTAssertNil(controller.watchLoop)
        XCTAssertFalse(recorder.startCalled)
        XCTAssertEqual(notifier.calls.map(\.body), ["Permission problem: Microphone permission denied"])
    }

    /// The badge, `/state` and the body of a `412` read the stored health.
    func testTheRefusalIsKnownAtOnceAndNotReportedTwice() async throws {
        let controller = makeController()
        _ = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value
        XCTAssertEqual(permissions.health, HealthCheckResult(screenRecording: .healthy, microphone: .denied))

        // The activation that follows the prompt finds the same.
        permissions.handle(HealthCheckResult(screenRecording: .healthy, microphone: .denied))
        XCTAssertFalse(titles.contains("Permission Problem"))
    }

    /// Allowed in System Settings, then started from the menu or a Stream Deck
    /// key, which need not activate the app and so does not run the check.
    func testAccessAllowedMeanwhileCountsAtTheNextStart() async throws {
        let controller = makeController(granted: true)
        let app = ManualRecordingRequest.app(pid: getpid(), appName: "Chrome", title: "Standup")
        for (request, source) in [(.microphone, .micOnly), (app, .appAndMic(pid: getpid()))]
            as [(ManualRecordingRequest, RecordingSource)] {
            permissions.handle(HealthCheckResult(screenRecording: .healthy, microphone: .denied))
            let before = titles.count

            let result = try await XCTUnwrap(controller.beginManualRecording(request)).value

            XCTAssertEqual(result, .started)
            XCTAssertEqual(recorder.capturedSource, source)
            XCTAssertEqual(permissions.health, .allHealthy)
            XCTAssertEqual(Array(titles.dropFirst(before)), ["Manual Recording"])
            await controller.stopManualRecording()
        }
    }

    /// The grant is there, the microphone still does not work.
    func testAGrantDoesNotMakeABrokenMicrophoneHealthy() {
        let broken = HealthCheckResult(screenRecording: .healthy, microphone: .broken)
        permissions.handle(broken)
        XCTAssertFalse(permissions.noteMicrophoneAnswer(granted: true))
        XCTAssertEqual(permissions.health, broken)
    }

    /// A refused start over the API puts watching back, which asks again.
    func testARefusedRecordActionWhileWatchingTellsTheUserOnce() async {
        let controller = makeController()
        granted = true
        controller.toggleWatching(userInitiated: false)
        await waitFor(controller.isWatching)
        granted = false
        let outcome = await controller.applyRecordAction(.start)

        XCTAssertEqual(outcome, .refused)
        XCTAssertTrue(controller.isWatching, "watching is back")
        XCTAssertEqual(notifier.calls.map(\.body), ["Permission problem: Microphone permission denied"])
    }

    /// The meeting is worth having without the microphone, so a refusal never
    /// stops it, whether it came just now or long ago, and is told each time.
    func testAnAppRecordingGoesOnWithoutARefusedMicrophoneAndSaysSoEachTime() async throws {
        let controller = makeController()
        for refusal in ["fresh", "known"] {
            let before = titles.count
            let start = controller.beginManualRecording(.app(pid: getpid(), appName: "Chrome", title: "Standup"))
            let result = try await XCTUnwrap(start).value

            XCTAssertEqual(result, .started, refusal)
            XCTAssertEqual(recorder.capturedSource, .appOnly(pid: getpid()), refusal)
            XCTAssertEqual(Array(titles.dropFirst(before)), ["Recording Without Microphone"], refusal)
            let body = try XCTUnwrap(notifier.calls.last { $0.title == "Recording Without Microphone" }?.body)
            XCTAssertTrue(body.contains("Standup") && body.contains("Your side is not recorded"), body)
            await controller.stopManualRecording()
        }
    }

    /// Started from the app picker with watching on, which ends the watching
    /// first. The API cannot start an app recording.
    func testAnAppRecordingFromWatchingSaysSoOnce() async throws {
        let controller = makeController()
        controller.toggleWatching(userInitiated: false)
        await waitFor(controller.isWatching)
        let before = titles.count
        let start = controller.beginManualRecording(.app(pid: getpid(), appName: "Chrome", title: "Standup"))
        _ = try await XCTUnwrap(start).value
        XCTAssertEqual(Array(titles.dropFirst(before)), ["Recording Without Microphone"])
    }

    func testARecordingThatWantsNoMicrophoneHasNothingToReport() async throws {
        let controller = makeController(noMic: true)

        let start = controller.beginManualRecording(.app(pid: getpid(), appName: "Chrome", title: "Standup"))
        let result = try await XCTUnwrap(start).value

        XCTAssertEqual(result, .started)
        XCTAssertEqual(titles, ["Manual Recording"])
    }

    func testAKnownRefusalDoesNotStopARecordingThatWantsNoMicrophone() async throws {
        let controller = makeController(noMic: true)
        permissions.handle(HealthCheckResult(screenRecording: .healthy, microphone: .denied))
        let start = controller.beginManualRecording(.app(pid: getpid(), appName: "Chrome", title: "Standup"))
        let result = try await XCTUnwrap(start).value
        XCTAssertEqual(result, .started)
        XCTAssertEqual(recorder.capturedSource, .appOnly(pid: getpid()))
    }

    func testAGrantedMicrophoneIsRecorded() async throws {
        let controller = makeController(granted: true)

        let start = controller.beginManualRecording(.app(pid: getpid(), appName: "Chrome", title: "Standup"))
        _ = try await XCTUnwrap(start).value

        XCTAssertEqual(recorder.capturedSource, .appAndMic(pid: getpid()))
        XCTAssertEqual(titles, ["Manual Recording"])
    }

    func testAWatchStartSaysThatTheMicrophoneIsMissing() async {
        let controller = makeController()
        controller.toggleWatching(userInitiated: false)
        await waitFor(controller.watchLoop != nil)
        XCTAssertNotNil(controller.watchLoop, "watching starts all the same")
        XCTAssertEqual(titles, ["Microphone Off"])
    }

    func testAWatchStartThatWantsNoMicrophoneHasNothingToReport() async {
        let controller = makeController(noMic: true)
        controller.toggleWatching(userInitiated: false)
        await waitFor(controller.watchLoop != nil)
        XCTAssertNotNil(controller.watchLoop)
        XCTAssertEqual(titles, [])
    }

    /// Nobody was told at that start, so whoever finds the refusal next says it.
    func testARefusalWithoutAMicrophoneToRecordIsStillReportedLater() async {
        let controller = makeController(noMic: true)
        controller.toggleWatching(userInitiated: false)
        await waitFor(controller.watchLoop != nil)
        XCTAssertEqual(permissions.health, .allHealthy)

        permissions.handle(HealthCheckResult(screenRecording: .healthy, microphone: .denied))
        XCTAssertEqual(titles, ["Permission Problem"])
    }

    func testAWatchStartAfterNoMicrophoneWasTurnedOffSaysThatItIsMissing() async {
        let controller = makeController(noMic: true)
        controller.toggleWatching(userInitiated: false)
        await waitFor(controller.watchLoop != nil)
        controller.toggleWatching(userInitiated: false)
        XCTAssertEqual(titles, [])

        controller.settings.noMic = false
        controller.toggleWatching(userInitiated: false)
        await waitFor(controller.watchLoop != nil)
        XCTAssertEqual(titles, ["Microphone Off"])
        XCTAssertEqual(permissions.health?.microphone, .denied)
    }

    /// The health check has told the user already, and does so at each launch.
    func testARefusalTheHealthCheckKnowsIsNotReportedAgain() async {
        let controller = makeWatchingController(
            logDir: tmpDir, notifier: notifier, ensureMicAccess: { false },
            permissionHealth: HealthCheckResult(screenRecording: .healthy, microphone: .denied),
        )
        addTeardownBlock { await controller.watchLoop?.stop() }
        let before = titles
        controller.toggleWatching(userInitiated: false)
        await waitFor(controller.watchLoop != nil)
        XCTAssertEqual(titles, before)
    }
}
