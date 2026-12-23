@testable import AudioTapLib
@preconcurrency import AVFoundation
import CMicInput
import XCTest

/// `MicInputSession` on scripted devices: what it asks of the HAL and in which
/// order, what reaches the tap block, and that nothing does after a teardown.
@MainActor
final class MicInputSessionTests: XCTestCase {
    private typealias Device = ScriptedInputHAL

    // MARK: - Bring-up

    /// The listeners go on before the start, so what the start itself changes,
    /// a headset's profile for one, does not go unnoticed.
    func testAStartPutsTheIOProcOnTheDefaultInputAndListensBeforeItStarts() throws {
        let device = ScriptedInputHAL()
        let session = try device.startedSession()
        defer { session.teardown() }

        XCTAssertEqual(device.calls, [
            .createIOProc(Device.builtIn), .observe(Device.builtIn), .start(Device.builtIn),
        ])
        XCTAssertEqual(session.pinOutcome, .notRequested)
        XCTAssertEqual(session.boundInputDevice?.uid, "uid-\(Device.builtIn)")
    }

    /// A pinned microphone is the only device touched: with the engine, a
    /// headset that was the default input left its music profile anyway.
    func testAPinnedMicrophoneIsTheOnlyDeviceTouched() throws {
        let device = ScriptedInputHAL()
        device.setDefaultInput(Device.headset)
        let session = try device.startedSession(uid: "built-in")
        defer { session.teardown() }

        XCTAssertEqual(device.calls, [
            .createIOProc(Device.builtIn), .observe(Device.builtIn), .start(Device.builtIn),
        ])
        XCTAssertTrue(session.pinOutcome.isConfirmed)
    }

    func testReadingTheFormatOpensNothing() throws {
        let device = ScriptedInputHAL()
        let session = device.makeSession()
        let format = try session.hardwareFormat(deviceUID: "headset")
        try session.installTap(format: format) { _, _ in }

        XCTAssertEqual(format.sampleRate, 16000)
        XCTAssertEqual(device.calls, [])
    }

    func testAnAbsentPinRecordsOnTheDefaultAndSaysSo() throws {
        let device = ScriptedInputHAL()
        let session = device.makeSession()

        XCTAssertEqual(try session.hardwareFormat(deviceUID: "gone").sampleRate, 48000)
        XCTAssertEqual(session.pinOutcome, .unresolvedUID("gone"))
        XCTAssertEqual(session.boundInputDevice?.uid, "uid-\(Device.builtIn)")
        XCTAssertNil(session.configurationChangeReading())
    }

    func testAPinWithoutAnyInputCountsAsRefusedAndRecordsOnTheDefault() throws {
        let device = ScriptedInputHAL()
        device.set(\.channelCount, of: Device.headset, to: 0)
        let session = device.makeSession()

        XCTAssertEqual(try session.hardwareFormat(deviceUID: "headset").sampleRate, 48000)
        XCTAssertFalse(session.pinOutcome.wasAccepted)
        XCTAssertNotNil(session.pinOutcome.failure, "the event log names it as not in use")
    }

    /// Bluetooth in the middle of a profile switch: worth a moment, since the
    /// default would be recorded for the rest of the call.
    func testAPinInTheMiddleOfAChangeIsWaitedFor() throws {
        let device = ScriptedInputHAL()
        device.makeUnreadable(Device.headset)
        device.whileWaiting { device.makeReadableAgain() }
        let session = device.makeSession()

        XCTAssertEqual(try session.hardwareFormat(deviceUID: "headset").sampleRate, 16000)
        XCTAssertTrue(session.pinOutcome.isConfirmed)
    }

    /// Opened, it would be found dead after the start and reopened until its
    /// UID is gone.
    func testAPinThatIsNotAliveRecordsOnTheDefault() throws {
        let device = ScriptedInputHAL()
        device.switchOff(Device.headset)
        let session = device.makeSession()

        XCTAssertEqual(try session.hardwareFormat(deviceUID: "headset").sampleRate, 48000)
        XCTAssertNotNil(session.pinOutcome.failure)
    }

