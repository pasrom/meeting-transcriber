@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicEngineSession")

/// Everything in the microphone path that touches `AVAudioEngine` or CoreAudio,
/// behind a protocol so the rest of `MicCaptureHandler` can be tested without
/// audio hardware.
///
/// Two reasons this seam exists, and only the second one is about tests:
///
/// 1. A session is exactly one engine's lifetime. A restart after a device
///    change discards the old session and builds a new one, which is what the
///    code already did by replacing the `AVAudioEngine` instance; naming it
///    makes the boundary explicit.
/// 2. The bring-up calls can block forever: `hardwareFormat`, `installTap` and
///    `start`. `hardwareFormat` is the one that wedged in issue #588. On a fresh
///    engine it loops inside AVFAudio when the default-device aggregate still
///    references a Bluetooth device that just vanished, and it cannot be
///    cancelled. Isolating those calls lets a test substitute a session that
///    blocks on demand, and lets the handler reason about "an attempt may be
///    stuck in here" in one place.
///
///    `teardown` is deliberately NOT in that class, and that assumption is
///    load-bearing: it runs on the main queue, exactly as `stop()` always has,
///    against an engine whose IO unit is already built, so it does not take the
///    path that loops. If it could block forever, running it on main would
///    reintroduce the freeze this whole design exists to prevent.
///
/// The CI runner has no input device at all, so no test may ever construct a
/// real session. That is a hard constraint, not a preference: reading
/// `AVAudioEngine.inputNode` on an input-less host raises an uncatchable
/// NSException.
protocol MicEngineSessionProviding: AnyObject {
    /// Whether the handler driving this session should follow the system's
    /// default-input-device changes, through a real CoreAudio listener. True
    /// only for the real session: one a test stands in for must not hear the
    /// host's device changes, or one would restart it under the test's feet.
    ///
    /// A requirement with no default on purpose, so every conformer, a wrapper
    /// around the real session included, has to answer it. A default, or a
    /// type check in the handler, would let a new session type silently stop
    /// a real recording from following a headset being plugged or pulled.
    var followsSystemDefaultInput: Bool { get }

    /// Called on the main queue when the running session's device or format
    /// may no longer be what it was started for. Set by the handler once it
    /// adopted the session and cleared before it lets go of it; main queue
    /// only, like `teardown`. No default, so no conformer can forget to
    /// report.
    var onConfigurationChange: (@Sendable () -> Void)? { get set }

    /// Bring the engine up far enough to report the live hardware format,
    /// pinning `deviceUID` when one is given and still present.
    ///
    /// This is the call that can wedge. Everything after it is cheap.
    func hardwareFormat(deviceUID: String?) throws -> AVAudioFormat

    /// The microphone this recording is coming from, as of the last
    /// `hardwareFormat`. Nil before then, and when no device could be
    /// identified at all.
    ///
    /// The diagnostics need it from here rather than from
    /// `kAudioHardwarePropertyDefaultInputDevice`, because a pinned device and
    /// the system default are not the same microphone and the log named the
    /// wrong one (issue #724). What it is *not* is the raw device the unit is
    /// bound to: see the implementation for why that answer is unusable when
    /// nothing is pinned.
    var boundInputDevice: MicInputDevice? { get }

    /// What came of the last `hardwareFormat`'s device pin; the handler
    /// records a pin that did not take in the capture event log.
    var pinOutcome: MicDevicePinOutcome { get }

    /// Attach the capture tap. Raises from AVFAudio are bridged to throws.
    func installTap(format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) throws

    /// `prepare()` + `start()`.
    func start() throws

    /// Remove the tap if one was installed, stop and reset the engine.
    func teardown()

    /// The recording ends now, and `finish` follows, maybe much later: nothing
    /// the device delivers from here on reaches the tap block, what it delivered
    /// before still does, also when the device changes meanwhile. Does not touch the device and waits for nothing. Does
    /// nothing by default.
    func takeNoMore()

    /// `teardown` for the end of a recording: what was captured and has not
    /// reached the tap block yet still does. Returns nil when it all did, within the
    /// time a `teardown` takes at most. Otherwise the rest follows, and the group
    /// is empty after it. The same as `teardown` for a session that holds
    /// nothing back.
    func finish() -> DispatchGroup?

    /// What an engine configuration change finds on this engine, for
    /// `MicConfigurationChangePolicy`; nil when no pin was confirmed or the
    /// unit could not be read. Main queue, like `teardown`.
    func configurationChangeReading() -> MicConfigurationChangeReading?

    /// Whether this input follows the system default input and is, unchanged,
    /// on the device that is the default now. Main queue.
    func isOnDefaultInput() -> Bool
}

extension MicEngineSessionProviding {
    func takeNoMore() {}

    func finish() -> DispatchGroup? {
        teardown()
        return nil
    }

