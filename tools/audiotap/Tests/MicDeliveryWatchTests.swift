@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// An engine that keeps delivering after its device went away, with no
/// configuration change and no default-input change to say so (issue #1107),
/// driven through the handler's real tap block and restart path with a manual
/// clock.
///
/// The field shape: a Bluetooth HFP headset pinned at 16 kHz mono is
/// power-cycled; its engine delivers about 6 s of exact zeros at the
/// headset's rate, then carries on from another input device at 48 kHz, and
/// the 48 kHz samples went into the 16 kHz file unconverted, three times too
/// long. Buffers never stopped, so the progress watchdog saw a healthy
/// capture throughout.
///
/// The rate is scripted through the buffers' host times: every buffer holds
/// 480 frames, so 16000 frames per second of host time is a 16 kHz device
/// and 48000 one at 48 kHz, whatever the buffers' format says.
@MainActor
final class MicDeliveryWatchTests: XCTestCase {
    private var harness = MicWatchdogHarness()
    /// Host time of the first buffer, and how far the scripted buffers have
    /// come since.
    private var hostBase: UInt64 = 0
    private var hostSeconds: Double = 0

    private static let headset = MicEngineConfiguration(deviceID: 42, sampleRate: 16000, channelCount: 1)
    private static let builtIn = MicEngineConfiguration(deviceID: 7, sampleRate: 48000, channelCount: 1)
    private static let signal: Float = 0.1
    /// What a pinned headset engine reads while it stands as it started.
    private static let headsetUnchanged = MicConfigurationChangeReading(atStart: headset, now: headset, isRunning: true)

    override func setUp() {
        super.setUp()
        harness = MicWatchdogHarness()
        hostBase = mach_absolute_time()
        hostSeconds = 0
    }

    override func tearDown() {
        harness.tearDown()
        super.tearDown()
    }

    // MARK: - The field shape

    /// Signal, about 6 s of zeros at the headset's rate, then another device
    /// at 48 kHz, with no notification. The engine is rebuilt, and the track
    /// stays close to the time that passed instead of running three times
    /// longer from the switch on.
    func testAPinnedHeadsetThatGoesSilentAndComesBackAsAnotherDeviceIsRebuilt() throws {
        let handler = try start(pinned: true, rebuiltRate: 48000)
        let first = try XCTUnwrap(harness.sessions.first)

        feed(handler, seconds: 9.5, rate: 16000, sample: Self.signal)
        feed(handler, seconds: 6, rate: 16000, sample: 0)
        first.configurationReading = MicConfigurationChangeReading(
            atStart: Self.headset, now: Self.builtIn, isRunning: true,
        )
        feed(handler, seconds: 15, rate: 48000, sample: Self.signal)

        XCTAssertEqual(harness.sessions.count, 2, "one rebuild, onto an engine that reads the device now in use")
        handler.stop()
        let url = try XCTUnwrap(harness.url)
        let track = try AVAudioFile(forReading: url)
        let trackSeconds = Double(track.length) / track.processingFormat.sampleRate
        XCTAssertLessThan(
            trackSeconds, hostSeconds * 1.3,
            "the track runs \(trackSeconds) s for \(hostSeconds) s of capture",
        )
    }

    // MARK: - Each trigger alone

    /// The pinned device is gone while its engine delivers zeros at the
    /// rate it started with. The zero run alone asks the engine how it
    /// stands, and the reading says the device has gone.
    func testAZeroRunOnAPinnedDeviceThatVanishedRebuilds() throws {
        let handler = try start(pinned: true, rebuiltRate: 16000)
        let first = try XCTUnwrap(harness.sessions.first)

        feed(handler, seconds: 5, rate: 16000, sample: Self.signal)
        first.configurationReading = MicConfigurationChangeReading(
            atStart: Self.headset, now: Self.headset, isRunning: true, pinnedDevicePresent: false,
        )
        feed(handler, seconds: 7, rate: 16000, sample: 0)

        XCTAssertEqual(harness.sessions.count, 2, "rebuilt during the zero run, before any signal came back")
    }