    /// An error here on a first start would cost the whole microphone track.
    func testAPinThatNeverAnswersRecordsOnTheDefault() throws {
        let device = ScriptedInputHAL()
        device.makeUnreadable(Device.headset)
        let session = device.makeSession()

        XCTAssertEqual(try session.hardwareFormat(deviceUID: "headset").sampleRate, 48000)
        XCTAssertNotNil(session.pinOutcome.failure)
    }

    /// A Mac without a microphone, told apart from the moment without a
    /// default input only by how long it lasts.
    func testNoInputDeviceIsAnErrorAfterTheWait() {
        let device = ScriptedInputHAL()
        device.setDefaultInput(nil)
        let waits = TestCounter()
        device.whileWaiting { waits.increment() }
        defer { XCTAssertEqual(waits.total, 10) }
        XCTAssertThrowsError(try device.makeSession().hardwareFormat(deviceUID: nil)) { error in
            guard case MicCaptureError.noInputDevice = error else { return XCTFail("\(error)") }
        }
    }

    func testARateOfZeroIsAnError() {
        let device = ScriptedInputHAL()
        device.set(\.sampleRate, of: Device.builtIn, to: 0)
        XCTAssertThrowsError(try device.makeSession().hardwareFormat(deviceUID: nil)) { error in
            guard case MicCaptureError.invalidHardwareFormat = error else { return XCTFail("\(error)") }
        }
    }

    /// The IO proc copies floats; an integer stream read as such is noise.
    func testADeviceThatDeliversNoFloatsIsRefused() {
        let device = ScriptedInputHAL()
        device.set(\.formatFlags, of: Device.builtIn, to: kAudioFormatFlagIsSignedInteger)
        XCTAssertThrowsError(try device.makeSession().hardwareFormat(deviceUID: nil)) { error in
            XCTAssertEqual(error as? MicInputError, .unsupportedSampleFormat)
        }
    }

    /// The injected tap fault of the device-change e2e lane relies on this,
    /// and so does a format gone stale between the read and the tap.
    func testATapInAnotherFormatIsRefused() throws {
        let session = ScriptedInputHAL().makeSession()
        _ = try session.hardwareFormat(deviceUID: nil)
        let other = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        XCTAssertThrowsError(try session.installTap(format: other) { _, _ in })
        XCTAssertThrowsError(try session.start(), "and nothing is opened without one")
    }

    /// Recording from an interface that also plays must not run its output.
    func testTheOutputSideOfADeviceIsSwitchedOffBeforeTheStart() throws {
        let device = ScriptedInputHAL()
        device.setOutputStreams(2, of: Device.builtIn)
        let session = try device.startedSession()
        defer { session.teardown() }

        XCTAssertEqual(device.calls, [
            .createIOProc(Device.builtIn), .disableOutputStreams(Device.builtIn, 2),
            .observe(Device.builtIn), .start(Device.builtIn),
        ])
    }

    func testAFailedStartGivesTheIOProcBack() {
        let device = ScriptedInputHAL()
        device.failStart(with: kAudioHardwareNotRunningError)
        // Held, so that it is the failure and not the deinit that cleans up.
        let session = device.makeSession()
        defer { withExtendedLifetime(session) {} }

        XCTAssertThrowsError(try {
            try session.installTap(format: session.hardwareFormat(deviceUID: nil)) { _, _ in }
            try session.start()
        }()) { error in
            XCTAssertEqual(error as? MicInputError, .callFailed("AudioDeviceStart", kAudioHardwareNotRunningError))
        }
        settleEvents(until: { device.calls.contains(.stopObserving(Device.builtIn)) }, timeout: 5)
        XCTAssertEqual(device.calls.suffix(3), [
            .stop(Device.builtIn), .destroyIOProc(Device.builtIn), .stopObserving(Device.builtIn),
        ])
    }

