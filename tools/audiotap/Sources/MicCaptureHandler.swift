@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// Records microphone audio to a WAV file, through a `MicInputSession`.
/// Monitors for device changes via CoreAudio property listener (default input device)
/// and the session's report of a change to the device in use (rate, format, loss).
/// A handler a test builds on a stand-in session does not follow the system
/// default input, so the host's device changes cannot restart it.
/// Automatically restarts the engine on device switch, preserving the selected device
/// when still available or falling back to system default with a warning.
///
/// Public API (`start`/`stop`/`currentLevelDBFS`) is called from the main actor.
///
/// Mutable state is split by owner. `session` and the
/// retry counter are confined to the main queue: a restart attempt runs on
/// `restartQueue`, builds a candidate session from locals, and publishes nothing
/// until the main queue adopts it with the arbiter's approval, so a stop and an
/// adoption are totally ordered rather than racing. `outputFile` is created in
/// `startEngine` on `restartQueue` (first start and every attempt), only when
/// `mayCreateOutputFile` allows it; it is let go of by the stop alone, also after
/// a give-up (`+Stop`), but for a stale attempt that created it, and only behind
/// the last buffer the stop still has to write. Per-buffer level state is guarded by `LevelPublisher`. `@unchecked Sendable` reflects
/// that this discipline isn't expressible to the compiler.
public class MicCaptureHandler: @unchecked Sendable {
    /// Builds a fresh engine session. Injectable so tests can supply one that
    /// never touches audio hardware (the CI runner has no input device) and can
    /// be made to block on demand, which is how the issue #588 wedge is
    /// exercised without a Bluetooth headset.
    let sessionFactory: () -> any MicEngineSessionProviding
    var session: any MicEngineSessionProviding
    /// `internal` (not `private`) so the cross-file `+Timeline` extension can
    /// write gap-fill silence to it.
    ///
    /// Lock-backed because three threads touch it: it is created on the restart
    /// queue, which runs `startEngine`, nilled by the stop's closing queue
    /// (and on the restart queue by a stale attempt), and read by
    /// the render-thread tap block for every buffer. As a plain stored property
    /// that is a load racing a store-and-release. The getter hands out a strong
    /// reference and the write then happens outside the lock, so a buffer
    /// already in flight finishes against a live object instead of one the main
    /// queue just dropped.
    var outputFile: AVAudioFile? {
        get {
            outputFileLock.lock()
            defer { outputFileLock.unlock() }
            return storedOutputFile
        }
        set {
            // The old one is let go of outside the lock: that writes its header.
            _ = outputFileLock.withLock {
                defer { storedOutputFile = newValue }
                return storedOutputFile
            }
        }
    }

    private let outputFileLock = NSLock()
    private var storedOutputFile: AVAudioFile?
    /// Nil for a live-only capture, which feeds the live sink and writes no file.
    let outputURL: URL?
    private let debugLogging: Bool
    private let liveSink: LiveAudioSink?
    /// Whether a session on the built-in mic's raw array gets the makeup gain
    /// (`MicRawArrayGain`, issue #1090). Read when a session starts.
    let boostsQuietBuiltInMic: Bool
    // Debug fault injection (issues #379, #724/#706 repros): nil in
    // production. An e2e build's composition root injects one
    // (`LiveCaptureSession`, gated by #if E2E_FAULT_INJECTION). `internal`
    // only for the `+DebugFault` extension.
    let debugFault: DebugTapFault?
    /// Bounds a single restart attempt and decides what a late or superseded
    /// attempt is allowed to do (issue #588). Lock-guarded because the watchdog
    /// fires on main while the attempt runs on `restartQueue`, and the render
    /// thread reads the capture state per buffer.
    let arbiter = OSAllocatedUnfairLock(initialState: RestartArbiter())
    /// Lives here rather than on the engine session, so a mute survives a device
    /// restart. Lock-guarded because the toggle arrives on main while a tap
    /// block reads it.
    let muteSchedule = OSAllocatedUnfairLock(initialState: MicMuteSchedule())
    /// Whether this recording captured audio from the built-in mic's raw array
    /// (`MicRawArrayDetector`, issue #1090). Latched from a raw-array
    /// session's tap block, see `+ChannelDiagnostics`.
    let rawArrayLatch = OSAllocatedUnfairLock(initialState: false)
    /// Whether the adopted engine session is on the raw array; set at each adoption, cleared when it is torn down (`+ChannelDiagnostics`).
    let rawArrayCurrent = OSAllocatedUnfairLock(initialState: false)
    /// Where each raw-array session's gain starts, and what one earned.
    let rawArrayGains: MicRawArrayGainTracker

