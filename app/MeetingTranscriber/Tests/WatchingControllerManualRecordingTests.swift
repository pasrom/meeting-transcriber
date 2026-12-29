@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// Manual-recording ownership rules for `WatchingController`, in their own file
/// because `WatchingControllerTests` sits at the 600-line cap.
@MainActor
final class WatchingControllerManualRecordingTests: XCTestCase {
    // swiftlint:disable:next implicitly_unwrapped_optional
    private var tmpDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = try makeTempDirectory(prefix: "WatchingControllerManualRecordingTests")
    }

    override func tearDown() async throws {
        if let tmpDir { try? FileManager.default.removeItem(at: tmpDir) }
        try await super.tearDown()
    }

    /// The "No microphone (app audio only)" setting has to be enforced here,
    /// not only by the menu item's `.disabled`. A disabled control is an
    /// explanation, never an enforcement: the automation API reaches this same
    /// method, and without the guard it would record the one thing that setting
    /// exists to keep off tape.
    func testMicrophoneRecordingIsRefusedWhenTheUserTurnedTheMicrophoneOff() async {
        let controller = makeWatchingController(logDir: tmpDir, noMic: true)

        controller.startMicrophoneRecording()

        // A start that was not refused builds its loop within a few main-actor
        // hops; nothing to await here, so give it those hops before asserting.
        for _ in 0 ..< 20 {
            await Task.yield()
        }

        XCTAssertNil(controller.watchLoop, "no recording may begin while the microphone is switched off")
        XCTAssertFalse(controller.isManualRecording)
    }

    /// The same setting picked while the first-time permission dialog is open: access is
    /// granted, but the check before the dialog no longer describes what the user wants.
    func testPickingNoMicrophoneWhileAskingRefusesTheMicrophoneRecording() async throws {
        let notifier = RecordingNotifier()
        let recorder = makeMockRecorder()
        var settings: AppSettings?
        let controller = makeWatchingController(
            logDir: tmpDir, notifier: notifier,
            ensureMicAccess: {
                settings?.noMic = true
                return true
            },
            makeRecorder: { recorder },
        )
        settings = controller.settings
        addTeardownBlock { await controller.stopManualRecording() }

        let start = try XCTUnwrap(controller.beginManualRecording(.microphone))
        let outcome = await start.value

        XCTAssertEqual(outcome, .permissionRefused, "a setting to change, not a failure to retry")
        XCTAssertFalse(recorder.startCalled, "the microphone must not open")
        XCTAssertNil(controller.watchLoop)
        XCTAssertEqual(notifier.calls.map(\.title), ["Microphone Recording Refused"])
    }

    /// Without Screen Recording the app is recorded beside the microphone, and
    /// refused where it would be the only track, whether the user turned the
    /// microphone off or macOS refuses it.
    func testAnAppIsRecordedWithoutScreenRecordingOnlyBesideTheMicrophone() async throws {
        for (noMic, micIsGranted, expected) in [
            (false, true, ManualRecordingStartResult.started),
            (true, true, .permissionRefused),
            (false, false, .permissionRefused),
        ] {
            let notifier = RecordingNotifier()
            let recorder = makeMockRecorder()
            let makeRecorder: @MainActor () -> any RecordingProvider = { recorder }
            let controller = makeWatchingController(
                logDir: tmpDir, notifier: notifier, ensureMicAccess: { micIsGranted }, noMic: noMic,
                permissionHealth: HealthCheckResult(screenRecording: .denied, microphone: .healthy),
                makeRecorder: makeRecorder,
            )
            addTeardownBlock { await controller.stopManualRecording() }

            let start = try XCTUnwrap(controller.beginManualRecording(
                .app(pid: getpid(), appName: "Chrome", title: "Standup"),
            ))
            let outcome = await start.value

            XCTAssertEqual(outcome, expected, "noMic \(noMic), microphone allowed \(micIsGranted)")
            XCTAssertEqual(recorder.startCalled, expected == .started)
            let refused = notifier.calls.contains { call in
                call.title == "Recording Not Started" && call.body.contains(SystemSettingsPaths.screenRecording)
            }
            XCTAssertEqual(refused, expected != .started, "\(notifier.calls)")
        }
    }

    /// Control for the refusal above: No microphone only takes the microphone out of an app
    /// recording, which goes on with the app alone.
    func testPickingNoMicrophoneWhileAskingRecordsTheAppAlone() async throws {
        var settings: AppSettings?
        // swiftlint:disable:next trailing_closure
        let controller = makeWatchingController(logDir: tmpDir, ensureMicAccess: {
            settings?.noMic = true
            return true
        })
        settings = controller.settings
        addTeardownBlock { await controller.stopManualRecording() }

        let start = try XCTUnwrap(controller.beginManualRecording(
            .app(pid: getpid(), appName: "Chrome", title: "Standup"),
        ))
        let outcome = await start.value

        XCTAssertEqual(outcome, .started)
        XCTAssertEqual(controller.watchLoop?.activeRecordingSource, .appOnly(pid: getpid()))
    }

    func testMicrophoneRecordingStartsWhenTheMicrophoneIsAllowed() async {
        // Control for the refusal above: without it a method that never starts
        // anything would pass just as well.
        // Seeded explicitly rather than through the factory's default: this
        // test asserts a start *succeeds*, which an unseeded loop's live TCC
        // probe would make depend on the runner.
        let controller = makeWatchingController(
            logDir: tmpDir, noMic: false, permissionHealth: .allHealthy,
        )
        addTeardownBlock { await controller.stopManualRecording() }

        controller.startMicrophoneRecording()
        for _ in 0 ..< 20 {
            await Task.yield()
        }

        XCTAssertTrue(controller.isManualRecording)
    }

    /// A check of its own would open the microphone a second time and hold the
    /// recording up for another full check, which costs its first words.
    func testAStartWhileTheLaunchCheckIsOutTakesThatChecksResult() async throws {
        let gate = MainActorGate()
        var probes = 0
        let permissions = PermissionsController(notifier: RecordingNotifier()) { _ in
            probes += 1
            await gate.wait()
            return HealthCheckResult(screenRecording: .healthy, microphone: .broken)
        }
        let controller = makeWatchingController(
            logDir: tmpDir,
            ensureMicAccess: { gate.open(); return true },
            permissionHealth: nil,
            permissions: permissions,
        )
        let launchCheck = Task { await permissions.check() }
        await waitFor(gate.hasWaiter, timeout: regressionCeiling)

        let start = try XCTUnwrap(controller.beginManualRecording(.microphone))
        let outcome = await start.value
        await launchCheck.value

        XCTAssertEqual(outcome, .permissionRefused, "the check's verdict decides")
        XCTAssertEqual(probes, 1)
    }

    /// The first check runs at the start, on the factory's stand-in and not
    /// on the machine: `LiveMicrophoneGuard` fails this test otherwise.
    func testAStartBeforeAnyCheckRunsOneThatDoesNotAskTheMachine() async throws {
        let controller = makeWatchingController(logDir: tmpDir, permissionHealth: nil)
        addTeardownBlock { await controller.stopManualRecording() }

        let outcome = try await XCTUnwrap(controller.beginManualRecording(.microphone)).value

        XCTAssertEqual(outcome, .started)
    }

    // MARK: - What the user is told

    /// A start reports itself. These two live here rather than at the
    /// `AppState` level, where they used to accept either outcome because the
    /// production recorder decided it by whether the machine had a usable input
    /// device: this is the level that owns the recorder seam, so each outcome
    /// can be asked for and asserted on its own.
    func testAStartedRecordingIsReportedToTheUser() async {
        let notifier = RecordingNotifier()
        let controller = makeWatchingController(
            logDir: tmpDir, notifier: notifier, permissionHealth: .allHealthy,
        )
        addTeardownBlock { await controller.stopManualRecording() }

        // This process's own pid, so the recorded app is alive for as long as
        // the test runs. The loop's monitor stops a manual recording on its
        // first poll once the pid is gone, and a made-up pid is gone on most
        // machines, so with one the assertion on `isManualRecording` below
        // held only while that poll had not run yet.
        controller.startManualRecording(pid: getpid(), appName: "Chrome", title: "Standup")
        // Wait for the report, not for `isManualRecording`: the loop sets that
        // inside the start, one statement before the notification, so waiting
        // on it can win the race and read an empty list.
        await waitFor(!notifier.calls.isEmpty, timeout: .seconds(2))

        XCTAssertEqual(notifier.calls.first?.title, "Manual Recording")
        XCTAssertTrue(controller.isManualRecording)
    }

    /// The other outcome, and the one that matters more: capture that cannot
    /// open has to be reported. A silent failure is indistinguishable from a
    /// recording in progress, so the user finds out when the protocol never
    /// arrives.
    func testACaptureThatCannotOpenIsReportedToTheUser() async {
        let notifier = RecordingNotifier()
        let controller = makeWatchingController(
            // Explicit label and all arguments on one line: `make` takes several
            // function-type parameters, so binding by position is the trap the
            // RPC integration tests warn about — and splitting the last argument
            // onto its own line is what lets the formatter turn it back into the
            // trailing closure this comment exists to prevent.
            // swiftlint:disable:next trailing_closure
            logDir: tmpDir, notifier: notifier, permissionHealth: .allHealthy, makeRecorder: { ThrowingRecorder() },
        )
        addTeardownBlock { await controller.stopManualRecording() }

        controller.startManualRecording(pid: 1234, appName: "Chrome", title: "Standup")
        await waitFor(!notifier.calls.isEmpty, timeout: .seconds(2))

        XCTAssertEqual(notifier.calls.first?.title, "Recording Not Started")
        XCTAssertFalse(controller.isManualRecording, "a start that failed is not a recording")
    }

    /// The folder the user chose can stop resolving between sessions: an
    /// unplugged drive, an unmounted share, a deleted folder. The recording
    /// must still be kept, and the user must be told it went elsewhere. Before
    /// this it landed in the default folder with no notification and no log.
    ///
    /// Record-only is the seam here because it decides the destination per
    /// write, on the production closure `WatchingController` hands the loop.
    /// The pipeline seam decides it the same way, in the queue's initialiser.
    func testARecordingWhoseFolderIsGoneIsKeptInTheDefaultFolderAndTheUserIsTold() async throws {
        let notifier = RecordingNotifier()
        let recorder = makeMockRecorder()
        // A real file, so the record-only move succeeds and the test can say
        // where the recording ended up, not only that a notification fired.
        let mix = tmpDir.appendingPathComponent("20260908_090000_mix.wav")
        try Data().write(to: mix)
        recorder.mixPath = mix
        let controller = makeWatchingController(
            // swiftlint:disable:next trailing_closure
            logDir: tmpDir, notifier: notifier, permissionHealth: .allHealthy, makeRecorder: { recorder },
        )
        let chosen = try makeTempDirectory(prefix: "ChosenOutputDir")
        controller.settings.recordOnly = true
        controller.settings.setCustomOutputDir(chosen)
        try FileManager.default.removeItem(at: chosen)

        // The start's own task, not `isManualRecording`: that flag is true from
        // the moment the task is registered, before any loop exists to stop.
        let start = try XCTUnwrap(controller.beginManualRecording(.microphone))
        let started = await start.value
        XCTAssertEqual(started, .started, "precondition")
        await controller.stopManualRecording()

        let titles = notifier.calls.map(\.title)
        XCTAssertTrue(titles.contains(OutputDirectoryResolver.unavailableTitle), "user was told: \(titles)")
        XCTAssertFalse(titles.contains("Record-only output failed"), "the recording was kept: \(titles)")
        // The factory points the default folder at `<logDir>/output`, standing in
        // for `~/Downloads/MeetingTranscriber`.
        let recordings = tmpDir.appendingPathComponent("output/recordings")
        let written = try FileManager.default.contentsOfDirectory(atPath: recordings.path)
        XCTAssertTrue(written.contains("20260908_090000_mix.wav"), "\(written)")
        XCTAssertTrue(written.contains { $0.hasSuffix(RecordingSidecar.filenameSuffix) }, "\(written)")
    }

    /// A manual start takes over from meeting watching. The auto loop has to be
    /// stopped, not merely dropped: the controller's reference is what stops
    /// it, so overwriting it would leave a detector polling forever with no
    /// owner.
    func testAManualStartStopsTheAutoWatchLoopItTakesOverFrom() async {
        let controller = makeWatchingController(logDir: tmpDir, permissionHealth: .allHealthy)
        let (existingLoop, _) = makeTestWatchLoop()
        existingLoop.start()
        controller.watchLoop = existingLoop
        addTeardownBlock { await controller.stopManualRecording() }
        XCTAssertTrue(existingLoop.isActive, "precondition")

        controller.startManualRecording(pid: 1234, appName: "Chrome", title: "Standup")
        await waitFor(!existingLoop.isActive, timeout: .seconds(2))

        XCTAssertFalse(existingLoop.isActive, "the loop being taken over from must be stopped")
    }

    /// The app picker's start, failing for a reason other than a permission:
    /// the recorder does not open. Watching was on, so it is on again.
    func testAFailedAppPickerStartPutsWatchingBack() async {
        let notifier = RecordingNotifier()
        let controller = makeWatchingController(
            // swiftlint:disable:next trailing_closure
            logDir: tmpDir, notifier: notifier, makeRecorder: { ThrowingRecorder() },
        )
        addTeardownBlock { await controller.watchLoop?.stop() }
        await controller.startWatching()
        XCTAssertTrue(controller.isWatching, "precondition")

        controller.startManualRecording(pid: getpid(), appName: "Chrome", title: "Standup")
        XCTAssertTrue(controller.isManualRecording, "precondition: the start is under way")
        await waitFor(!controller.isManualRecording && controller.isWatching)

        XCTAssertTrue(controller.isWatching)
        XCTAssertEqual(notifier.calls.map(\.title), ["Recording Not Started"])
    }

    /// The app-picker half of the #624 ownership rule, which the two guards in
    /// `beginManualRecording` do not cover: an auto-detected meeting sets no
    /// `manualRecordingInfo`, so `isManualRecording` reads false and a picker
    /// start sails past both of them into the takeover that stops the loop.
    ///
    /// Reachable in practice because the picker window outlives the state it was
    /// opened in: open it while idle, a meeting starts, press Start. The refusal
    /// that prevents it lives where the takeover happens, so this pins the
    /// behaviour for the picker path the way the record endpoint pins it for its
    /// own. Losing it means a live meeting is truncated into a job and the user
    /// is told nothing.
    func testAnAppPickerStartIsRefusedWhileAnAutoDetectedMeetingIsRecording() async {
        let notifier = RecordingNotifier()
        let controller = makeWatchingController(
            logDir: tmpDir, notifier: notifier, permissionHealth: .allHealthy,
        )
        let (loop, _) = makeTestWatchLoop(detector: FixedMeetingDetector())
        controller.watchLoop = loop
        loop.start()
        addTeardownBlock { await loop.stop() }
        await waitFor(loop.state == .recording, timeout: .seconds(2))
        // The wait is the precondition, so assert it: if it ever expires the
        // loop is merely `.watching`, the start is then correctly NOT refused,
        // and the assertions below would report a timeout as a production
        // regression. `isManualRecording` is deliberately not the check here —
        // an auto meeting never sets `manualRecordingInfo`, so it reads false in
        // every state and could not fail.
        XCTAssertEqual(loop.state, .recording, "precondition: the meeting must be recording by now")

        controller.startManualRecording(pid: 1234, appName: "Safari", title: "Second")
        await waitFor(!controller.isManualRecording, timeout: .seconds(2))

        XCTAssertIdentical(controller.watchLoop, loop, "the meeting's loop must still be the owner")
        XCTAssertEqual(loop.state, .recording, "the meeting must still be recording")
        XCTAssertTrue(
            notifier.calls.contains { $0.title == "Recording Refused" },
            "a refusal the user cannot see is the failure this guard exists to avoid; got \(notifier.calls)",
        )
    }

    /// The refusal's *result*, which the picker path above cannot observe: it
    /// goes through `startManualRecording`, which discards the task.
    ///
    /// `.blockedByActiveRecording` is produced in one place and consumed in one,
    /// where `/v1/record` maps it to the documented 409. Nothing pinned that
    /// mapping's input: changing the returned case to `.failed` left all tests
    /// green while the endpoint answered 503 in exactly the race this guard
    /// covers, telling a client to retry a conflict the docs say to stop on.
    func testATakeoverRefusalReportsItselfAsBlockedRatherThanFailed() async {
        let controller = makeWatchingController(logDir: tmpDir, permissionHealth: .allHealthy)
        let (loop, _) = makeTestWatchLoop(detector: FixedMeetingDetector())
        controller.watchLoop = loop
        loop.start()
        addTeardownBlock { await loop.stop() }
        await waitFor(loop.state == .recording, timeout: .seconds(2))
        XCTAssertEqual(loop.state, .recording, "precondition: the meeting must be recording by now")

        let start = controller.beginManualRecording(.app(pid: 1234, appName: "Safari", title: "Second"))

        let outcome = await start?.value
        XCTAssertEqual(outcome, .blockedByActiveRecording, "a live recording is a conflict, not a failure")
    }

    /// Issue #624: a second manual start while one is already recording used to
    /// overwrite `watchLoop` without stopping the live loop, so its audio was
    /// never enqueued while its recorder kept capturing, retained by its own
    /// monitor task and unreachable. The refusal is what prevents the loss; the
    /// picker is only what explains it.
    func testSecondManualStartIsRefusedWhileOneIsRecording() async throws {
        let micGate = AsyncGate()
        // swiftlint:disable:next trailing_closure
        let controller = makeWatchingController(logDir: tmpDir, ensureMicAccess: {
            await micGate.wait()
            return true
        })
        let (loop, _) = makeTestWatchLoop()
        controller.watchLoop = loop
        // Own pid, as above: a loop recording a pid that is gone stops itself
        // on the monitor's first poll, and the refusal below keys on the loop
        // still recording.
        try await loop.startManualRecording(pid: getpid(), appName: "Chrome", title: "Meeting")
        addTeardownBlock {
            await micGate.open()
            await loop.stop()
        }

        controller.startManualRecording(pid: 1234, appName: "Safari", title: "Second")

        // Proving a negative needs a window: a start that was *not* refused
        // reaches the injected mic gate within a few main-actor hops and parks
        // there.
        await allowTime(.milliseconds(300)) { await micGate.hasWaiter }
        let reachedTheMicGate = await micGate.hasWaiter

        XCTAssertFalse(reachedTheMicGate, "a second manual start must not run while one is recording")
        XCTAssertIdentical(controller.watchLoop, loop, "the live recording's loop must still be the owner")

        // Control case, in the same test and on the same machine: without it,
        // "never reached the gate" is also what a merely slow main actor looks
        // like, and the assertion above would hold against a broken guard. The
        // loop stops itself the way `monitorManualRecording` does when the pid
        // exits, which clears `manualRecordingInfo` but leaves the controller's
        // reference in place, so this also pins that the refusal keys on
        // `isManualRecording` and not on `watchLoop != nil`.
        await loop.stopManualRecording()
        XCTAssertFalse(loop.isManualRecording, "precondition for the control case")

        controller.startManualRecording(pid: 1234, appName: "Safari", title: "Third")
        await waitFor { await micGate.hasWaiter }

        let allowedAfterTheRecordingEnded = await micGate.hasWaiter
        XCTAssertTrue(
            allowedAfterTheRecordingEnded,
            "a start must be allowed once the recording ended, even though the controller still holds that loop",
        )
    }
}