    func testAFailedRegistrationIsAnErrorWithNothingToStop() {
        let device = ScriptedInputHAL()
        device.failCreate(with: kAudioHardwareBadDeviceError)

        XCTAssertThrowsError(try device.startedSession()) { error in
            XCTAssertEqual(
                error as? MicInputError, .callFailed("AudioDeviceCreateIOProcID", kAudioHardwareBadDeviceError),
            )
        }
        settleEvents()
        XCTAssertEqual(device.calls, [.createIOProc(Device.builtIn)])
    }

    // MARK: - Delivery

    /// Blocks of about 100 ms, stamped with the device's time of their first
    /// frame, which is what the track is aligned by.
    func testCallbacksReachTheTapAsBlocksStampedWithTheirFirstFrame() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let session = try device.startedSession(log: log)
        defer { session.teardown() }

        for index in 0 ..< 20 {
            device.callBack(frames: 512, hostTime: UInt64(1000 + index))
        }

        XCTAssertTrue(log.wait(for: 2))
        XCTAssertEqual(log.entries.map(\.frames), [5120, 5120])
        XCTAssertEqual(log.entries.map(\.hostTime), [1000, 1010])
        XCTAssertEqual(log.entries.first?.firstSamples, [0.5])
    }

    /// The built-in microphone's raw array: every channel arrives, and in the
    /// layout that makes the converter take channel 0 instead of silence.
    func testARawArrayKeepsItsChannelsAndTakesTheChannelZeroPath() throws {
        let device = ScriptedInputHAL()
        device.set(\.channelCount, of: Device.builtIn, to: 3)
        let log = TapLog()
        let session = device.makeSession()
        let format = try session.hardwareFormat(deviceUID: nil)
        XCTAssertTrue(MicRawArrayDetector.matches(format: format, device: session.boundInputDevice))
        XCTAssertEqual(MicChannelMap.downmixMap(for: format), [0])
        try session.installTap(format: format) { log.append($0, $1) }
        try session.start()
        defer { session.teardown() }

        for _ in 0 ..< 10 {
            device.callBack(levels: [0.1, 0.2, 0.3])
        }
        XCTAssertTrue(log.wait(for: 1))
        XCTAssertEqual(log.entries.first?.firstSamples, [0.1, 0.2, 0.3])
    }

    // MARK: - Device changes

    /// The converter behind the tap block was built for the old rate, so no
    /// audio in the new one may reach it, and the handler is asked to restart.
    func testARateChangeStopsTheDeliveryAndIsReported() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let session = try device.startedSession(uid: "headset", log: log)
        defer { session.teardown() }
        let reports = TestCounter()
        session.onConfigurationChange = { reports.increment() }

        device.set(\.sampleRate, of: Device.headset, to: 24000)
        device.raise(.configuration, on: Device.headset)
        settleEvents(until: { reports.total > 0 }, timeout: 5)

        XCTAssertEqual(reports.total, 1)
        XCTAssertEqual(session.configurationChangeReading().map { MicConfigurationChangePolicy.decide($0) }, .restart)
        device.callBack(frames: 4000)
        settleEvents(timeout: 0.3)
        XCTAssertEqual(log.entries.count, 0, "audio at the new rate must not reach the old converter")
    }

    func testADeviceThatChangesBackGoesOnDelivering() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let session = try device.startedSession(uid: "headset", log: log)
        defer { session.teardown() }
        let reports = TestCounter()
        session.onConfigurationChange = { reports.increment() }
        device.set(\.sampleRate, of: Device.headset, to: 24000)
        device.raise(.configuration, on: Device.headset)
        settleEvents(until: { reports.total > 0 }, timeout: 5)

        device.set(\.sampleRate, of: Device.headset, to: 16000)
        device.raise(.configuration, on: Device.headset)
        device.drainEvents()

        XCTAssertEqual(reports.total, 1, "back as it was opened is no change")
        // Before the reading, which would lift the suspension by itself.
        XCTAssertTrue(device.deliver(to: log, frames: 1600))
        XCTAssertEqual(session.configurationChangeReading().map { MicConfigurationChangePolicy.decide($0) }, .ignore)
    }

    /// The device did not answer for a moment, so its event looked like a
    /// change. The handler reads it again, finds it as it was and keeps the
    /// input, which must then deliver: no further event comes.
    func testAnInputKeptOnASecondLookDeliversAgain() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let session = try device.startedSession(uid: "headset", log: log)
        defer { session.teardown() }
        let reports = TestCounter()
        session.onConfigurationChange = { reports.increment() }
        device.makeUnreadable(Device.headset)
        device.raise(.configuration, on: Device.headset)
        settleEvents(until: { reports.total > 0 }, timeout: 5)
        XCTAssertNil(session.configurationChangeReading())
        device.makeReadableAgain()

        XCTAssertEqual(session.configurationChangeReading().map { MicConfigurationChangePolicy.decide($0) }, .ignore)
        device.drainEvents()
        XCTAssertTrue(device.deliver(to: log, frames: 1600))
    }

    /// A listener also fires for a property set to what it was.
    func testAnEventThatChangedNothingIsNotReported() throws {
        let device = ScriptedInputHAL()
        let session = try device.startedSession()
        defer { session.teardown() }
        let reports = TestCounter()
        session.onConfigurationChange = { reports.increment() }

        device.raise(.configuration, on: Device.builtIn)
        device.drainEvents()
        XCTAssertEqual(reports.total, 0)
    }

    func testADeviceThatWentAwayIsReported() throws {
        let device = ScriptedInputHAL()
        let session = try device.startedSession(uid: "headset")
        defer { session.teardown() }
        let reports = TestCounter()
        session.onConfigurationChange = { reports.increment() }

        device.disconnect(Device.headset)
        settleEvents(until: { reports.total > 0 }, timeout: 5)

        XCTAssertEqual(reports.total, 1)
        XCTAssertEqual(session.configurationChangeReading().map { MicConfigurationChangePolicy.decide($0) }, .restart)
    }

    /// The device looks as it did, but nothing comes from it any more.
    func testAnAbnormalStopIsReportedAndReadsAsNotRunning() throws {
        let device = ScriptedInputHAL()
        let session = try device.startedSession(uid: "headset")
        defer { session.teardown() }
        let reports = TestCounter()
        session.onConfigurationChange = { reports.increment() }

        device.raise(.stoppedAbnormally, on: Device.headset)
        settleEvents(until: { reports.total > 0 }, timeout: 5)

        XCTAssertEqual(reports.total, 1)
        XCTAssertEqual(session.configurationChangeReading()?.isRunning, false)
    }

    /// Opening a headset can change its rate under the start. Nobody listens
    /// yet then: the handler does once it adopted the session.
    func testAChangeDuringTheStartIsReportedOnceSomeoneListens() throws {
        let device = ScriptedInputHAL()
        device.whileStarting { device.set(\.sampleRate, of: Device.builtIn, to: 24000) }
        let session = try device.startedSession()
        defer { session.teardown() }
        device.drainEvents()

        let reports = TestCounter()
        session.onConfigurationChange = { reports.increment() }
        settleEvents(until: { reports.total > 0 }, timeout: 5)
        XCTAssertEqual(reports.total, 1)
    }

    /// An unpinned input is one fixed device. A default that changes during the
    /// bring-up is seen by no listener of the handler's, and would leave the
    /// call on the wrong microphone.
    func testADefaultThatChangedDuringTheStartIsReported() throws {
        let device = ScriptedInputHAL()
        device.whileStarting { device.setDefaultInput(Device.headset) }
        let session = try device.startedSession()
        defer { session.teardown() }
        let reports = TestCounter()
        session.onConfigurationChange = { reports.increment() }
        settleEvents(until: { reports.total > 0 }, timeout: 5)
        XCTAssertEqual(reports.total, 1)
    }

    func testAPinnedInputDoesNotCareAboutTheDefault() throws {
        let device = ScriptedInputHAL()
        let session = try device.startedSession(uid: "headset")
        defer { session.teardown() }
        let reports = TestCounter()
        session.onConfigurationChange = { reports.increment() }
        device.drainEvents()
        XCTAssertEqual(reports.total, 0)
    }

    /// What a change of the default has nothing to change about.
    func testAnInputIsOnTheDefaultOnlyWhileItFollowsItUnchanged() throws {
        let device = ScriptedInputHAL()
        let pinned = try device.startedSession(uid: "built-in")
        defer { pinned.teardown() }
        XCTAssertFalse(pinned.isOnDefaultInput(), "pinned, it follows nothing")

        let session = try device.startedSession()
        defer { session.teardown() }
        XCTAssertTrue(session.isOnDefaultInput())
        device.setDefaultInput(Device.headset)
        XCTAssertFalse(session.isOnDefaultInput())
        device.setDefaultInput(Device.builtIn)
        device.set(\.sampleRate, of: Device.builtIn, to: 44100)
        XCTAssertFalse(session.isOnDefaultInput(), "opened at another rate")
        device.set(\.sampleRate, of: Device.builtIn, to: 48000)
        device.raise(.stoppedAbnormally, on: Device.builtIn)
        device.drainEvents()
        XCTAssertFalse(session.isOnDefaultInput(), "nothing comes from it any more")
    }

    func testADeadDefaultIsNotStayedOn() throws {
        let device = ScriptedInputHAL()
        let session = try device.startedSession()
        defer { session.teardown() }
        device.switchOff(Device.builtIn)
        XCTAssertFalse(session.isOnDefaultInput())
        session.teardown()
        XCTAssertFalse(session.isOnDefaultInput())
    }

    // MARK: - Audio of a suspended device

    /// Half a block before the change and half after it: joined, the second
    /// half would be stamped with the first one's time.
    func testABlockIsNotContinuedAcrossASuspension() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let session = try device.startedSession(log: log)
        defer { session.teardown() }
        device.callBack(frames: 2400, levels: [0.1])
        device.set(\.sampleRate, of: Device.builtIn, to: 24000)
        device.raise(.configuration, on: Device.builtIn)
        device.drainEvents()
        device.callBack(frames: 1000, levels: [0.9])
        device.set(\.sampleRate, of: Device.builtIn, to: 48000)
        device.raise(.configuration, on: Device.builtIn)
        device.drainEvents()

        XCTAssertTrue(device.deliver(to: log, frames: 4800, levels: [0.3], hostTime: 7000))
        XCTAssertEqual(log.entries.first?.firstSamples, [0.3])
        XCTAssertEqual(log.entries.first?.frames, 4800)
        XCTAssertEqual(log.entries.first?.hostTime, 7000)
    }

    /// A device that changes and changes back while a file write takes its
    /// time: what it delivered before that is thrown away all the same, the
    /// rest of the callback in hand as well as what waits in the ring.
    func testAChangeThatCameAndWentDuringAWriteStillEndsWhatCameBefore() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let session = device.makeSession()
        defer { session.teardown() }
        let goOn = DispatchSemaphore(value: 0)
        try session.installTap(format: session.hardwareFormat(deviceUID: nil)) { buffer, time in
            log.append(buffer, time)
            if log.entries.count == 1 { goOn.wait() }
        }
        try session.start()
        device.callBack(frames: 100, levels: [0.1])
        device.callBack(frames: 9600, levels: [0.1])
        XCTAssertTrue(log.wait(for: 1))
        device.callBack(frames: 4800, levels: [0.2])
        for rate in [24000.0, 48000] {
            device.set(\.sampleRate, of: Device.builtIn, to: rate)
            device.raise(.configuration, on: Device.builtIn)
            device.drainEvents()
        }
        goOn.signal()
        settleEvents(timeout: 0.3)
        XCTAssertEqual(log.entries.count, 1)

        XCTAssertTrue(device.deliver(to: log, frames: 4800, levels: [0.3], count: 2))
        XCTAssertEqual(log.entries.last?.firstSamples, [0.3])
    }

    /// The look on the main queue can be older than the event behind it, so it
    /// only asks for a new one.
    func testAReadingLetsNothingInByItself() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let session = try device.startedSession(uid: "headset", log: log)
        defer { session.teardown() }
        device.makeUnreadable(Device.headset)
        device.raise(.configuration, on: Device.headset)
        device.drainEvents()
        device.makeReadableAgain()

        // Held up, so the look the reading asks for has not come yet.
        device.events.suspend()
        _ = session.configurationChangeReading()
        for _ in 0 ..< 3 {
            device.callBack(frames: 1600)
            settleEvents(timeout: 0.1)
        }
        XCTAssertEqual(log.entries.count, 0)

        device.events.resume()
        device.drainEvents()
        XCTAssertTrue(device.deliver(to: log, frames: 1600))
    }

    /// A device that is there for the reading and not for the look after it
    /// would send the two round in circles; the watchdog takes it from there.
    func testAFlappingDeviceIsNotReportedForever() throws {
        let device = ScriptedInputHAL()
        let session = try device.startedSession(uid: "headset")
        defer { session.teardown() }
        let reports = TestCounter()
        session.onConfigurationChange = { [weak session] in
            reports.increment()
            device.makeReadableAgain()
            _ = session?.configurationChangeReading()
            device.makeUnreadable(Device.headset)
        }
        device.makeUnreadable(Device.headset)
        device.raise(.configuration, on: Device.headset)
        device.drainEvents(rounds: 20)
        XCTAssertGreaterThan(reports.total, 0)
        XCTAssertLessThanOrEqual(reports.total, 2)
    }

    /// Frames the device left out: the audio behind them keeps its own time.
    func testAGapOfTheDeviceEndsTheBlock() throws {
        let device = ScriptedInputHAL()
        let log = TapLog()
        let session = try device.startedSession(log: log)
        defer { session.teardown() }
        device.callBack(frames: 2000, hostTime: 1000)
        device.callBack(frames: 4800, hostTime: 9000, skipping: 4800)
        XCTAssertTrue(log.wait(for: 2))
        XCTAssertEqual(log.entries.map(\.frames), [2000, 4800])
        XCTAssertEqual(log.entries.map(\.hostTime), [1000, 9000])
    }
}

