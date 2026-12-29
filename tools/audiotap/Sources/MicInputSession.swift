@preconcurrency import AVFoundation
import CMicInput
import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicInputSession")

/// The microphone, read by a plain IO proc on the input device itself.
///
/// The recorder used to read it through `AVAudioEngine`, whose input unit
/// binds itself to a private aggregate around the default devices and answers
/// device changes on a queue of its own. Bringing an engine up and freeing one
/// could both block for good on that queue, an engine kept alive to avoid the
/// second held a Bluetooth headset in its call profile, and pinning another
/// microphone did not keep a headset that was the default input out of it. An
/// IO proc has none of those parts: it opens the one device it is put on, and
/// everything it shares with its callbacks belongs to this type.
///
/// Not an input-only AUHAL unit either: that adds a layer with property
/// listeners and locks of its own in front of the same IO proc, and what it
/// offers for it, sample format conversion and a channel map, the capture does
/// itself (`MicConverterFactory`, `MicChannelMap`).
///
/// One session is one opened input. The order of a teardown:
/// 1. `MicInputGateClose`: no callback, running or late, touches the ring from
///    here on. No HAL call, see `CMicInput.h` for the argument.
/// 2. The worker ends, in `finish` after it handed on what was captured; no
///    tap block starts from here on, and one that runs is waited for, but not
///    for longer than `teardownTimeout`.
/// 3. On a thread of its own, the HAL is told: stop, destroy, and only then
///    listeners off, so the microphone is off whatever those do. A HAL that
///    is stuck costs that thread, not the main queue or the shared pool, and
///    nothing it may still call has been freed.
///
/// Unchecked: `hardwareFormat`, `installTap` and `start` run in one attempt on
/// the restart queue, and the session is handed to the main queue only after
/// they returned, or torn down by that attempt. What the listener reaches is
/// behind `shared`; `onConfigurationChange` and `changePending` are main queue
/// only.
final class MicInputSession: MicEngineSessionProviding, @unchecked Sendable {
    /// How long a teardown waits for a callback to leave (microseconds, unless
    /// its thread is held off) and for a tap block to end (a file write).
    static let teardownTimeout: TimeInterval = 1
    /// Seconds of audio the ring holds while the worker is held up.
    private static let ringSeconds = 2.0

    /// An IO proc on its device and everything that ends with it.
    private struct Opened {
        let device: AudioDeviceID
        let isPinned: Bool
        let gate: OpaquePointer
        let worker: MicInputWorker
        var procID: AudioDeviceIOProcID?
        var stopObserving: (@Sendable () -> Void)?
        var stoppedAbnormally = false
        /// The worker is suspended: the device is not what it was opened as.
        var isHeldBack = false
    }

    let followsSystemDefaultInput = true
    private(set) var pinOutcome: MicDevicePinOutcome = .notRequested

    private let hal: MicInputHAL
    /// Reads the device again after an event, off the HAL's own thread.
    private let events: DispatchQueue
    /// The device and what it delivered when the format was read.
    private var atStart: MicEngineConfiguration?
    private var pinnedUID: String?
    private var format: AVAudioFormat?
    private var block: AVAudioNodeTapBlock?
    private let shared = OSAllocatedUnfairLock<Opened?>(uncheckedState: nil)

    /// A change that came before anyone asked is reported when they do: the
    /// device can change between `start` and the adoption, and the engine's
    /// notification was lost there. So can the system default input, whose
    /// listener the handler does not have yet, or ignores, during a bring-up.
    var onConfigurationChange: (@Sendable () -> Void)? {
        didSet {
            guard onConfigurationChange != nil else { return }
            events.async { [weak self] in self?.judgeDefault() }
            guard changePending else { return }
            DispatchQueue.main.async { [weak self] in self?.reportChange() }
        }
    }

    private var changePending = false
    /// Whether a change found by a look nobody but `configurationChangeReading`
    /// asked for was reported since the last event. `events` only.
    private var reportedUnasked = false

    init(
        hal: MicInputHAL = .system,
        events: DispatchQueue = DispatchQueue(label: "com.meetingtranscriber.audiotap.mic-events", qos: .userInitiated),
    ) {
        self.events = events
        self.hal = hal
    }