    /// Restart attempts run here, never on the main queue: the call that brings
    /// an engine up can block forever, and on the main queue that takes the whole
    /// app down with it rather than just the microphone track.
    let restartQueue = DispatchQueue(
        label: "com.meetingtranscriber.audiotap.mic-restart",
        qos: .userInitiated,
    )

    /// Called when the microphone track was abandoned, either because a restart
    /// attempt exceeded its deadline or because the retry budget ran out. The
    /// rest of the session keeps recording.
    public var onGiveUp: (() -> Void)?

    /// Called when the microphone went without audio for the whole budget and
    /// was released (issues #724, #706), with what the stall can say about
    /// itself. Main queue. See `+Progress`.
    public var onStall: ((MicStallDetails) -> Void)?
    /// Called when a microphone a device change brought back after a stall
    /// has delivered again. Main queue.
    public var onResume: (() -> Void)?

    var isRecording: Bool {
        arbiter.withLock { $0.isCapturing }
    }

    // Bounded retry for transient restart failures (issue #379): a device
    // change can briefly expose an invalid format; retry with exponential
    // backoff (CaptureRestartRetryPolicy) rather than dropping the recording.
    // Reset to 0 on a successful (re)start.
    var restartRetryCount = 0
    /// How long to wait before the next restart attempt, and when to stop. Both
    /// channels default to the same shared policy; injected only so a test can
    /// use a schedule that does not spend six seconds proving a give-up.
    let decideRetry: @Sendable (Int) -> CaptureRestartRetryAction
    /// Runs work on the main queue after a delay. Every timer of the restart
    /// path goes through it, so a test can drive the backoff and the attempt
    /// deadline on a manual clock instead of waiting them out.
    let scheduleOnMain: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    /// Seconds on a monotonic clock, for the progress watchdog. Injected for
    /// the same reason as `scheduleOnMain`.
    let clock: @Sendable () -> TimeInterval
    /// Waits at most the given seconds for the first start's block to end, and
    /// says whether it did; injected so a test can give up at a chosen moment.
    let awaitFirstStart: @Sendable (DispatchGroup, TimeInterval) -> Bool
    let startSeams = MicStartSeams()
    /// The capture event log and what the microphone last told it (issue #1108).
    let events: MicCaptureEvents
    /// What every write to the track happens under; see `TimelineBridgeGate`.
    let bridgeGate = TimelineBridgeGate()
    /// What a stop left to be written, see `closeFile`.
    var unfinishedTrack: UnfinishedTrack?
    /// Whether the capture is getting anywhere. Main queue only.
    var progress = MicProgressState()
    /// Removes the listeners for changes of the default input and of the list
    /// of devices, while there are any.
    private(set) var removeDeviceChangeListener: (@Sendable () -> Void)?
    /// Registers that listener with CoreAudio; see the registrar.
    let inputListenerRegistrar: DefaultInputListenerRegistrar
    /// Whether `start()` subscribes to the system's default-input-device
    /// changes. The session decides, see `followsSystemDefaultInput`. Read off
    /// the session rather than passed in, so no caller can hand in the real
    /// engine and forget to ask for the listener.
    var listensForInputDeviceChanges: Bool {
        session.followsSystemDefaultInput
    }