    /// Zeros while the pinned engine still stands as it started (kept), then
    /// signal from another device at the same rate, which no rate check can
    /// see. The return of signal asks again, and this time the engine moved.
    func testSignalReturningAfterAZeroRunRebuildsAnEngineThatMoved() throws {
        let handler = try start(pinned: true, rebuiltRate: 16000)
        let first = try XCTUnwrap(harness.sessions.first)

        feed(handler, seconds: 5, rate: 16000, sample: Self.signal)
        feed(handler, seconds: 6, rate: 16000, sample: 0)
        XCTAssertEqual(harness.sessions.count, 1, "zeros on an engine that stands as it started are kept")

        var sameRateFallback = Self.builtIn
        sameRateFallback.sampleRate = 16000
        first.configurationReading = MicConfigurationChangeReading(
            atStart: Self.headset, now: sameRateFallback, isRunning: true,
        )
        feed(handler, seconds: 6, rate: 16000, sample: Self.signal)

        XCTAssertEqual(harness.sessions.count, 2, "rebuilt once signal came back from another device")
    }

    /// An unpinned engine has no reading, so only the delivered rate can
    /// catch it: buffers that arrive at three times the rate it started for
    /// rebuild it, without any zero run first.
    func testBuffersArrivingAtAnotherRateRebuildTheEngine() throws {
        let handler = try start(pinned: false, rebuiltRate: 48000)

        feed(handler, seconds: 5, rate: 16000, sample: Self.signal)
        feed(handler, seconds: 6, rate: 48000, sample: Self.signal)

        XCTAssertEqual(harness.sessions.count, 2, "rebuilt for the rate its buffers arrive at")
    }

    // MARK: - What must not rebuild

    /// A hardware mute delivers exact zeros too. On a pinned engine that
    /// still stands as it started, neither the zeros nor the signal coming
    /// back rebuild it.
    func testAHardwareMuteOnAPinnedEngineIsKept() throws {
        let handler = try start(pinned: true, rebuiltRate: 16000)

        feed(handler, seconds: 5, rate: 16000, sample: Self.signal)
        feed(handler, seconds: 30, rate: 16000, sample: 0)
        feed(handler, seconds: 5, rate: 16000, sample: Self.signal)

        XCTAssertEqual(harness.sessions.count, 1)
    }

    /// An unpinned engine has no reading to compare, and the configuration
    /// policy restarts on a missing one, which would rebuild a muted default
    /// microphone. Zeros alone never rebuild it.
    func testZerosNeverRebuildAnUnpinnedEngine() throws {
        let handler = try start(pinned: false, rebuiltRate: 16000)

        feed(handler, seconds: 5, rate: 16000, sample: Self.signal)
        feed(handler, seconds: 10, rate: 16000, sample: 0)
        feed(handler, seconds: 5, rate: 16000, sample: Self.signal)

        XCTAssertEqual(harness.sessions.count, 1)
    }

    /// Every engine comes up saying 16 kHz and delivers at 48 kHz. Each
    /// rebuild is one more bring-up that may wedge (issue #588), so after a
    /// few in a row the engine is kept, and the user is told once.
    func testRebuildsForTheSameFaultStopAfterTheCap() throws {
        let handler = try start(pinned: false, rebuiltRate: 16000, rebuilds: 10)

        feed(handler, seconds: 60, rate: 48000, sample: Self.signal)

        XCTAssertEqual(harness.sessions.count, 1 + MicDeliveryPolicy.maxRebuildsInARow)
        XCTAssertEqual(harness.deliveryUnrecovered, 1, "the cap is a fault the user hears about, once")
    }

