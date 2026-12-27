@testable import Audio
import AudioTapLib
@testable import MeetingTranscriber
@testable import Pipeline
import XCTest

/// The in-progress marker's whole life: written before capture opens, dropped
/// again when the start never opened, and dropped only once a durable mix
/// exists. Crash recovery reads that marker as "this process died mid-
/// recording", so every one of these transitions decides whether a real
/// recording is rescued, lost, or resurrected as a duplicate.
///
/// Reachable at all because the recorder takes its staging directory and its
/// capture session as arguments. Without both, driving `start()` would open the
/// real hardware and write into the production staging directory that crash
/// recovery and the orphan scan walk.
@MainActor
final class DualSourceRecorderLifecycleTests: XCTestCase {
    // MARK: - Helpers

    private func makeRecorder(dir: URL) -> (DualSourceRecorder, FakeCaptureSession) {
        let session = FakeCaptureSession()
        let recorder = DualSourceRecorder(recordingsDir: dir) { configuration in
            session.lastConfiguration = configuration
            return session
        }
        return (recorder, session)
    }

    /// Stems of the markers in `dir`, read through the same suffix rule the
    /// janitor and crash recovery use rather than a second copy of it.
    private func markerStems(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .compactMap { RecordingFileSuffix.stripInProgress(from: $0) }
    }

    /// Start a microphone-only recording and hand back the mic track's URL, so
    /// the test can stage what the session will report at `stop()`.
    private func startMicOnly(
        recorder: DualSourceRecorder,
        session: FakeCaptureSession,
    ) throws -> URL {
        try recorder.start(source: .micOnly)
        return try XCTUnwrap(session.lastConfiguration?.micOutputURL)
    }

    // MARK: - start

    func testStartMarksTheRecordingUnderTheSameStemAsItsTracks() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_start")
        let (recorder, session) = makeRecorder(dir: dir)

        let micURL = try startMicOnly(recorder: recorder, session: session)