    var selectedDeviceUID: String?
    let deviceReturn = MicDeviceReturn()
    /// Wall-clock anchoring so a device-restart gap becomes silence in the WAV
    /// instead of an under-run (issue #379 follow-up — see `+Timeline`).
    /// `internal` for that cross-file extension; survives restarts (never reset).
    var timelineAnchor = TimelineAnchor(rate: Int(speechSampleRate))
    /// Set by the tap block, read while it runs, so lock-backed.
    private let firstFrameTicks = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    public private(set) var firstFrameTime: UInt64 {
        get { firstFrameTicks.withLock { $0 } }
        set { firstFrameTicks.withLock { $0 = newValue } }
    }

    /// Mach time `start()` began at.
    var captureStartTicks: UInt64 = 0
    /// Mach time the track was anchored at if it was restarted before its
    /// first buffer (see `+Timeline`), else 0. Becomes `firstFrameTime` once
    /// a buffer arrives, so the track's sample 0 and its reported start agree.
    var timelineOriginTicks: UInt64 = 0
    /// See `+Recovery` (issue #1092).
    let firstStartRecovery = MicFirstStartRecovery()

    // State for an injected DebugTapFault (above). Always compiled but inert
    // unless a fault was injected; see `+DebugFault`. `internal` only for that
    // extension.
    var debugFaultArmed = false
    var injectBadTapFormatOnce = false
    /// When the capture started on the handler's clock, for a withheld-buffers
    /// fault. Written once in `start()`, before any tap is installed.
    var debugFaultStartedAt: TimeInterval = 0

    private var debugRMS = DebugRMSReporter()
    private let levelPublisher = LevelPublisher()

    /// Mach time of the last buffer, for the progress watchdog.
    var lastBufferTicks: UInt64 {
        levelPublisher.lastBufferTicks
    }

    /// Returns the instantaneous mic level in dBFS, decayed to -120 if no buffer
    /// arrived in the last 0.5 seconds (e.g. device muted or unplugged) — without
    /// that, a stale reading would look like live audio.
    public var currentLevelDBFS: Double {
        levelPublisher.currentLevelDBFS
    }

    /// See `ChannelSignalAges`: the level alone folds "no buffers", "buffers of
    /// zeroes" and "a real but very quiet buffer" into one number.
    public var currentSignalAges: ChannelSignalAges {
        levelPublisher.currentSignalAges
    }

    public convenience init(
        outputURL: URL?,
        debugLogging: Bool = false,
        liveSink: LiveAudioSink? = nil,
        debugFault: DebugTapFault? = nil,
        boostsQuietBuiltInMic: Bool = true,
    ) {
        self.init(
            outputURL: outputURL,
            debugLogging: debugLogging,
            liveSink: liveSink,
            debugFault: debugFault,
            boostsQuietBuiltInMic: boostsQuietBuiltInMic,
            sessionFactory: MicInputSource.makeSession,
        )
    }