    deinit {
        teardown()
    }

    // MARK: - Bring-up

    func hardwareFormat(deviceUID: String?) throws -> AVAudioFormat {
        let configuration = try chooseDevice(uid: deviceUID)
        if let line = pinOutcome.logLine {
            // No device UID in it, see `logLine`.
            logger.log(level: pinOutcome.level, "\(line, privacy: .public)")
        }
        guard MicInputFormat.isFloat(configuration) else { throw MicInputError.unsupportedSampleFormat }
        guard let format = MicInputFormat.tapFormat(
            sampleRate: configuration.sampleRate, channelCount: configuration.channelCount,
            layoutTag: hal.inputLayoutTag(configuration.deviceID),
        ) else {
            throw MicCaptureError.invalidHardwareFormat(
                sampleRate: configuration.sampleRate, channelCount: configuration.channelCount,
            )
        }
        atStart = configuration
        self.format = format
        return format
    }

    /// The configured microphone, or the system default without one, when it
    /// is not there, or when it cannot be recorded from: a first start that
    /// failed on it would leave the call without a microphone track.
    private func chooseDevice(uid: String?) throws -> MicEngineConfiguration {
        pinOutcome = .notRequested
        if let uid {
            let device = hal.deviceForUID(uid)
            if device == kAudioObjectUnknown {
                pinOutcome = .unresolvedUID(uid)
            } else {
                let configuration = settledConfiguration(of: device)
                // A headset that was switched off resolves for a while longer.
                if let configuration, Self.canRecord(configuration), hal.isAlive(device) {
                    pinOutcome = .set(uid: uid, requested: device, status: noErr, actual: device)
                    pinnedUID = uid
                    return configuration
                }
                pinOutcome = .set(
                    uid: uid, requested: device, status: kAudioHardwareUnsupportedOperationError, actual: nil,
                )
            }
        }
        guard let device = liveDefaultInput() else { throw MicCaptureError.noInputDevice }
        guard let configuration = settledConfiguration(of: device) else {
            throw MicCaptureError.invalidHardwareFormat(sampleRate: 0, channelCount: 0)
        }
        return configuration
    }

    private static func canRecord(_ configuration: MicEngineConfiguration) -> Bool {
        configuration.sampleRate > 0 && configuration.channelCount > 0 && MicInputFormat.isFloat(configuration)
    }

    /// Whether `chooseDevice` would take the microphone with this UID now.
    static func isReady(uid: String, hal: MicInputHAL = .system) -> Bool {
        let device = hal.deviceForUID(uid)
        guard device != kAudioObjectUnknown, hal.isAlive(device), let configuration = hal.configuration(device)
        else { return false }
        return canRecord(configuration)
    }

    /// The system default input. A headset that was just switched off can still
    /// be it, and opened, it would only cost another restart; as the default
    /// moves on there is none at all for a moment. Waits about a second for
    /// one, because a first start has no retry.
    private func liveDefaultInput() -> AudioDeviceID? {
        for pausesLeft in (0 ... 10).reversed() {
            if let device = hal.defaultInputDevice(), hal.isAlive(device) { return device }
            if pausesLeft > 0 { hal.pause() }
        }
        return nil
    }

    /// The device's configuration, waiting about a second for one in the
    /// middle of a change, which answers nothing or a rate of 0.
    private func settledConfiguration(of device: AudioDeviceID) -> MicEngineConfiguration? {
        for _ in 0 ..< 10 {
            if let configuration = hal.configuration(device), configuration.sampleRate > 0 { return configuration }
            hal.pause()
        }
        return hal.configuration(device)
    }

    /// Refuses any format but the one `hardwareFormat` answered: nothing here
    /// converts, so a block expecting another would get wrong audio.
    func installTap(format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) throws {
        guard format == self.format else {
            throw AudioTapInstallError.installFailed("the tap format is not the microphone's")
        }
        self.block = block
    }

    func start() throws {
        do {
            try open()
        } catch {
            // Which microphone it was that did not open is still to be told.
            let pinOutcome = pinOutcome
            teardown()
            self.pinOutcome = pinOutcome
            throw error
        }
        // Whatever moved between the format's read and the listeners. On the
        // events' queue, so an older reading never overrules a newer one.
        events.sync { judge() }
    }