    /// A session that does not track its device reports nothing, which the
    /// diagnostics render exactly as CoreAudio declining to answer, and which
    /// never matches `MicRawArrayDetector`. Only the real session can know, so
    /// a fake that is about something else does not have to care.
    var boundInputDevice: MicInputDevice? {
        nil
    }

    /// A session that pins nothing has nothing to report.
    var pinOutcome: MicDevicePinOutcome {
        .notRequested
    }

    /// The engine sits on an aggregate that does not say which device is
    /// beneath it.
    func isOnDefaultInput() -> Bool {
        false
    }

    /// A session that cannot read its unit restarts on every configuration
    /// change.
    func configurationChangeReading() -> MicConfigurationChangeReading? {
        nil
    }
}

/// The real implementation, wrapping one `AVAudioEngine`.
final class MicEngineSession: MicEngineSessionProviding {
    let followsSystemDefaultInput = true
    private var engine = AVAudioEngine()
    private let removeInputTap: (AVAudioEngine) -> Void

    private(set) var tapInstalled = false

    /// What came of the last `hardwareFormat`'s device pin, including what the
    /// unit answered afterwards. Both the log line and `boundInputDevice` are
    /// derived from it, so they cannot disagree.
    ///
    /// The unit read it carries is taken eagerly, in `hardwareFormat`, even
    /// though only the diagnostics and the raw-array check consume it, and only
    /// on some starts. That costs one property read per engine start. (The
    /// device's description, its UID, name, transport and volume, is still read
    /// by `boundInputDevice` when asked, and with nothing pinned it follows the
    /// system default as of that moment.) Reading the unit inside the getter
    /// instead would have the getter reach back into the engine at a time
    /// nothing here controls, including after `teardown` has stopped and reset
    /// it, and one cheap read on a unit that is known to be up buys that
    /// question away.
    private(set) var pinOutcome: MicDevicePinOutcome = .notRequested

    /// The input unit and its configuration once a pin was confirmed; nil
    /// otherwise and after `teardown`. The unit is kept so a configuration
    /// change is answered without going back through `engine.inputNode`, the
    /// getter that can wedge (issue #588); it lives as long as `engine`.
    private var pinned: (uid: String, unit: AudioUnit, atStart: MicEngineConfiguration)?

    /// The engine's `AVAudioEngineConfigurationChange` notification, observed
    /// only while a callback is set.
    var onConfigurationChange: (@Sendable () -> Void)? {
        didSet {
            if let configChangeObserver { NotificationCenter.default.removeObserver(configChangeObserver) }
            configChangeObserver = onConfigurationChange.map { report in
                NotificationCenter.default.addObserver(
                    forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main,
                ) { _ in report() }
            }
        }
    }

    private var configChangeObserver: (any NSObjectProtocol)?

    /// The pinned device when the pin took, the system default input otherwise.
    ///
    /// Deliberately not "whatever device the unit reports". Measured on macOS
    /// 26: with nothing pinned, `AVAudioEngine` does not bind its input unit to
    /// the microphone at all but to a private aggregate of its own, named
    /// `CADefaultDeviceAggregate-<n>-0`, which follows the system default
    /// input. Naming that aggregate answers nothing a reader can act on, and
    /// the question these diagnostics exist for is exactly "built-in or
    /// headset". So when nothing was pinned, or a pin did not take, the honest
    /// answer is the device the aggregate is following, which is what this used
    /// to report and what it still reports there.
    var boundInputDevice: MicInputDevice? {
        pinOutcome
            .deviceToReport(systemDefault: Self.systemDefaultInputDeviceID())
            .map(Self.describe)
    }

    private static func describe(_ deviceID: AudioDeviceID) -> MicInputDevice {
        MicInputDevice(
            uid: readCFStringAudioProperty(deviceID, kAudioDevicePropertyDeviceUID),
            name: readCFStringAudioProperty(deviceID, kAudioObjectPropertyName),
            transportType: readDeviceTransportType(deviceID),
            inputVolume: readInputVolumeScalar(deviceID),
        )
    }