    /// Test seam. Deliberately not `public`: `MicEngineSessionProviding` stays
    /// internal, so the published API keeps exposing only the real input path
    /// while same-module tests can substitute a session that never touches audio
    /// hardware.
    init(
        outputURL: URL?,
        debugLogging: Bool = false,
        liveSink: LiveAudioSink? = nil,
        debugFault: DebugTapFault? = nil,
        boostsQuietBuiltInMic: Bool = true,
        rawArrayStartGains: [String: Float] = [:],
        sessionFactory: @escaping () -> any MicEngineSessionProviding,
        decideRetry: @escaping @Sendable (Int) -> CaptureRestartRetryAction
            = CaptureRestartRetryPolicy.decide,
        scheduleOnMain: @escaping @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
            = { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) },
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        awaitFirstStart: @escaping @Sendable (DispatchGroup, TimeInterval) -> Bool
            = { done, timeout in done.wait(timeout: .now() + timeout) == .success },
        inputListenerRegistrar: DefaultInputListenerRegistrar = .system,
        eventLog: CaptureEventLog = CaptureEventLog(),
    ) {
        self.inputListenerRegistrar = inputListenerRegistrar
        events = MicCaptureEvents(log: eventLog)
        self.clock = clock
        self.awaitFirstStart = awaitFirstStart
        self.decideRetry = decideRetry
        self.scheduleOnMain = scheduleOnMain
        self.outputURL = outputURL
        self.debugLogging = debugLogging
        self.liveSink = liveSink
        self.debugFault = debugFault
        self.boostsQuietBuiltInMic = boostsQuietBuiltInMic
        rawArrayGains = MicRawArrayGainTracker(startGains: rawArrayStartGains)
        self.sessionFactory = sessionFactory
        session = sessionFactory()
        eventLog.guardDeviceReads { [arbiter] in arbiter.withLock { $0.mayReadDeviceState } }
    }

    deinit {
        _ = stop(writesLate: false)
    }

    /// Brings up the first engine off the main queue under a deadline (see `+FirstStart`).
    /// Watch and observers are armed only once it was adopted; a timed-out one is left alone.
    public func start(deviceUID: String? = nil) throws {
        guard case let .launchAttempt(generation) = arbiter.withLock({ $0.handle(.firstStartRequested) }) else {
            // A second start(); no production caller makes one.
            logger.warning("Mic: start() on a capture that was already started, ignoring")
            return
        }
        selectedDeviceUID = deviceUID
        captureStartTicks = startSeams.hostTicks()
        noteDebugFaultStart()
        try bringUpFirstEngine(deviceUID: deviceUID, generation: generation)
        beginProgressWatch()
        installDeviceChangeListener()
        installConfigChangeObserver()
        watchForConfiguredDevice()
    }

    /// Validate the live hardware format and derive a tap format that MATCHES
    /// the node's actual channel count. Issue #379: a device change to a
    /// multi-channel input (e.g. 24 kHz/1ch → 44.1 kHz/2ch) crashed because the
    /// tap was hardcoded to 1 channel — installTapOnBus raises an NSException
    /// when the tap format's channel count differs from the freshly-negotiated
    /// node bus. Matching the node's channel count and downmixing to mono in
    /// the converter (see startEngine) avoids the mismatch at the source. The
    /// 0 Hz / 0-channel guard covers the transient where the device hasn't
    /// finished re-initialising; throwing lets the restart attempt retry.
    private func validatedTapFormat(for hwFormat: AVAudioFormat) throws -> AVAudioFormat {
        guard let tapFormat = TapFormatResolver.tapFormat(forHardware: hwFormat) else {
            throw MicCaptureError.invalidHardwareFormat(
                sampleRate: hwFormat.sampleRate, channelCount: hwFormat.channelCount,
            )
        }
        return tapFormat
    }

    // swiftlint:disable function_body_length
    /// Runs for the attempt `generation`; a stale one stops at its checks (see `ensureAttemptIsCurrent`).
    /// Whoever adopts the session applies its raw-array reading.
    @discardableResult
    func startEngine(
        deviceUID: String?, on session: any MicEngineSessionProviding, generation: Int,
        onOutputFileCreated: () -> Void = {},
    ) throws -> MicEngineStart {
        try ensureAttemptIsCurrent(generation)
        // The one call in here that can block forever (issue #588).
        let hwFormat = try session.hardwareFormat(deviceUID: deviceUID)
        recordPinOutcome(of: session, generation: generation)
        logger.info("Mic hardware format: \(hwFormat.sampleRate) Hz, \(hwFormat.channelCount)ch")

        let tapFormat = try validatedTapFormat(for: hwFormat)
        // Read once, and only when something uses it: the debug line names it,
        // and a channel-0 session needs its transport for the raw-array state
        // and its line (issue #1090). Without verbose logging, mono and stereo
        // starts never read it.
        let takesChannelZero = MicChannelMap.downmixMap(for: tapFormat) != nil
        let device = debugLogging || takesChannelZero ? session.boundInputDevice : nil
        let onRawArray = MicRawArrayDetector.matches(format: tapFormat, device: device)

        if debugLogging {
            // The microphone the session says this recording comes from, which
            // with a device configured is not the system default this line used
            // to name (issue #724).
            let line = micInputDeviceLogLine(
                device: device,
                tokens: eventLog,
                hardwareRate: hwFormat.sampleRate,
                hardwareChannels: hwFormat.channelCount,
            )
            logger.info("[debug] Mic input device: name=\(device?.name ?? "?", privacy: .private) \(line, privacy: .public)")
        }

        logger.info("Mic tap format: \(tapFormat.sampleRate) Hz, \(tapFormat.channelCount)ch")

        // Always 16kHz — WhisperKit target rate. `mayCreateOutputFile` is false
        // once the session was sealed by a give-up or a stop: a wedged attempt
        // that returns later must not recreate (and thereby truncate) the
        // recording that is in the file.
        let fileSampleRate = speechSampleRate
        if outputFile == nil, let outputURL, arbiter.withLock({ $0.mayCreateOutputFile }) {
            startSeams.beforeOutputFile()
            outputFile = try createOutputFile(at: outputURL)
            onOutputFileCreated()
            // A recovered first start owes the whole wait as silence; written
            // here, its first buffer's callback has only the rest to write.
            writePendingTimelineBridge(generation: generation)
        }

        // Locals, captured by value below. Sharing them across sessions loses
        // audio silently: a restart attempt rebuilds them for ITS format before
        // the arbiter has agreed to adopt it, while the previous session's tap
        // block is still installed and still delivering buffers in the old one.
        // Those buffers then go through a converter that does not match them and
        // are dropped without an error (issue #589).
        let resampleRatio = fileSampleRate / tapFormat.sampleRate
        var converter: AVAudioConverter?
        if let setup = MicConverterFactory.make(tapFormat: tapFormat, fileSampleRate: fileSampleRate) {
            converter = setup.converter
            if let channel = setup.selectedChannel {
                logger.info(
                    "Mic: layout has no usable implicit downmix — selecting channel \(channel) explicitly",
                )
            }
            logger.info(
                "Mic: converting \(Int(tapFormat.sampleRate))Hz/\(tapFormat.channelCount)ch → \(Int(fileSampleRate))Hz/1ch",
            )
        }
        // Per session, like the converter; it starts at a gain only one earned on this device.
        let rawArrayGain = onRawArray && boostsQuietBuiltInMic ? rawArrayGains.makeGain(device: device, sampleRate: fileSampleRate) : nil
        // Per session too, and only on the channel-0 path.
        let levelProbe = takesChannelZero ? channelZeroDiagnostics(
            tapFormat: tapFormat, device: device, rawArray: onRawArray, boost: rawArrayGain != nil,
        ) : nil
        let inputVolume = device?.inputVolume
        let deliveryMonitor = MicDeliveryMonitor(expectedRate: tapFormat.sampleRate)

        // Normally returns tapFormat unchanged; under an injected DebugTapFault
        // it returns an invalid format once to exercise the recovery path.
        let installFormat = resolveTapInstallFormat(default: tapFormat)
        // installTapOnBus raises an ObjC NSException for an invalid/incompatible
        // format (issue #379); Swift can't catch that. Build the tap block, then
        // install it through the ObjC shim so a raise becomes a recoverable throw.
        // swiftlint:disable closure_parameter_position closure_body_length
        let tapBlock: AVAudioNodeTapBlock = {
            [weak self] buffer, when in
            // swiftlint:enable closure_parameter_position closure_body_length
            guard let self else { return }
            // One writer at a time: the block of an input that was replaced can
            // still be in a write when the next one delivers. `self` outlives
            // the unlock, or a last reference let go of under the lock would
            // have `deinit` stop the capture and wait for the lock.
            let gate = self.bridgeGate
            gate.lock.lock()
            defer { withExtendedLifetime(self) { gate.lock.unlock() } }
            guard self.arbiter.withLock({ $0.takesAudio(of: generation) }),
                  !self.debugFaultWithholdsBuffer() else { return }
            if self.firstFrameTime == 0 {
                self.firstFrameTime = self.timelineOriginTicks != 0 ? self.timelineOriginTicks : self.startSeams.hostTicks()
            }
            self.accumulateDebugRMS(buffer: buffer)
            if let levels = levelProbe?.add(buffer), !levels.isEmpty {
                self.noteRawChannelLevels(levels, inputVolume: inputVolume, onRawArray: onRawArray)
            }
            // Once per buffer: a boosted session publishes the boosted level
            // below, and the raw one only on a path that never boosted.
            var levelPublished = rawArrayGain == nil
            if levelPublished { self.publishCurrentLevel() }
            defer { if !levelPublished { self.publishCurrentLevel() } }
            deliveryMonitor.observe(buffer: buffer, when: when, hasEnergy: self.debugRMS.lastBufferHadEnergy)
            self.maybeReportDebugRMS()
            // By when it was said, not by when it gets here. The level above is
            // the real one, so health checks still see a live microphone while
            // neither the file nor the live captions receive muted speech.
            let (stamp, latest) = self.captureSeconds(of: buffer, at: when)
            let capturedAt = stamp ?? latest
            let isMuted = self.muteSchedule.withLock { $0.isMuted(before: capturedAt + Self.seconds(of: buffer)) }
            let mutedThroughout = isMuted && stamp == nil
            guard let converter else {
                self.writeCaptured(buffer, before: when, capturedAt: capturedAt, mutedThroughout: mutedThroughout)
                return
            }
            let outputFrames = resampleOutputCapacity(inputFrames: buffer.frameLength, ratio: resampleRatio)
            guard let outputBuffer = AVAudioPCMBuffer(
                pcmFormat: converter.outputFormat,
                frameCapacity: outputFrames,
            ) else { return }
            var error: NSError?
            let feed = FeedOnce(buffer: buffer)
            converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                feed.next(outStatus)
            }
            if let error {
                logger.warning("Mic resample error: \(error.logText, privacy: .public)")
                return
            }
            // In float, before the 16-bit write and the mute: file, live sink and level get it.
            if let rawArrayGain {
                levelPublished = self.boostRawArray(outputBuffer, from: buffer, with: rawArrayGain, isMuted: isMuted)
            }
            self.writeCaptured(outputBuffer, before: when, capturedAt: capturedAt, mutedThroughout: mutedThroughout)
        }

        try ensureAttemptIsCurrent(generation)
        try session.installTap(format: installFormat, block: tapBlock)
        try ensureAttemptIsCurrent(generation)
        try session.start()
        logger.info("Mic recording started: \(self.outputURL?.lastPathComponent ?? "live only, no file")")

        armDebugFaultIfNeeded()
        return MicEngineStart(sampleRate: hwFormat.sampleRate, onRawArray: onRawArray, deliveryMonitor: deliveryMonitor, rawArrayGain: rawArrayGain)
    }

    // swiftlint:enable function_body_length

    func installDeviceChangeListener() {
        guard listensForInputDeviceChanges, removeDeviceChangeListener == nil else { return }
        let removeDefault = inputListenerRegistrar.add { [weak self] in
            self?.handleDefaultInputDeviceChanged()
        }
        if removeDefault != nil {
            logger.info("Mic: listening for default input device changes")
        }
        // Only a configured microphone is waited for.
        let removeList = selectedDeviceUID == nil ? nil : inputListenerRegistrar.addDeviceList { [weak self] in
            self?.lookForConfiguredDevice()
        }
        guard removeDefault != nil || removeList != nil else { return }
        removeDeviceChangeListener = {
            removeDefault?()
            removeList?()
        }
    }

    /// Listen for changes of the running session's own device or format.
    func installConfigChangeObserver() {
        session.onConfigurationChange = { [weak self] in self?.handleEngineConfigChange() }
        logger.info("Mic: listening for engine configuration changes")
    }

    /// Returns the track if its file does not have all of it yet, see `closeFile`.
    @discardableResult
    public func stop() -> UnfinishedTrack? {
        stop(writesLate: true)
    }

    func stop(writesLate: Bool) -> UnfinishedTrack? {
        let deadline = DispatchTime.now() + bridgeGate.stopWait
        var late: DispatchGroup?
        // Seal first: no attempt still out may create the file or adopt its
        // engine from here on. The arbiter also answers the question
        // that decides the rest of this method: is a restart attempt currently
        // inside the engine? If so, every engine call below would block behind
        // the mutex that attempt holds, and stopping a recording would freeze the
        // caller (issue #588).
        let decision = arbiter.withLock { $0.handle(.stopRequested) }
        removeDeviceChangeListener?()
        removeDeviceChangeListener = nil
        removeConfigChangeObserver()
        // The session hands on what it captured and has not delivered yet, which
        // the arbiter still takes, and only from it. The file is closed after that.
        //
        // Skipped entirely when an attempt is stuck inside the engine: the
        // attempt's own stale-commit path tears down what it built, and the
        // engine it is wedged in is unreachable either way.
        switch decision {
        case .teardown:
            late = session.finish()

        case .sealAndSkipEngine:
            logger.warning("Mic: stopping while a restart attempt is outstanding — leaving its engine alone")

        case .nothingToRelease:
            logger.info("Mic: stopping a capture whose engine was already released")

        default:
            // Already stopped. Nothing to release, and touching the engine again
            // would be a double teardown via deinit.
            break
        }
        rawArrayGains.collect()
        let unfinished = closeFile(by: deadline, after: late, writesLate: writesLate)
        logDeliveryWatchSummary()
        logger.info("Mic recording stopped")
        return unfinished
    }
}