    /// A rebuilt engine that takes longer than two seconds to deliver is not
    /// cleared by the check that finds nothing yet: only two regular windows
    /// at its expected rate clear the count, so the cap still holds.
    func testAnEngineThatDeliversLateAndWrongStillStopsAtTheCap() throws {
        let handler = try start(pinned: false, rebuiltRate: 16000, rebuilds: 20)

        feed(handler, seconds: 90, rate: 48000, sample: Self.signal, silentAfterAdoption: 2.5)

        XCTAssertEqual(harness.sessions.count, 1 + MicDeliveryPolicy.maxRebuildsInARow)
        XCTAssertEqual(harness.deliveryUnrecovered, 1)
    }

    /// After the cap, a check whose buffers came too irregularly to measure
    /// anything is not evidence of a healthy engine and grants no new rebuild.
    func testAnIrregularStretchAfterTheCapGrantsNoNewRebuilds() throws {
        let handler = try start(pinned: false, rebuiltRate: 16000, rebuilds: 20)
        feed(handler, seconds: 30, rate: 48000, sample: Self.signal)
        XCTAssertEqual(harness.sessions.count, 1 + MicDeliveryPolicy.maxRebuildsInARow)

        feed(handler, seconds: 4, rate: 16000, sample: Self.signal, burst: true)
        feed(handler, seconds: 20, rate: 48000, sample: Self.signal)

        XCTAssertEqual(harness.sessions.count, 1 + MicDeliveryPolicy.maxRebuildsInARow)
    }

    /// Engines that each deliver well for a while and then depart clear the
    /// count in a row every time, so the recording as a whole has a budget.
    func testRebuildsThatEachRecoveredForAWhileStopAtTheRecordingBudget() throws {
        let handler = try start(pinned: false, rebuiltRate: 16000, rebuilds: 20)

        for _ in 0 ..< 12 {
            feed(handler, seconds: 2, rate: 16000, sample: Self.signal)
            feed(handler, seconds: 4, rate: 48000, sample: Self.signal)
        }

        XCTAssertEqual(harness.sessions.count, 1 + MicDeliveryPolicy.maxRebuildsPerRecording)
        XCTAssertEqual(harness.deliveryUnrecovered, 1)
    }

    /// The last rebuild before the cap tries the system default instead of
    /// the configured microphone, for this once: the configured one stays
    /// configured, and the next restart takes it again.
    func testTheLastRebuildBeforeTheCapTriesTheSystemDefault() throws {
        let handler = try start(pinned: true, rebuiltRate: 16000, rebuilds: 20, deviceUID: "headset")

        feed(handler, seconds: 60, rate: 48000, sample: Self.signal)

        let requested = harness.sessions.map(\.requestedDeviceUID)
        XCTAssertEqual(
            requested, ["headset", "headset", "headset", nil],
            "the first engine and two rebuilds on the configured device, the last on the default",
        )
        XCTAssertEqual(handler.selectedDeviceUID, "headset", "the configuration is not changed")

        harness.postConfigChange(handler)
        settle(handler)
        XCTAssertEqual(harness.sessions.last?.requestedDeviceUID, "headset", "the next restart takes the pin again")
    }

    /// A long hardware mute toggled many times logs a bounded number of
    /// lines and counts the rest for the stop.
    func testKeptZeroRunsAreCountedAndTheirLinesBounded() throws {
        let handler = try start(pinned: true, rebuiltRate: 16000)
        let runs = MicDeliveryWatch.maxLoggedKeptLines + 5

        for _ in 0 ..< runs {
            // 3.5 s a cycle, longer than the 3 s between checks, so no check
            // sees two runs or two returns, which one take reports as one.
            feed(handler, seconds: 1, rate: 16000, sample: Self.signal)
            feed(handler, seconds: 2.5, rate: 16000, sample: 0)
        }
        // Past the next check, which judges the last return of signal.
        feed(handler, seconds: 6, rate: 16000, sample: Self.signal)

        XCTAssertEqual(harness.sessions.count, 1)
        let counters = handler.progress.delivery
        XCTAssertEqual(counters.kept, 2 * runs, "each run and each return of signal")
        XCTAssertEqual(counters.keptLinesLogged, MicDeliveryWatch.maxLoggedKeptLines)
        XCTAssertGreaterThan(counters.keptChecksNotLogged, 0, "the lines past the bound are counted, not logged")
    }

