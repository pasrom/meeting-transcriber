@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
import XCTest

/// A Mac for the test recording: time moves only while the test waits, and what
/// the capture hears follows from it.
@MainActor
final class RecordingTestMac {
    var isMicAllowed = true
    var soundError: (any Error)?
    var startError: (any Error)?
    /// Called after every wait with the time since the last start.
    var hear: (FakeLiveCaptureSession, Duration) -> Void = { _, _ in }
    var isBusy = false
    /// Holds the test at its next wait, to look at what it shows meanwhile.
    var isFrozen = false

    private(set) var configurations: [AudioCaptureConfiguration] = []
    private(set) var sessions: [FakeLiveCaptureSession] = []
    private(set) var micRequests = 0
    private(set) var soundsStarted = 0
    private(set) var soundsStopped = 0
    private(set) var now = ContinuousClock.now
    private var listeningSince = ContinuousClock.now

    var hooks: RecordingTest.Hooks {
        .init(
            makeSession: { [self] configuration in
                configurations.append(configuration)
                let session = FakeLiveCaptureSession()
                session.startError = startError
                sessions.append(session)
                listeningSince = now
                return session
            },
            ensureMicAccess: { [self] in
                micRequests += 1
                return isMicAllowed
            },
            playSound: { [self] in
                if let soundError { throw soundError }
                soundsStarted += 1
                return PlayingTestSound(pid: 4711) { self.soundsStopped += 1 }
            },
            isBusy: { [self] in isBusy },
            now: { [self] in now },
            sleep: { [self] duration in
                await Task.yield()
                if isFrozen { try await Task.sleep(for: .seconds(600)) }
                try Task.checkCancellation()
                now += duration
                if let session = sessions.last { hear(session, listeningSince.duration(to: now)) }
            },
        )
    }

    static func hearMicrophone(_ session: FakeLiveCaptureSession, dBFS: Double = -30) {
        session.micLevelDBFS = dBFS
        session.micSignalAges = .init(secondsSinceLastBuffer: 0, secondsSinceLastEnergy: 0)
    }

    static func hearApp(_ session: FakeLiveCaptureSession, dBFS: Double = -25) {
        session.appLevelDBFS = dBFS
        session.appSignalAges = .init(secondsSinceLastBuffer: 0, secondsSinceLastEnergy: 0)
    }

    static func hearAppZeros(_ session: FakeLiveCaptureSession) {
        session.appSignalAges = .init(secondsSinceLastBuffer: 0, secondsSinceLastEnergy: nil)
    }
}

@MainActor
final class RecordingTestTests: XCTestCase {
    private let mac = RecordingTestMac()

    private func makeTest(_ settings: AppSettings? = nil) throws -> RecordingTest {
        try RecordingTest(settings: settings ?? makeIsolatedSettings(), hooks: mac.hooks)
    }

    private func outcome(_ settings: AppSettings? = nil) async throws -> RecordingTest.Phase {
        let test = try makeTest(settings)
        await test.start()?.value
        return test.phase
    }

    // MARK: - Verdicts