    private static func systemDefaultInputDeviceID() -> AudioDeviceID? {
        guard case let .value(deviceID) = defaultDeviceReading(
            selector: kAudioHardwarePropertyDefaultInputDevice,
        ), deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    init(removeInputTap: @escaping (AVAudioEngine) -> Void = { $0.inputNode.removeTap(onBus: 0) }) {
        self.removeInputTap = removeInputTap
    }

    deinit {
        if let configChangeObserver { NotificationCenter.default.removeObserver(configChangeObserver) }
    }

    func hardwareFormat(deviceUID: String?) throws -> AVAudioFormat {
        // No input device at all (a Mac mini without a mic, a CI runner):
        // reading `inputNode` would raise an uncatchable NSException.
        guard AVCaptureDevice.default(for: .audio) != nil else {
            throw MicCaptureError.noInputDevice
        }

        let inputNode = engine.inputNode

        pinOutcome = pin(deviceUID: deviceUID, on: inputNode)
        if pinOutcome.isConfirmed, let uid = deviceUID, let unit = inputNode.audioUnit,
           let atStart = Self.configuration(of: unit) {
            pinned = (uid, unit, atStart)
        }
        if let line = pinOutcome.logLine {
            // A pin that was refused, or accepted and then not adopted, means
            // the recording is running on a microphone the user did not choose.
            // That is a finding, not a note, and it used to be logged as a
            // success either way. The level comes from the outcome so the three
            // ordinary-to-serious steps stay where they are decided and tested.
            //
            // Public is safe only because `logLine` carries no device UID: this
            // line is unconditional and lands in the exported diagnostics. See
            // the note on `logLine`.
            logger.log(level: pinOutcome.level, "\(line, privacy: .public)")
        }

        // After an accepted pin, `outputFormat` still answers the previous
        // device's format and a tap built from it never delivers (issue #724,
        // see `wasAccepted`). Unpinned, the read is the one it always was.
        return pinOutcome.wasAccepted
            ? inputNode.inputFormat(forBus: 0)
            : inputNode.outputFormat(forBus: 0)
    }

    /// Point the unit at the configured device, then ask the unit where it
    /// actually is. Asking is the point: `AudioUnitSetProperty` returning
    /// `noErr` says the call was accepted, not that the unit moved, and this is
    /// the one place that difference can still be seen.
    private func pin(deviceUID: String?, on inputNode: AVAudioInputNode) -> MicDevicePinOutcome {
        guard let uid = deviceUID else { return .notRequested }
        var deviceID = deviceIDForUID(uid)
        guard deviceID != kAudioObjectUnknown else { return .unresolvedUID(uid) }
        let audioUnit = inputNode.audioUnit! // swiftlint:disable:this force_unwrapping
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0,
            &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size),
        )
        return .set(
            uid: uid, requested: deviceID, status: status,
            actual: Self.currentDeviceID(of: audioUnit),
        )
    }

    /// The device the unit is currently on. Optional rather than force-unwrapped
    /// because a diagnostic must never be the thing that crashes a recording.
    private static func currentDeviceID(of audioUnit: AudioUnit) -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0,
            &deviceID, &size,
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    /// The device the unit is on and the hardware-side format of its input
    /// element, read straight from the unit (the side
    /// `inputNode.inputFormat(forBus: 0)` reports, without the engine; the
    /// node's output side goes stale after a pin, issue #724). Start and
    /// change are read the same way so they compare like with like.
    private static func configuration(of unit: AudioUnit) -> MicEngineConfiguration? {
        guard let deviceID = currentDeviceID(of: unit) else { return nil }
        var format = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
            &format, &formatSize,
        ) == noErr else { return nil }

        return MicEngineConfiguration(
            deviceID: deviceID, sampleRate: format.mSampleRate, channelCount: format.mChannelsPerFrame,
            formatID: format.mFormatID, formatFlags: format.mFormatFlags, bitsPerChannel: format.mBitsPerChannel,
        )
    }

    func configurationChangeReading() -> MicConfigurationChangeReading? {
        guard let pinned, let now = Self.configuration(of: pinned.unit) else { return nil }
        return MicConfigurationChangeReading(
            atStart: pinned.atStart, now: now, isRunning: engine.isRunning,
            pinnedDevicePresent: deviceIDForUID(pinned.uid) == pinned.atStart.deviceID,
        )
    }

    func installTap(format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) throws {
        do {
            try engine.inputNode.safeInstallTap(onBus: 0, bufferSize: 4096, format: format, block: block)
        } catch {
            logger.error("Mic: installTap failed (\(error.logText, privacy: .public)) — restart will retry")
            throw error
        }
        // inputNode accessed and a tap attached: teardown must remove it even if
        // start() throws afterwards.
        tapInstalled = true
    }

    func start() throws {
        engine.prepare()
        try engine.start()
    }

    func teardown() {
        // Skip the inputNode teardown when no tap was installed — the getter
        // raises an uncatchable NSException on an input-less host.
        if tapInstalled {
            removeInputTap(engine)
            tapInstalled = false
        }
        engine.stop()
        engine.reset()
        // A session is one engine's lifetime, so the device it was on stops
        // being an answer here rather than becoming a stale one.
        pinOutcome = .notRequested
        pinned = nil

        // Hold a strong reference to the engine for a grace period so any
        // in-flight `AVAudioIOUnit::IOUnitPropertyListener` blocks that
        // AVFoundation queued on a libdispatch worker fire against a live
        // object. Without this hold, dropping the last reference races those
        // blocks and crashes with EXC_BAD_ACCESS in `objc_msgSend` on the freed
        // engine.
        let retained = engine
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            _ = retained
        }
    }
}