        XCTAssertTrue(recorder.isRecording)
        let track = try XCTUnwrap(RecordingFileSuffix.stripSuffix(from: micURL.lastPathComponent))
        XCTAssertEqual(
            try markerStems(in: dir), [track.stem],
            "recovery pairs marker and tracks by stem, so a marker under any other name rescues nothing",
        )
    }

    /// The microphone-only shape (issue #633): no process tap is opened at all,
    /// which is not the same as a tap that captured nothing — the session
    /// treats a mic failure as terminal only when the mic is the whole
    /// recording.
    func testAMicrophoneOnlyRecordingOpensNoProcessTap() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_mic_only")
        let (recorder, session) = makeRecorder(dir: dir)

        try recorder.start(source: .micOnly)

        let configuration = try XCTUnwrap(session.lastConfiguration)
        XCTAssertNil(configuration.appOutputURL, "a tap would capture a meeting that is happening in the room")
        XCTAssertNotNil(configuration.micOutputURL)
        XCTAssertTrue(configuration.pids.isEmpty)
    }

    /// The mirror image: "No microphone" opens the tap and no mic track.
    func testAnAppOnlyRecordingOpensNoMicrophone() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_app_only")
        let (recorder, session) = makeRecorder(dir: dir)

        // A PID no process holds: the tap-PID resolution then has no bundle to
        // enumerate and falls back to the root alone, with nothing to depend on
        // in whatever else is running on the machine.
        try recorder.start(source: .appOnly(pid: 999_999))

        let configuration = try XCTUnwrap(session.lastConfiguration)
        XCTAssertNotNil(configuration.appOutputURL)
        XCTAssertNil(configuration.micOutputURL)
        XCTAssertEqual(configuration.pids, [999_999])
    }

    /// The helpers the tap left out reach the capture, which reads them in
    /// its silent-track probes without tapping them (issue #1096).
    func testTheLeftOutHelpersReachTheCaptureUntapped() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_left_out_helpers")
        let session = FakeCaptureSession()
        let leftOut = [
            DroppedHelper(pid: 300, name: "Helper", role: "gpu-process"),
            DroppedHelper(pid: 400, name: "Helper", role: "renderer"),
        ]
        let recorder = DualSourceRecorder(
            recordingsDir: dir,
            makeCaptureSession: { configuration in
                session.lastConfiguration = configuration
                return session
            },
            selectTapPIDs: { .init(kept: [$0, 200], dropped: leftOut) },
        )

        try recorder.start(source: .appOnly(pid: 42))

        let configuration = try XCTUnwrap(session.lastConfiguration)
        XCTAssertEqual(configuration.pids, [42, 200])
        XCTAssertEqual(configuration.droppedHelpers, leftOut)
    }

    /// The process that carries the app's calls reaches the capture as a
    /// bundle ID, for it to look up at each tap it builds (issue #1148).
    func testTheCallAudioProcessReachesTheCapture() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_call_audio")
        let session = FakeCaptureSession()
        let recorder = DualSourceRecorder(
            recordingsDir: dir,
            makeCaptureSession: { configuration in
                session.lastConfiguration = configuration
                return session
            },
            selectTapPIDs: { .init(kept: [$0], callAudioBundleIDs: ["com.example.daemon"]) },
        )

        try recorder.start(source: .appOnly(pid: 42))

        XCTAssertEqual(session.lastConfiguration?.callAudioBundleIDs, ["com.example.daemon"])
    }

    /// The warning tells the user which app to record instead (issue #1148),
    /// so a process that belongs to no app gives none, except the daemon whose
    /// apps are known.
    func testTheRecorderNamesTheOtherAppInACall() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_missed_call")
        let (recorder, session) = makeRecorder(dir: dir)
        let nameless = UntappedCall(appName: nil, bundleID: "com.example.daemon")
        session.appUntappedCalls = [nameless, UntappedCall(appName: "Caller", bundleID: nil)]
        XCTAssertNil(recorder.otherAppInCall, "no session yet")

        try recorder.start(source: .micOnly)

        XCTAssertEqual(recorder.otherAppInCall, "Caller")
        session.appUntappedCalls = [UntappedCall(appName: nil, bundleID: "com.apple.avconferenced")]
        XCTAssertEqual(recorder.otherAppInCall, "Phone or FaceTime")
        session.appUntappedCalls = [nameless, UntappedCall(appName: nil, bundleID: nil)]
        XCTAssertNil(recorder.otherAppInCall)
    }

    /// A start that threw before capture opened is not an interrupted
    /// recording, and nothing else would ever clear its marker: `stop()` is
    /// unreachable with `isRecording` still false, and the janitor keys on
    /// tracks this start never created.
    func testAStartThatNeverOpenedLeavesNoMarkerBehind() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_start_failed")
        let (recorder, session) = makeRecorder(dir: dir)
        session.startError = RecorderError.noAudioData

        XCTAssertThrowsError(try recorder.start(source: .micOnly))

        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(try markerStems(in: dir), [], "a start that never opened is not a crash")
    }

    // MARK: - stop

    func testStopDropsTheMarkerOnceTheMixExists() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_stop")
        let (recorder, session) = makeRecorder(dir: dir)
        let micURL = try startMicOnly(recorder: recorder, session: session)
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.2, count: 16000), sampleRate: 16000, url: micURL)
        session.micTrack = micURL

        let recording = try recorder.stop()

        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.mixPath.path))
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(
            try markerStems(in: dir), [],
            "a marker left beside a finished recording turns into a false crash on the next launch",
        )
    }

    /// A microphone that gave up in the last moments before the stop is still
    /// reported once the session is gone: `/state` reads it after the stop,
    /// when the level poll has long stopped asking. The next start clears it,
    /// even one that never opens a session.
    func testAMicrophoneGiveUpOutlivesTheStopUntilTheNextStart() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_give_up")
        let (recorder, session) = makeRecorder(dir: dir)
        let micURL = try startMicOnly(recorder: recorder, session: session)
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.2, count: 16000), sampleRate: 16000, url: micURL)
        session.micTrack = micURL
        session.micCaptureGaveUp = true

        _ = try recorder.stop()

        XCTAssertTrue(recorder.micCaptureGaveUp, "the stopped session's give-up, not the no-session default")

        session.startError = RecorderError.noAudioData
        XCTAssertThrowsError(try recorder.start(source: .micOnly))
        XCTAssertFalse(recorder.micCaptureGaveUp, "a new start belongs to a new recording")
    }

    /// The capture event log is read after the stop, when the session is
    /// gone, and belongs to one recording: the next start clears it, even one
    /// that never opens a session.
    func testTheCaptureEventsOutliveTheStopUntilTheNextStart() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_events")
        let (recorder, session) = makeRecorder(dir: dir)
        let micURL = try startMicOnly(recorder: recorder, session: session)
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.2, count: 16000), sampleRate: 16000, url: micURL)
        session.micTrack = micURL
        let events = CaptureEventLogSnapshot(
            events: [CaptureEvent(channel: .mic, detail: .giveUp, wallSeconds: 3, trackSeconds: 2)], dropped: 0,
        )
        session.captureEvents = events

        _ = try recorder.stop()

        XCTAssertEqual(recorder.captureEvents, events, "the stopped session's log, not the no-session default")

        session.startError = RecorderError.noAudioData
        XCTAssertThrowsError(try recorder.start(source: .micOnly))
        XCTAssertEqual(recorder.captureEvents, .empty, "a new start belongs to a new recording")
    }

    /// The quit's stop moves the file work off the main actor and must still
    /// finish a recording exactly as `stop()` does: a mix on disk, the
    /// recorder idle, the marker gone.
    func testStopOffMainFinishesTheRecordingLikeStop() async throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_stop_off_main")
        let (recorder, session) = makeRecorder(dir: dir)
        let micURL = try startMicOnly(recorder: recorder, session: session)
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.2, count: 16000), sampleRate: 16000, url: micURL)
        session.micTrack = micURL

        let recording = try await recorder.stopOffMain()

        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.mixPath.path))
        XCTAssertEqual(recording.micPath, micURL)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(try markerStems(in: dir), [])
    }

    /// The stop date is the moment the capture was told to stop. Taken any
    /// later it would count reading back and mixing the tracks as recorded time.
    /// Both stops: one is the protocol's plain one, the other is what every
    /// recording of the app goes through.
    func testTheStopDateIsTakenBeforeTheTracksAreMixed() async throws {
        for offMain in [false, true] {
            let dir = try makeTempDirectory(prefix: "lifecycle_stop_date")
            let (recorder, session) = makeRecorder(dir: dir)
            let micURL = try startMicOnly(recorder: recorder, session: session)
            try AudioMixer.saveWAV(samples: [Float](repeating: 0.2, count: 16000), sampleRate: 16000, url: micURL)
            session.micTrack = micURL

            let beforeStop = Date()
            let recording = offMain ? try await recorder.stopOffMain() : try recorder.stop()

            let captureStopped = try XCTUnwrap(session.stopCalledAt)
            XCTAssertGreaterThanOrEqual(recording.recordingStopDate, beforeStop, "offMain: \(offMain)")
            XCTAssertLessThanOrEqual(recording.recordingStopDate, captureStopped, "offMain: \(offMain)")
        }
    }

    /// `stopOffMain` is only worth having if the file work really leaves the
    /// main thread: the protocol's default is the synchronous `stop()`, so a
    /// recorder without its own version would pass every other test. Measured
    /// by a main-actor ticker: while the stop runs, the ticker keeps ticking
    /// only if the main thread is free.
    func testStopOffMainLeavesTheMainThreadFreeWhileItMixes() async throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_stop_off_main_free")
        let (recorder, session) = makeRecorder(dir: dir)
        let micURL = try startMicOnly(recorder: recorder, session: session)
        // Both tracks, so the stop really mixes, and long enough that it takes
        // a measurable time in a debug build.
        let samples = [Float](repeating: 0.2, count: 16000 * 120)
        try AudioMixer.saveWAV(samples: samples, sampleRate: 16000, url: micURL)
        session.micTrack = micURL
        let appTemp = dir.appendingPathComponent("app_temp" + RecordingFileSuffix.appRaw)
        try writeRawFloat32(samples, to: appTemp)
        session.appTrack = appTemp

        let ticks = MainThreadTicker()
        let ticker = Task { await ticks.run() }
        await Task.yield()
        let start = ContinuousClock.now
        _ = try await recorder.stopOffMain()
        let elapsed = ContinuousClock.now - start
        ticks.ticking = false
        await ticker.value
        let longestGap = ticks.longestGap

        XCTAssertGreaterThan(elapsed, .milliseconds(100), "test premise: the stop was too fast to tell")
        XCTAssertLessThan(
            longestGap, elapsed / 2,
            "the main thread was held for \(longestGap) of a \(elapsed) stop",
        )
    }

    /// A stop whose mix write fails has finished nothing. Keeping the marker is
    /// what lets the next launch re-mix from the surviving tracks — the same
    /// second chance the app-audio path has always had from its raw temp.
    func testAStopWhoseMixFailsKeepsTheMarkerForTheNextLaunch() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_stop_failed")
        let (recorder, session) = makeRecorder(dir: dir)
        let micURL = try startMicOnly(recorder: recorder, session: session)
        // Past the size guard, but not decodable audio: the mix fails after the
        // tracks have been read and before anything durable is written.
        try Data(repeating: 0xFF, count: 128).write(to: micURL)
        session.micTrack = micURL

        XCTAssertThrowsError(try recorder.stop())

        XCTAssertEqual(
            try markerStems(in: dir).count, 1,
            "dropping the marker here would strand a mic-only recording for good",
        )
    }

    // MARK: - Channel reporting

    /// The levels, the give-up flags and the signal ages all come from the live
    /// session. A level cannot say a channel was abandoned: one that fell
    /// silent may come back, one that gave up will not.
    func testTheRecorderReportsTheLiveSessionsChannelState() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_levels")
        let (recorder, session) = makeRecorder(dir: dir)
        // Each channel gets a different value from its sibling, so a forwarder
        // wired to the wrong one — or hardcoded to the no-session default —
        // fails rather than coinciding with the right answer.
        session.appLevelDBFS = -12
        session.micLevelDBFS = -30
        session.appCaptureGaveUp = true
        session.micCaptureGaveUp = false
        // Differs from `micCaptureGaveUp` on purpose, so a forwarder reading
        // the give-up under this name fails.
        session.micCaptureStartTimedOut = true
        session.appCaptureStartFailure = .noAnswer
        session.appSilentTrackWatchdogGaveUp = true
        session.micDeliveryUnrecovered = true
        session.appWriteFailure = .diskFull
        session.micWriteFailure = .other
        session.appCarriesOnlyNoiseFloor = true
        session.appSignalAges = ChannelSignalAges(secondsSinceLastBuffer: 1, secondsSinceLastEnergy: 2)
        session.micSignalAges = ChannelSignalAges(secondsSinceLastBuffer: 3, secondsSinceLastEnergy: 4)

        // Between recordings there is no session to ask, and silence plus "has
        // not given up" is the only safe answer: a spurious give-up would tell
        // the user a capture died that never ran.
        XCTAssertEqual(recorder.appLevelDBFS, -120, accuracy: 0.001)
        XCTAssertEqual(recorder.micLevelDBFS, -120, accuracy: 0.001)
        XCTAssertFalse(recorder.appCaptureGaveUp)
        XCTAssertFalse(recorder.micCaptureGaveUp)
        XCTAssertNil(recorder.appCaptureStartFailure)
        XCTAssertFalse(recorder.micCaptureStartTimedOut)
        XCTAssertFalse(recorder.appSilentTrackWatchdogGaveUp)
        XCTAssertFalse(recorder.micDeliveryUnrecovered)
        XCTAssertNil(recorder.appWriteFailure)
        XCTAssertNil(recorder.micWriteFailure)
        XCTAssertFalse(recorder.appCarriesOnlyNoiseFloor)
        // Never opened, not "opened and long silent": the fault monitor reads
        // the two apart, so the no-session answer has to be the absent one.
        XCTAssertEqual(recorder.appSignalAges, .unknown)
        XCTAssertEqual(recorder.micSignalAges, .unknown)

        try recorder.start(source: .micOnly)

        XCTAssertEqual(recorder.appLevelDBFS, -12, accuracy: 0.001)
        XCTAssertEqual(recorder.micLevelDBFS, -30, accuracy: 0.001)
        XCTAssertTrue(recorder.appCaptureGaveUp)
        XCTAssertFalse(recorder.micCaptureGaveUp)
        XCTAssertTrue(recorder.micCaptureStartTimedOut)
        XCTAssertEqual(recorder.appCaptureStartFailure, .noAnswer)
        XCTAssertTrue(recorder.appSilentTrackWatchdogGaveUp)
        // The only true microphone flag besides the timeout, so a forwarder
        // reading another flag under this name fails.
        XCTAssertTrue(recorder.micDeliveryUnrecovered)
        XCTAssertEqual(recorder.appWriteFailure, .diskFull)
        XCTAssertEqual(recorder.micWriteFailure, .other)
        // Its own flag, not the give-up one read under another name.
        session.appCaptureGaveUp = false
        XCTAssertTrue(recorder.appSilentTrackWatchdogGaveUp)
        session.appCaptureGaveUp = true
        XCTAssertTrue(recorder.appCarriesOnlyNoiseFloor)
        // Its own flag too: every other app flag above is also true.
        session.appCarriesOnlyNoiseFloor = false
        XCTAssertFalse(recorder.appCarriesOnlyNoiseFloor)
        XCTAssertEqual(recorder.appSignalAges.secondsSinceLastBuffer, 1)
        XCTAssertEqual(recorder.appSignalAges.secondsSinceLastEnergy, 2)
        XCTAssertEqual(recorder.micSignalAges.secondsSinceLastBuffer, 3)
        XCTAssertEqual(recorder.micSignalAges.secondsSinceLastEnergy, 4)
    }

    /// Both raw-array flags (issue #1090) come from the live session too, each
    /// under its own name, and are false between recordings.
    func testTheRecorderReportsTheLiveSessionsRawArrayState() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_raw_array")
        let (recorder, session) = makeRecorder(dir: dir)
        session.micEnteredRawArrayState = true
        session.micOnRawArray = true
        session.micRawArrayBoosted = true
        XCTAssertFalse(recorder.micEnteredRawArrayState, "no session to ask")
        XCTAssertFalse(recorder.micOnRawArray, "no session to ask")
        XCTAssertFalse(recorder.micRawArrayBoosted, "no session to ask")

        try recorder.start(source: .micOnly)
        XCTAssertTrue(recorder.micEnteredRawArrayState)
        XCTAssertTrue(recorder.micOnRawArray)
        XCTAssertTrue(recorder.micRawArrayBoosted)
        // Apart, so a forwarder reading one under the other's name fails.
        session.micOnRawArray = false
        XCTAssertTrue(recorder.micEnteredRawArrayState)
        XCTAssertFalse(recorder.micOnRawArray)
        session.micEnteredRawArrayState = false
        session.micOnRawArray = true
        XCTAssertFalse(recorder.micEnteredRawArrayState)
        XCTAssertTrue(recorder.micOnRawArray)
        // The boosted flag apart from the latch, both ways.
        XCTAssertTrue(recorder.micRawArrayBoosted)
        session.micEnteredRawArrayState = true
        session.micRawArrayBoosted = false
        XCTAssertTrue(recorder.micEnteredRawArrayState)
        XCTAssertFalse(recorder.micRawArrayBoosted)
    }

    // MARK: - Silent-track watchdog option (issue #672)

    /// The option has to travel from the setting to the capture configuration
    /// a recording opens with. Two hops live in this module: the recorder
    /// factory reads the setting into the recorder, and the recorder writes it
    /// into `AudioCaptureConfiguration`. The hop from there into the tap is
    /// pinned in AudioTapLib. A dropped hop would leave the switch reading "on"
    /// while every recording ran without the watchdog.
    func testTheRecorderOpensWithoutTheWatchdogByDefault() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_watchdog_default")
        let (recorder, session) = makeRecorder(dir: dir)
        try recorder.start(source: .micOnly)
        XCTAssertEqual(session.lastConfiguration?.silentTrackWatchdog, false)
    }

    func testTheRecorderHandsTheWatchdogToTheCapture() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_watchdog_on")
        let (recorder, session) = makeRecorder(dir: dir)
        recorder.silentTrackWatchdogEnabled = true
        try recorder.start(source: .micOnly)
        XCTAssertEqual(session.lastConfiguration?.silentTrackWatchdog, true)
    }

    // MARK: - Mic mute

    private func logStems(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(RecordingFileSuffix.micMuteLog) }
    }

    func testStartMutedAppliesToAnAppRecordingAndIsSavedAtOnce() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_mute_app")
        let (recorder, session) = makeRecorder(dir: dir)
        recorder.micStartsMuted = true
        try recorder.start(source: .forApp(pid: getpid(), noMic: false))

        XCTAssertEqual(session.lastConfiguration?.micStartsMuted, true)
        XCTAssertTrue(recorder.isMicMuted)
        XCTAssertEqual(try logStems(in: dir).count, 1)
    }

    /// The watch loop's way in when it continues a muted call: the same
    /// pre-start mute as the setting, so not one buffer goes through unmuted.
    func testMuteFromStartAppliesBeforeTheSessionOpens() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_mute_from_start")
        let (recorder, session) = makeRecorder(dir: dir)
        recorder.muteMicFromStart()
        try recorder.start(source: .forApp(pid: getpid(), noMic: false))

        XCTAssertEqual(session.lastConfiguration?.micStartsMuted, true)
        XCTAssertTrue(recorder.isMicMuted)
        XCTAssertEqual(try logStems(in: dir).count, 1)
    }

    func testStartMutedDoesNotApplyToAMicrophoneOnlyRecording() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_mute_mic")
        let (recorder, session) = makeRecorder(dir: dir)
        recorder.micStartsMuted = true
        try recorder.start(source: .micOnly)

        XCTAssertEqual(session.lastConfiguration?.micStartsMuted, false)
        XCTAssertFalse(recorder.isMicMuted)
        XCTAssertTrue(recorder.canMuteMic, "it can still be muted by hand")
    }

    func testAMicThatFailedToOpenCannotBeMuted() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_mute_noopen")
        let (recorder, session) = makeRecorder(dir: dir)
        session.micOpen = false
        try recorder.start(source: .forApp(pid: getpid(), noMic: false))
        XCTAssertFalse(recorder.canMuteMic)

        recorder.setMicMuted(true)
        XCTAssertFalse(recorder.isMicMuted)
        XCTAssertTrue(try logStems(in: dir).isEmpty)
    }

    func testStopHandsOverTheIntervalsAndRemovesTheLog() throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_mute_stop")
        let (recorder, session) = makeRecorder(dir: dir)
        try recorder.start(source: .micOnly)
        recorder.setMicMuted(true)
        XCTAssertEqual(try logStems(in: dir).count, 1)

        let micURL = try XCTUnwrap(session.lastConfiguration?.micOutputURL)
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.1, count: 16000), sampleRate: 16000, url: micURL)
        session.micTrack = micURL
        session.micMuteIntervals = [MicMuteInterval(start: 0, end: 1)]
        let recording = try recorder.stop()

        XCTAssertEqual(recording.micMuteIntervals, [MicMuteInterval(start: 0, end: 1)])
        XCTAssertTrue(try logStems(in: dir).isEmpty)
        XCTAssertFalse(recorder.canMuteMic)
    }

    /// The setting reaches a recording that `WatchingController` starts, read
    /// when that recording starts rather than when watching was set up.
    func testTheSettingReachesARecordingTheControllerStarts() async throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_watchdog_controller")
        let (recorder, session) = makeRecorder(dir: dir.appendingPathComponent("staging", isDirectory: true))
        let controller = makeWatchingController(
            logDir: dir, permissionHealth: .allHealthy,
            // Labelled on purpose: as a trailing closure it would bind to the
            // first closure parameter, not to `makeRecorder`.
            // swiftlint:disable:next trailing_closure
            makeRecorder: { recorder },
        )
        controller.settings.silentTrackWatchdogEnabled = true

        // This process, so the target is alive for the length of the test.
        controller.startManualRecording(pid: getpid(), appName: "Chrome", title: "Standup")
        addTeardownBlock { await controller.stopManualRecording() }
        await waitFor(controller.watchLoop?.state == .recording, timeout: .seconds(2))

        XCTAssertEqual(session.lastConfiguration?.silentTrackWatchdog, true)
    }

    func testStartMutedSettingReachesARecordingTheControllerStarts() async throws {
        let dir = try makeTempDirectory(prefix: "lifecycle_mute_controller")
        let (recorder, session) = makeRecorder(dir: dir.appendingPathComponent("staging", isDirectory: true))
        let controller = makeWatchingController(
            logDir: dir, permissionHealth: .allHealthy,
            // swiftlint:disable:next trailing_closure
            makeRecorder: { recorder },
        )
        controller.settings.startRecordingsMicMuted = true

        controller.startManualRecording(pid: getpid(), appName: "Chrome", title: "Standup")
        addTeardownBlock { await controller.stopManualRecording() }
        await waitFor(controller.watchLoop?.state == .recording, timeout: .seconds(2))

        XCTAssertEqual(session.lastConfiguration?.micStartsMuted, true)
        XCTAssertTrue(recorder.isMicMuted)
    }
}

/// Ticks on the main actor and records the longest gap between two ticks,
/// which is how long the main thread was held.
@MainActor
private final class MainThreadTicker {
    var ticking = true
    private(set) var longestGap = Duration.zero

    func run() async {
        var last = ContinuousClock.now
        // Measured after each wake, before the stop flag is read, so the gap
        // the stop caused is counted even when it ends the loop.
        repeat {
            try? await Task.sleep(for: .milliseconds(5))
            let now = ContinuousClock.now
            longestGap = max(longestGap, now - last)
            last = now
        } while ticking
    }
}