    private func open() throws {
        guard let atStart, let format, let block else { throw MicInputError.notPrepared }
        guard let ring = MicInputRingCreate(
            atStart.channelCount, UInt32(atStart.sampleRate * Self.ringSeconds),
        ) else { throw MicInputError.outOfMemory }
        guard let gate = MicInputGateCreate(ring) else {
            MicInputRingDestroy(ring)
            throw MicInputError.outOfMemory
        }
        let device = atStart.deviceID
        let worker = MicInputWorker(ring: ring, format: format, block: block)
        // In place before each call, so a teardown finds what the call left.
        shared.withLockUnchecked { $0 = Opened(device: device, isPinned: pinnedUID != nil, gate: gate, worker: worker) }

        let (status, procID) = hal.createIOProc(device, MicInputGateReference(gate: gate))
        guard status == noErr, let procID else {
            throw MicInputError.callFailed("AudioDeviceCreateIOProcID", status)
        }
        shared.withLockUnchecked { $0?.procID = procID }

        let outputStreams = hal.outputStreamCount(device)
        if outputStreams > 0 {
            let status = hal.disableOutputStreams(device, procID, outputStreams)
            if status != noErr {
                // Only a cost: the device's output side runs, playing silence.
                logger.info("Mic: the device's output streams stay on (\(status, privacy: .public))")
            }
        }
        // Before the start, so nothing the start causes goes unnoticed.
        let stopObserving = hal.observe(device) { [weak self] event in
            self?.events.async { [weak self] in
                self?.reportedUnasked = false
                self?.judge(event)
            }
        }
        shared.withLockUnchecked { $0?.stopObserving = stopObserving }

        let started = hal.start(device, procID)
        guard started == noErr else { throw MicInputError.callFailed("AudioDeviceStart", started) }
    }

    // MARK: - Changes of the running device

    /// Compare the device with what it was opened as. While they differ
    /// nothing is delivered, because the capture's converter was built for
    /// the old format, and the handler is asked to restart. A device that went
    /// back meanwhile delivers again, and the handler keeps it if it is pinned;
    /// it always restarts an unpinned one.
    private func judge(_ event: MicInputDeviceEvent = .configuration) {
        let device = shared.withLockUnchecked { opened -> AudioDeviceID? in
            if event == .stoppedAbnormally { opened?.stoppedAbnormally = true }
            return opened?.device
        }
        guard let device else { return }
        let unchanged = hal.isAlive(device) && hal.configuration(device) == atStart
        let moved = shared.withLockUnchecked { opened -> Bool in
            guard let current = opened else { return false }
            let moved = current.stoppedAbnormally || !unchanged
            current.worker.setSuspended(moved)
            opened?.isHeldBack = moved
            return moved
        }
        guard moved else { return }
        postChange()
    }

    /// Whether the device's audio is thrown away at the moment because it is not
    /// what it was opened as. From any thread, without the main queue, where
    /// `onConfigurationChange` arrives and which can be busy for seconds.
    var isHoldingAudioBack: Bool {
        shared.withLockUnchecked { $0?.isHeldBack ?? false }
    }

    /// Whether the default input is still the device the format was read from,
    /// as it was then; also after a failed `start`. Asks the HAL.
    func defaultInputIsAsRead() -> Bool {
        guard let atStart, hal.defaultInputDevice() == atStart.deviceID else { return false }
        return hal.isAlive(atStart.deviceID) && hal.configuration(atStart.deviceID) == atStart
    }

    /// Judge again for a reading that found the device as it was opened. A
    /// device that is not so any more is reported once per event: more often,
    /// one that comes and goes would send reading and judgement round in
    /// circles. What stays suspended then, the progress watchdog restarts.
    private func judgeAgain() {
        guard !reportedUnasked else { return }
        reportedUnasked = true
        judge()
    }