    /// The field shape after every rebuild: each engine on the configured
    /// headset delivers about 6 s of zeros at its own rate and then 48 kHz.
    /// Zeros at the right rate are not evidence of a healthy engine, so the
    /// row goes on, and its last rebuild, the third, runs on the system
    /// default instead of the headset being rebuilt up to the recording's
    /// budget.
    func testTheFieldShapeAfterEveryRebuildEndsTheRowOnTheSystemDefault() throws {
        let handler = try start(
            pinned: true, rebuiltRate: 16000, rebuilds: 20, deviceUID: "headset", rebuiltPinned: true,
        )
        feed(handler, seconds: 9.5, rate: 16000, sample: Self.signal)

        for _ in 0 ..< 10 {
            let rebuilt = untilRebuilt(rounds: 1) {
                feed(handler, seconds: 6, rate: 16000, sample: 0)
                feed(handler, seconds: 6, rate: 48000, sample: Self.signal)
            }
            guard rebuilt else { break }
        }

        XCTAssertEqual(
            harness.sessions.map(\.requestedDeviceUID), ["headset", "headset", "headset", nil],
            "two rebuilds on the headset, the third, the row's last, on the system default",
        )
        XCTAssertEqual(harness.deliveryUnrecovered, 1)
    }

    /// Each engine delivers its start rate for 2.5 s and then 48 kHz. Its
    /// first check finds two good windows and no departure yet, but an engine
    /// at its first check has not shown it stays well, so the row goes on and
    /// the cap in a row holds.
    func testAnEngineGoodOnlyUntilItsFirstCheckDoesNotEndTheRow() throws {
        let handler = try start(pinned: false, rebuiltRate: 16000, rebuilds: 20)

        for _ in 0 ..< 10 {
            let rebuilt = untilRebuilt(rounds: 1) {
                feed(handler, seconds: 2.5, rate: 16000, sample: Self.signal)
                feed(handler, seconds: 6, rate: 48000, sample: Self.signal)
            }
            guard rebuilt else { break }
        }

        XCTAssertEqual(harness.sessions.count, 1 + MicDeliveryPolicy.maxRebuildsInARow)
    }

    /// The system default cannot come up at all. The fallback's retry goes
    /// back to the configured microphone, which works, so the recording keeps
    /// its microphone track: no give-up, where without the fallback there
    /// would have been none either. The engine is back where the fallback
    /// started from, still delivering wrong, so the user is told once.
    func testAFallbackWhoseDefaultNeverComesUpGoesBackToTheConfiguredMicrophone() throws {
        let handler = try start(
            pinned: true, rebuiltRate: 16000, rebuilds: 20, deviceUID: "headset", defaultFails: true,
        )

        feed(handler, seconds: 90, rate: 48000, sample: Self.signal)

        let requested = harness.sessions.map(\.requestedDeviceUID)
        let fallback = MicDeliveryPolicy.maxRebuildsInARow
        XCTAssertEqual(
            requested.count, fallback + 2,
            "the engines before the fallback, the fallback, and one retry back on the configured microphone",
        )
        XCTAssertNil(requested[fallback], "the fallback asked for the default")
        XCTAssertEqual(requested.last, "headset", "the engine is back on the configured microphone")
        XCTAssertEqual(harness.gaveUp, 0, "the microphone track is kept")
        XCTAssertEqual(harness.deliveryUnrecovered, 1)
        // In the event log: the fallback, its retry, and the engine that came
        // up on the configured microphone.
        let events = handler.eventLog.snapshot().events.map(\.detail).filter { detail in
            if case .silencePadding = detail { return false }
            return true
        }
        let fallbackAt = try XCTUnwrap(events.firstIndex(of: .restart(.deliveryFallback)))
        XCTAssertEqual(
            Array(events[fallbackAt...].prefix(3)),
            [.restart(.deliveryFallback), .restart(.retry), .engineStart(sampleRate: 16000)],
        )
    }