// MARK: - A default input that is going away

extension MicInputSessionTests {
    /// The headset that was the default was switched off and the system has not
    /// moved on. An error is retried; opened, it would cost a restart more.
    func testADefaultThatIsNotAliveIsNotOpened() {
        let device = ScriptedInputHAL()
        device.setDefaultInput(Device.headset)
        device.switchOff(Device.headset)
        XCTAssertThrowsError(try device.startedSession()) { error in
            guard case MicCaptureError.noInputDevice = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(device.calls, [])
    }

    func testADefaultThatIsNotAliveIsWaitedOut() throws {
        let device = ScriptedInputHAL()
        device.setDefaultInput(Device.headset)
        device.switchOff(Device.headset)
        device.whileWaiting { device.setDefaultInput(Device.builtIn) }
        let session = try device.startedSession()
        defer { session.teardown() }
        XCTAssertEqual(session.boundInputDevice?.uid, "uid-\(Device.builtIn)")
    }

    /// While the default moves on from a headset that died, the system names
    /// no default input at all for a moment.
    func testAMomentWithoutADefaultIsWaitedOut() throws {
        let device = ScriptedInputHAL()
        device.setDefaultInput(nil)
        device.whileWaiting { device.setDefaultInput(Device.builtIn) }
        let session = try device.startedSession()
        defer { session.teardown() }
        XCTAssertEqual(session.boundInputDevice?.uid, "uid-\(Device.builtIn)")
    }

    func testADefaultThatMovesInTheLastWaitIsTaken() throws {
        let device = ScriptedInputHAL()
        device.setDefaultInput(Device.headset)
        device.switchOff(Device.headset)
        let waits = TestCounter()
        device.whileWaiting {
            waits.increment()
            if waits.total == 10 { device.setDefaultInput(Device.builtIn) }
        }
        let session = try device.startedSession()
        defer { session.teardown() }
        XCTAssertEqual(session.boundInputDevice?.uid, "uid-\(Device.builtIn)")
    }
}