// MARK: - Debug logging helpers

extension MicCaptureHandler {
    /// Publish the most recent per-buffer dBFS reading so UI consumers
    /// (menu bar level indicator) can poll it. Called from the
    /// tap block after `accumulateDebugRMS`.
    func publishCurrentLevel() {
        levelPublisher.publish(level: debugRMS.lastLevelDBFS, hasEnergy: debugRMS.lastBufferHadEnergy)
    }

    /// A level other than the raw buffer's, for a session that boosts it.
    func publishLevel(_ level: Double, hasEnergy: Bool) {
        levelPublisher.publish(level: level, hasEnergy: hasEnergy)
    }

    /// Sum squares across all channels of an AVAudioPCMBuffer into the shared
    /// reporter. The microphone delivers float buffers; the int16
    /// branch is a safety net.
    func accumulateDebugRMS(buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frames > 0, channelCount > 0 else { return }
        let sumSq: Double
        if let floatData = buffer.floatChannelData {
            sumSq = sumOfSquaresFloat(floatData, frames: frames, channels: channelCount)
        } else if let int16Data = buffer.int16ChannelData {
            sumSq = sumOfSquaresInt16(int16Data, frames: frames, channels: channelCount)
        } else {
            return
        }
        debugRMS.add(sumSq: sumSq, samples: frames * channelCount)
    }