    /// A pinned microphone muted in hardware delivers exact zeros at its
    /// rate. Three wrong-rate events spaced well apart, each put right by its
    /// rebuild, are three separate rows: an engine that has outlived the
    /// field's zero run is confirmed by its zeros, so no row reaches the
    /// system default and nothing is reported.
    func testSpacedWrongRateEventsOnAMutedPinnedMicrophoneEachEndTheirRow() throws {
        let handler = try start(
            pinned: true, rebuiltRate: 16000, rebuilds: 20, deviceUID: "headset", rebuiltPinned: true,
        )
        feed(handler, seconds: 15, rate: 16000, sample: 0)

        for _ in 0 ..< 4 {
            // Wrong until its rebuild, which puts it right.
            untilRebuilt(rounds: 20) { feed(handler, seconds: 0.5, rate: 48000, sample: 0) }
            feed(handler, seconds: 15, rate: 16000, sample: 0)
        }

        let requested = harness.sessions.map(\.requestedDeviceUID)
        XCTAssertEqual(requested.count, 5, "one rebuild per event")
        XCTAssertFalse(requested.contains(nil), "no event reached the system default")
        XCTAssertEqual(harness.deliveryUnrecovered, 0)
    }

    // MARK: - In the capture event log (issue #1108)

    private func restartReasons(_ handler: MicCaptureHandler) -> [CaptureRestartReason] {
        handler.eventLog.snapshot().events.compactMap { event in
            guard case let .restart(reason) = event.detail else { return nil }
            return reason
        }
    }

    func testARebuildForTheRateIsRecordedWithItsReason() throws {
        let handler = try start(pinned: false, rebuiltRate: 48000)

        feed(handler, seconds: 5, rate: 16000, sample: Self.signal)
        feed(handler, seconds: 6, rate: 48000, sample: Self.signal)

        XCTAssertEqual(harness.sessions.count, 2, "precondition: one rebuild")
        XCTAssertEqual(restartReasons(handler), [.deliveryRateChange])
    }

    func testARebuildForAMovedEngineIsRecordedWithItsReason() throws {
        let handler = try start(pinned: true, rebuiltRate: 16000)
        let first = try XCTUnwrap(harness.sessions.first)

        feed(handler, seconds: 5, rate: 16000, sample: Self.signal)
        first.configurationReading = MicConfigurationChangeReading(
            atStart: Self.headset, now: Self.headset, isRunning: true, pinnedDevicePresent: false,
        )
        feed(handler, seconds: 7, rate: 16000, sample: 0)

        XCTAssertEqual(harness.sessions.count, 2, "precondition: one rebuild")
        XCTAssertEqual(restartReasons(handler), [.deliveryMovedEngine])
    }

    /// The bring-up on the system default is its own reason, and the bound
    /// after it is recorded once.
    func testTheFallbackAndTheBoundAreRecorded() throws {
        let handler = try start(pinned: true, rebuiltRate: 16000, rebuilds: 20, deviceUID: "headset")

        feed(handler, seconds: 60, rate: 48000, sample: Self.signal)

        XCTAssertEqual(harness.deliveryUnrecovered, 1, "precondition: the bound was reached")
        XCTAssertEqual(restartReasons(handler), [.deliveryRateChange, .deliveryRateChange, .deliveryFallback])
        let details = handler.eventLog.snapshot().events.map(\.detail)
        XCTAssertEqual(details.filter { $0 == .deliveryUnrecovered }.count, 1)
    }

    // MARK: - Driving