    /// Whether the default input an unpinned microphone was opened on is still
    /// the default. Its audio is good meanwhile, so it goes on being delivered.
    private func judgeDefault() {
        let unpinned = shared.withLockUnchecked { opened in opened.flatMap { $0.isPinned ? nil : $0.device } }
        guard let unpinned, let now = hal.defaultInputDevice(), now != unpinned else { return }
        logger.info("Mic: the default input changed while the microphone was starting")
        postChange()
    }

    private func postChange() {
        DispatchQueue.main.async { [weak self] in
            self?.changePending = true
            self?.reportChange()
        }
    }

    /// Main queue.
    private func reportChange() {
        guard changePending, let onConfigurationChange, shared.withLockUnchecked({ $0 != nil }) else { return }
        changePending = false
        onConfigurationChange()
    }

    func configurationChangeReading() -> MicConfigurationChangeReading? {
        guard let pinnedUID, let atStart,
              let stopped = shared.withLockUnchecked({ $0?.stoppedAbnormally }),
              let now = hal.configuration(atStart.deviceID) else { return nil }
        let alive = hal.isAlive(atStart.deviceID)
        // The device did not answer when it was judged, and no event says that
        // it does again. Not lifted here: an event may have come since `now`.
        if alive, !stopped, now == atStart {
            events.async { [weak self] in self?.judgeAgain() }
        }
        return MicConfigurationChangeReading(
            atStart: atStart, now: now, isRunning: !stopped && hal.isRunning(atStart.deviceID),
            pinnedDevicePresent: alive && hal.deviceForUID(pinnedUID) == atStart.deviceID,
        )
    }

    func isOnDefaultInput() -> Bool {
        let device = shared.withLockUnchecked { opened in
            opened.flatMap { $0.isPinned || $0.stoppedAbnormally ? nil : $0.device }
        }
        guard let device, hal.defaultInputDevice() == device else { return false }
        return hal.isAlive(device) && hal.configuration(device) == atStart
    }

    /// The device the IO proc is on, pinned or not.
    var boundInputDevice: MicInputDevice? {
        atStart.map { hal.describe($0.deviceID) }
    }

    // MARK: - Teardown

    func takeNoMore() {
        // Under the lock a device change is judged under, so it comes before or after both.
        shared.withLockUnchecked { opened in
            guard let opened else { return }
            _ = MicInputGateClose(opened.gate, 0)
            opened.worker.keepWhatWaits()
        }
    }

    /// See the type's comment for the order. Any number of calls.
    func teardown() {
        close(finishing: false)
    }

    func finish() -> DispatchGroup? {
        close(finishing: true)
    }

    /// Returns what the worker leaves when it is through, nil if it is.
    @discardableResult
    private func close(finishing: Bool) -> DispatchGroup? {
        let opened = shared.withLockUnchecked { opened -> Opened? in
            defer { opened = nil }
            return opened
        }
        pinOutcome = .notRequested
        pinnedUID = nil
        block = nil
        guard let opened else { return nil }

        let callbacksAreOver = MicInputGateClose(opened.gate, UInt64(Self.teardownTimeout * 1e9))
        if !callbacksAreOver {
            logger.error("Mic: a device callback did not end; leaving its buffer allocated")
        }
        let ended = opened.worker.close(
            callbacksAreOver: callbacksAreOver, finishing: finishing, timeout: Self.teardownTimeout,
        )
        if !ended {
            logger.error("Mic: the last audio is still being written; not waiting for it any longer")
        }
        release(opened)
        return ended ? nil : opened.worker.ended
    }

    /// Give the input back. Captures no session, which may be on its way out.
    private func release(_ opened: Opened) {
        let (hal, device, procID, stopObserving) = (hal, opened.device, opened.procID, opened.stopObserving)
        let thread = Thread {
            defer { stopObserving?() }
            guard let procID else { return }
            let stopped = hal.stop(device, procID)
            let destroyed = hal.destroyIOProc(device, procID)
            // Expected of a device that is gone.
            if stopped != noErr || destroyed != noErr {
                logger.info(
                    "Mic: releasing the input answered \(stopped, privacy: .public) and \(destroyed, privacy: .public)",
                )
            }
        }
        thread.name = "com.meetingtranscriber.audiotap.mic-release"
        thread.qualityOfService = .userInitiated
        thread.start()
    }
}