    /// Drain the 5-s throttle and emit one RMS-energy log line per tick, but
    /// only when `debugLogging` is on. The drain itself runs unconditionally
    /// so the reporter's accumulators stay bounded for long sessions.
    func maybeReportDebugRMS() {
        guard let report = debugRMS.tick() else { return }
        guard debugLogging else { return }
        let dBStr = String(format: "%.1f", report.dBFS)
        logger.info(
            "[debug] Mic RMS (5s): \(dBStr, privacy: .public) dBFS, samples=\(report.samples, privacy: .public)",
        )
    }

    /// Hand the freshly-written PCM buffer (mono Float32 at file rate, typically
    /// 16 kHz post-resample) to the optional live sink. Short-circuits when no
    /// sink is installed.
    func forwardToLiveSink(buffer: AVAudioPCMBuffer, capturedSince start: Double) {
        guard let sink = liveSink else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channelData = buffer.floatChannelData else { return }
        let ptr = channelData[0]
        let samples = Array(UnsafeBufferPointer(start: ptr, count: frames))
        sink(LiveAudioBuffer(
            samples: samples,
            channelCount: Int(buffer.format.channelCount),
            sampleRate: Int(buffer.format.sampleRate),
            hostTime: mach_absolute_time(),
            capturedSince: secondsToMachTicks(max(start, 0)),
        ))
    }
}