    /// Start a capture at 16 kHz mono, pinned or not. The engines rebuilt
    /// after it read `rebuiltRate`, as a fresh format reading of the device
    /// then in use would, and with `rebuiltPinned` a reading that stands as
    /// it started. With `deviceUID`, the capture is configured for it and the
    /// UID resolves to the headset's device. With `defaultFails` no rebuilt
    /// engine comes up on the system default.
    private func start(
        pinned: Bool, rebuiltRate: Double, rebuilds: Int = 1, deviceUID: String? = nil,
        rebuiltPinned: Bool = false, defaultFails: Bool = false,
    ) throws -> MicCaptureHandler {
        let headset = Self.headset
        let unchanged = Self.headsetUnchanged
        harness.factory.scriptFirst { session in
            session.format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)! // swiftlint:disable:this force_unwrapping
            if pinned { session.configurationReading = unchanged }
        }
        let step: ScriptStep = { session in
            session.format = AVAudioFormat(standardFormatWithSampleRate: rebuiltRate, channels: 1)! // swiftlint:disable:this force_unwrapping
            if rebuiltPinned { session.configurationReading = unchanged }
            session.throwsOnDefault = defaultFails
        }
        harness.factory.script(Array(repeating: step, count: rebuilds))
        var resolve: (@Sendable (String) -> AudioDeviceID)?
        if let deviceUID {
            let found = headset.deviceID
            let unknown = AudioDeviceID(kAudioObjectUnknown)
            resolve = { uid in uid == deviceUID ? found : unknown }
        }
        return try harness.makeHandler(deviceUID: deviceUID, resolveDeviceID: resolve)
    }

    /// Deliver `seconds` of host time at `rate` frames per second to whichever
    /// engine is current, in steps of 0.1 s with the manual clock advanced
    /// alongside, so the watchdog's checks fall where they would.
    /// `silentAfterAdoption` keeps each engine after the first from
    /// delivering for that long once it is current; `burst` stamps every
    /// second buffer 0.8 periods late, at the right average rate but too
    /// irregular to measure.
    private func feed(
        _ handler: MicCaptureHandler, seconds: Double, rate: Double, sample: Float,
        silentAfterAdoption: TimeInterval = 0, burst: Bool = false,
    ) {
        let origin = hostSeconds
        var frames = 0
        var index = 0
        var elapsed = 0.0
        while elapsed < seconds - 1e-9 {
            let stepEnd = min(elapsed + 0.1, seconds)
            while Double(frames) / rate < stepEnd {
                let late = burst && index % 2 == 1 ? 0.8 * 480 / rate : 0
                let stamp = hostBase + harness.ticks(origin + Double(frames) / rate + late)
                if let session = harness.sessions.last, mayDeliver(session, after: silentAfterAdoption) {
                    session.deliver(hostTime: stamp, sample: sample)
                }
                frames += 480
                index += 1
            }
            harness.clock.advance(by: stepEnd - elapsed) { settle(handler) }
            settle(handler)
            elapsed = stepEnd
        }
        hostSeconds = origin + Double(frames) / rate
    }

    /// Run `round` up to `rounds` times, stopping after the first that
    /// rebuilt the engine, and say whether one did.
    @discardableResult
    private func untilRebuilt(rounds: Int, _ round: () -> Void) -> Bool {
        let engines = harness.sessions.count
        for _ in 0 ..< rounds {
            round()
            if harness.sessions.count > engines { return true }
        }
        return false
    }

    /// When each engine was first seen current, on the manual clock.
    private var firstSeen: [ObjectIdentifier: TimeInterval] = [:]

    private func mayDeliver(_ session: ScriptedMicSession, after delay: TimeInterval) -> Bool {
        guard delay > 0, session !== harness.sessions.first else { return true }
        let seen = firstSeen[ObjectIdentifier(session)] ?? harness.clock.now
        firstSeen[ObjectIdentifier(session)] = seen
        return harness.clock.now - seen >= delay
    }
}

/// One rebuilt engine's setup, as `ScriptedSessionFactory.script` takes it.
private typealias ScriptStep = @Sendable (ScriptedMicSession) -> Void