    func testBothSidesHeard() async throws {
        mac.hear = { session, _ in
            RecordingTestMac.hearMicrophone(session)
            RecordingTestMac.hearApp(session)
        }
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .recorded, app: .recorded)))
        XCTAssertEqual(mac.sessions.map(\.stops), [1])
        XCTAssertEqual(mac.soundsStopped, 1)
    }

    /// What a tap without the permission does (issue #524): no error, only zeros.
    func testZerosOnTheAppSide() async throws {
        mac.hear = { session, _ in
            RecordingTestMac.hearMicrophone(session)
            RecordingTestMac.hearAppZeros(session)
        }
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .recorded, app: .onlyZeros)))
    }

    func testNoBuffersAtAll() async throws {
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .nothingArrived, app: .nothingArrived)))
    }

    /// The loudest moment counts: whoever speaks once was heard.
    func testAWordSpokenOnceIsEnough() async throws {
        mac.hear = { session, elapsed in
            RecordingTestMac.hearApp(session)
            RecordingTestMac.hearMicrophone(session, dBFS: elapsed < .seconds(1) ? -30 : -70)
        }
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .recorded, app: .recorded)))
    }

    func testAQuietRoomIsNotSpeech() async throws {
        mac.hear = { session, _ in
            RecordingTestMac.hearApp(session)
            RecordingTestMac.hearMicrophone(session, dBFS: -62)
        }
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .tooQuiet, app: .recorded)))
    }

    func testARefusedMicrophoneLeavesTheAppSideToTest() async throws {
        mac.isMicAllowed = false
        mac.hear = { session, _ in RecordingTestMac.hearApp(session) }
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .notAllowed, app: .recorded)))
        XCTAssertEqual(mac.configurations.first?.liveOnlyChannels, .app)
    }

    func testWithoutMicrophoneInSettingsNothingAsksForIt() async throws {
        let settings = try makeIsolatedSettings()
        settings.noMic = true
        mac.hear = { session, _ in RecordingTestMac.hearApp(session) }
        let phase = try await outcome(settings)
        XCTAssertEqual(phase, .finished(.init(microphone: .turnedOff, app: .recorded)))
        XCTAssertEqual(mac.micRequests, 0)
    }

    func testWithoutASoundTheMicrophoneIsStillTested() async throws {
        mac.soundError = TestSoundPlayer.Failure.neverPlayed
        mac.hear = { session, _ in RecordingTestMac.hearMicrophone(session) }
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .recorded, app: .soundNotPlayed)))
        XCTAssertEqual(mac.configurations.first?.liveOnlyChannels, .mic)
    }

    func testWithNeitherSideThereIsNothingToOpen() async throws {
        mac.soundError = TestSoundPlayer.Failure.neverPlayed
        mac.isMicAllowed = false
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .notAllowed, app: .soundNotPlayed)))
        XCTAssertTrue(mac.sessions.isEmpty)
    }

    func testACaptureThatDoesNotStart() async throws {
        mac.startError = FakeLiveCaptureSession.StartFailed()
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .notStarted, app: .notStarted)))
        XCTAssertEqual(mac.soundsStopped, 1)
    }

    /// With a Bluetooth headset the tap comes after the start.
    func testATapThatFailsAfterTheStart() async throws {
        mac.hear = { session, _ in
            RecordingTestMac.hearMicrophone(session)
            session.appCaptureStartFailure = .error("no tap")
        }
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .recorded, app: .notStarted)))
    }

    // MARK: - The capture

    /// Else it could pass at a level the recording does not reach.
    func testTheQuietMicrophoneIsRaisedAsInARecording() async throws {
        let settings = try makeIsolatedSettings()
        settings.micRawArrayGainStore.remember(MicRawArraySettledGain(deviceUID: "built-in", gainDB: 30))
        _ = try await outcome(settings)
        settings.boostQuietBuiltInMic = false
        _ = try await outcome(settings)
        XCTAssertEqual(mac.configurations.map(\.boostQuietBuiltInMic), [true, false])
        XCTAssertEqual(mac.configurations.map(\.micRawArrayStartGains), [["built-in": 30], [:]])
    }

    func testAResetForgetsTheLastResult() async throws {
        mac.hear = { session, _ in RecordingTestMac.hearAppZeros(session) }
        let test = try makeTest()
        await test.start()?.value
        await test.start()?.value
        XCTAssertTrue(test.isAppStillSilent)
        test.reset()
        XCTAssertEqual(test.phase, .idle)
        XCTAssertFalse(test.isAppStillSilent)
        await test.start()?.value
        XCTAssertFalse(test.isAppStillSilent, "the first silent one since")
    }

    func testAResetEndsARunningTest() throws {
        let test = try makeTest()
        mac.isFrozen = true
        test.start()
        test.reset()
        XCTAssertFalse(test.isRunning)
    }

    /// Nothing may be left behind, and the devices are the ones a recording uses.
    func testTheCaptureWritesNoFileAndTapsTheSound() async throws {
        let settings = try makeIsolatedSettings()
        settings.micDeviceUID = "mic-2"
        _ = try await outcome(settings)
        let configuration = try XCTUnwrap(mac.configurations.first)
        XCTAssertNil(configuration.appOutputURL)
        XCTAssertNil(configuration.micOutputURL)
        XCTAssertEqual(configuration.liveOnlyChannels, [.app, .mic])
        XCTAssertNotNil(configuration.appLiveSink, "a live-only channel without a sink stays closed")
        XCTAssertNotNil(configuration.micLiveSink)
        XCTAssertEqual(configuration.pids, [4711])
        XCTAssertEqual(configuration.micDeviceUID, "mic-2")
    }

    // MARK: - Length

    func testItEndsEarlyOnceBothSidesWereHeard() async throws {
        var last = Duration.zero
        mac.hear = { session, elapsed in
            RecordingTestMac.hearMicrophone(session)
            RecordingTestMac.hearApp(session)
            last = elapsed
        }
        _ = try await outcome()
        XCTAssertEqual(last, RecordingTest.shortest)
    }

    func testItWaitsForASpeakerWhoStartsLate() async throws {
        mac.hear = { session, elapsed in
            RecordingTestMac.hearApp(session)
            if elapsed > .seconds(6) { RecordingTestMac.hearMicrophone(session) }
        }
        let phase = try await outcome()
        XCTAssertEqual(phase, .finished(.init(microphone: .recorded, app: .recorded)))
    }

    func testItGivesUpOnASilentSide() async throws {
        var last = Duration.zero
        mac.hear = { _, elapsed in last = elapsed }
        _ = try await outcome()
        XCTAssertEqual(last, RecordingTest.longest)
    }

    /// The sound must not run out while the test still listens for it.
    func testTheSoundOutlastsTheTest() {
        XCTAssertGreaterThan(Duration.seconds(TestSound.seconds), RecordingTest.longest + .seconds(2))
    }

    // MARK: - Giving way

    func testItDoesNotStartDuringARecording() async throws {
        mac.isBusy = true
        let phase = try await outcome()
        XCTAssertEqual(phase, .refused)
        XCTAssertEqual(mac.micRequests, 0)
        XCTAssertEqual(mac.soundsStarted, 0)
    }

    /// Whoever takes over opens the same devices next, so they have to be free
    /// when the call returns.
    func testGivingWayFreesTheDevicesAtOnce() async throws {
        let test = try makeTest()
        var stopsAtOnce: [Int] = []
        mac.hear = { [mac] session, elapsed in
            guard elapsed >= .seconds(2), test.isRunning else { return }
            test.giveWay()
            stopsAtOnce = [session.stops, mac.soundsStopped]
        }
        await test.start()?.value
        XCTAssertEqual(stopsAtOnce, [1, 1])
        XCTAssertEqual(test.phase, .refused)
        XCTAssertEqual(mac.sessions.map(\.stops), [1], "not a second time once the test runs again")
    }

    func testATestThatGaveWayBeforeItsCaptureOpensNone() async throws {
        let test = try makeTest()
        let run = test.start()
        test.giveWay()
        await run?.value
        XCTAssertEqual(test.phase, .refused)
        XCTAssertTrue(mac.sessions.isEmpty)
    }

    func testGivingWayLeavesAVerdictAlone() async throws {
        let test = try makeTest()
        await test.start()?.value
        let phase = test.phase
        test.giveWay()
        XCTAssertEqual(test.phase, phase)
    }

    func testCancellingStopsTheSoundAtOnceAndLeavesNoVerdict() async throws {
        let test = try makeTest()
        var soundsStoppedByCancel = 0
        mac.hear = { [mac] _, elapsed in
            guard elapsed >= .seconds(1), test.isRunning else { return }
            test.cancel()
            soundsStoppedByCancel = mac.soundsStopped
        }
        await test.start()?.value
        XCTAssertEqual(soundsStoppedByCancel, 1)
        XCTAssertEqual(test.phase, .idle)
        XCTAssertEqual(mac.sessions.map(\.stops), [1])
        XCTAssertEqual(mac.soundsStopped, 1)
    }

    func testASecondClickDoesNotStartASecondTest() async throws {
        let test = try makeTest()
        let first = test.start()
        XCTAssertNil(test.start())
        await first?.value
        XCTAssertEqual(mac.sessions.count, 1)
    }

    // MARK: - Next steps

    /// Every verdict but a good one tells what to do.
    func testEveryBadVerdictHasANextStep() {
        let verdicts: [TrackVerdict] = [
            .tooQuiet, .onlyZeros, .nothingArrived, .notAllowed, .turnedOff, .soundNotPlayed, .notStarted,
        ]
        for track in RecordingTest.Track.allCases {
            XCTAssertNil(TrackVerdict.recorded.nextStep(for: track))
            for verdict in verdicts {
                XCTAssertNotNil(verdict.nextStep(for: track), "\(verdict) for \(track)")
            }
        }
    }

    /// The permission is the likely cause; the output device only when that was no help.
    func testTheOutputDeviceIsNamedAfterASecondSilentTest() async throws {
        let test = try makeTest()
        var silences: [Bool] = []
        for heard in [false, false, true, false] {
            mac.hear = { session, _ in
                if heard { RecordingTestMac.hearApp(session) } else { RecordingTestMac.hearAppZeros(session) }
            }
            await test.start()?.value
            silences.append(test.isAppStillSilent)
        }
        XCTAssertEqual(silences, [false, true, false, false])
        XCTAssertEqual(TrackVerdict.onlyZeros.nextStep(for: .app)?.panes, [.screenCapture])
        XCTAssertEqual(TrackVerdict.onlyZeros.nextStep(for: .app, isRepeated: true)?.panes, [.screenCapture, .sound])
    }

    func testARefusedMicrophoneLeadsToItsPane() {
        XCTAssertEqual(TrackVerdict.notAllowed.nextStep(for: .microphone)?.panes, [.microphone])
    }
}
