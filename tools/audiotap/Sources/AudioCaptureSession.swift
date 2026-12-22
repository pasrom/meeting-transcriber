import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AudioCaptureSession")

/// Errors raised by `AudioCaptureSession` itself, before either track's
/// hardware is touched. Deliberately not `@available`-gated so a caller can
/// match on it without the OS check the session class carries.
public enum AudioCaptureSessionError: LocalizedError, Equatable {
    /// Neither an app-audio nor a mic track was requested (no output URL
    /// and no live-only channel with a sink), so the session would capture nothing.
    case noTracksRequested
    /// One channel keeps an output URL while `liveOnlyChannels` requests live-only capture.
    case mixedRecordedAndLiveOnlyTracks

    public var errorDescription: String? {
        switch self {
        case .noTracksRequested:
            "Capture session needs at least one app-audio or microphone track"

        case .mixedRecordedAndLiveOnlyTracks:
            "Capture session cannot mix recorded and live-only tracks"
        }
    }
}

/// Orchestrates app audio capture + optional mic recording.
/// Replaces the CLI entry point — call `start()` and `stop()` directly from the host app.
@available(macOS 14.2, *)
public class AudioCaptureSession {
    /// What this session records and how. Stored whole rather than unpacked
    /// into ten properties: unpacking is a list to keep in sync, and the option
    /// that gets left out of it is the one nobody notices.
    private let config: AudioCaptureConfiguration

    /// The two handlers' hardware seams, nil in production. See the internal init.
    let appAttemptBody: (() throws -> AppTapSession?)?
    let micSessionFactory: (() -> any MicEngineSessionProviding)?
    let micHandlerFactory: ((URL?, CaptureEventLog) -> MicCaptureHandler)?
    /// Builds the app capture from the descriptor and the session's log:
    /// `productionAppCapture` unless a test hands in its own, which can wrap
    /// that same closure to see the capture it builds.
    private let appCaptureFactory: (Int32?, CaptureEventLog) -> AppAudioCapture

    /// What both channels did during this recording (issue #1108). Its
    /// clock starts at `start()`, which opens it (`begin()`).
    private let eventLog = CaptureEventLog()

    private(set) var appCapture: AppAudioCapture?
    private var micCapture: MicCaptureHandler?

    /// Set when a channel's capture was abandoned (issue #588), either because a
    /// restart attempt never returned or because the retry budget ran out.
    /// Terminal for the recording, so the user needs to be told something more
    /// useful than "this channel is quiet". In the first case a wedged attempt
    /// also keeps a thread and a good share of a core until the process
    /// restarts. Read from the polling path that already watches channel levels.
    public private(set) var appCaptureGaveUp = false
    public private(set) var micCaptureGaveUp = false
    /// Set when the microphone's first start did not return within its
    /// deadline and the recording went on without it (issue #778). Tells the
    /// give-up that may follow apart from a restart's: nothing was restarted.
    /// Cleared if the microphone recovers (issue #1092), so a later restart's
    /// give-up is not reported as this.
    public private(set) var micCaptureStartTimedOut = false

    /// Set when the opt-in silent-track watchdog stopped rebuilding the app tap
    /// because its rebuilds did not restore signal (issue #672). Not terminal,
    /// unlike `appCaptureGaveUp`: the channel still captures, it captures
    /// zeros. Read from the same polling path. Kept until the next start: whether it is
    /// still news is decided by the fault monitor that reads it, not here.
    public private(set) var appSilentTrackWatchdogGaveUp = false

    /// Set when the microphone's delivery watch stopped rebuilding an engine
    /// whose buffers still show it delivering wrong, from another device or
    /// at another rate (issue #1107). Not terminal: the microphone still
    /// records. Kept as long as `appSilentTrackWatchdogGaveUp`.
    public private(set) var micDeliveryUnrecovered = false

    /// Whether the microphone is released for lack of audio, and how often it
    /// was: it went without a buffer for the whole budget across restarts and
    /// rebuilds (issues #724, #706). Not terminal like a give-up, so it clears
    /// again once a device change brought the microphone back and it
    /// delivered, not merely when its engine came up again, and it ends when
    /// a revival gives up.
    public private(set) var micCaptureStall = MicCaptureStall()
    private var appFileHandle: FileHandle?

    /// Whether the microphone's output path was free when this start reached it.
    /// The handler creates that file itself, so anything already there belongs
    /// to the caller and a failed start must not delete it.
    private var micFileWasAbsentBeforeStart = false
    /// The microphone's first start missed its deadline and its handler was
    /// kept to recover it (issue #1092). Its track counts only if it did.
    private var micKeptForRecovery = false
    /// Test seam for whether the app tap in place has delivered, which gates that
    /// recovery. Nil asks the app capture.
    private let appHasDelivered: (() -> Bool)?

    /// Each option is documented on `AudioCaptureConfiguration`.
    public convenience init(_ configuration: AudioCaptureConfiguration) {
        self.init(configuration, appAttemptBody: nil, micSessionFactory: nil)
    }

    /// Test seam forwarding `AppAudioCapture.attemptBody` and
    /// `MicCaptureHandler.sessionFactory`; the reasoning is on each of those.
    /// Not `public` because neither of them is.
    ///
    /// `micHandlerFactory` replaces the whole microphone handler instead, for a
    /// test that has to drive it: one on a manual clock, whose device change it
    /// can post. What the session does with the handler's callbacks is only
    /// observable that way, since a revival is started by a system input
    /// change and a stall takes a minute of real time.
    init(
        _ configuration: AudioCaptureConfiguration,
        appAttemptBody: (() throws -> AppTapSession?)?,
        micSessionFactory: (() -> any MicEngineSessionProviding)?,
        micHandlerFactory: ((URL?, CaptureEventLog) -> MicCaptureHandler)? = nil,
        appCaptureFactory: ((Int32?, CaptureEventLog) -> AppAudioCapture)? = nil,
        appHasDelivered: (() -> Bool)? = nil,
    ) {
        config = configuration
        self.appAttemptBody = appAttemptBody
        self.micSessionFactory = micSessionFactory
        self.micHandlerFactory = micHandlerFactory
        self.appCaptureFactory = appCaptureFactory
            ?? Self.productionAppCapture(configuration, attemptBody: appAttemptBody)
        self.appHasDelivered = appHasDelivered
    }

    /// Start capturing app audio, mic audio, or both — whichever tracks were
    /// requested (by output URL or live-only sink). At least one is required.
    ///
    /// The microphone goes first, and that order is load-bearing (issue #693).
    /// Opening the input flips a Bluetooth headset out of A2DP into the call
    /// profile, which changes its sample rate. With the tap opened first, that
    /// rate change landed underneath an aggregate device that had been created
    /// and started but had not yet run its first IO cycle, and the tap then
    /// delivered nothing at all for the rest of the recording. Measured with a
    /// throwaway probe that is not in this repository: 9 failures in 30 starts
    /// with the tap first, 0 in 30 with the microphone first, which bounds what
    /// is left rather than proving it gone. An aggregate that has already run a
    /// cycle survives the same change with a fraction of a second of loss, which
    /// is why moving the flip ahead of the tap is the repair.
    ///
    /// Stated to the evidence, which is narrower than the story but points at
    /// the same repair. The diagnostics log attached to issue #693 holds eight
    /// recordings from one machine, seven of them reporting the rate their
    /// aggregate was created at:
    ///
    /// - Five were created at 24 kHz with the microphone side already reading
    ///   24 kHz, and every one delivered its first callback 37 to 50 ms later.
    /// - Two were created at 48 kHz while the microphone side already read
    ///   24 kHz. Neither ever delivered a buffer: no `Audio format:` line at
    ///   all, and `lastBufferAge=never` at stop.
    ///
    /// So the failures are not "a rate change arrived late". They are the
    /// aggregate being built against a device that was mid-transition, its
    /// output side still reporting A2DP while its input side had already moved
    /// to the call profile. That is why opening the microphone first is the
    /// repair: it drives the transition before the aggregate is created rather
    /// than underneath it.
    ///
    /// What this does NOT establish. Those five healthy runs were already fully
    /// in the call profile before the recording began, so they show which
    /// configuration survives, not that this order produces it. One machine,
    /// one session. And the survivor with a measured flip (the 2026-09-11
    /// excerpt) transitioned while its aggregate was already cycling, losing
    /// 0.32 s: that recording's `Mic: engine configuration changed` lands 194 ms
    /// after `Mic recording started`, which is the same event as the 836 ms
    /// measured from its first callback, not a second data point.
    ///
    /// The residual this leaves. A healthy first callback is 30 to 60 ms, but
    /// the slowest on record is 0.78 s (`NoFirstBufferProbeSchedule`), so a
    /// transition that begins after the aggregate is created can still land
    /// before its first cycle. The reading that settles it on any recording is
    /// the rate on `Created aggregate device` against the rate on `Mic hardware
    /// format`, plus whether an `Audio format:` line follows at all. On a
    /// transition invisible to the microphone side, `Measured rate … differs
    /// from cached` is the only place it shows.
    ///
    /// Three costs, accepted rather than fixed here. A slow first microphone open
    /// now delays app capture by that much. A microphone open that wedges delays it
    /// by `RestartArbiter.attemptTimeout`, the first start's deadline (issue #778),
    /// and the recording then goes on without the microphone until the open comes
    /// back and is recovered, or for good if it does not (issue #1092); with the
    /// tap first it would have left a running tap behind it and lost nothing of the
    /// app track. Before that deadline existed the same wedge prevented app capture
    /// outright. A device change mid-recording restarts the two channels
    /// independently, so the same race stays reachable there. And an app-only
    /// recording opens no microphone at all, so the ordering buys it nothing: the
    /// meeting app opening its own input is the same trigger in the same window,
    /// which only a delivery check after the fact can catch. That check exists
    /// behind the opt-in silent-track watchdog: a no-first-buffer probe that finds
    /// a tapped process rendering rebuilds the tap, see
    /// `AppAudioCapture+SilentTrackWatchdog.swift`.
    public func start() throws {
        guard !config.hasMixedRecordedAndLiveOnly else {
            throw AudioCaptureSessionError.mixedRecordedAndLiveOnlyTracks
        }
        guard config.capturesApp || config.capturesMic else {
            throw AudioCaptureSessionError.noTracksRequested
        }
        eventLog.begin()
        // What an earlier recording left. Kept, `stop()` deletes a good track.
        (micKeptForRecovery, micCaptureStartTimedOut, micCaptureGaveUp) = (false, false, false)
        (appCaptureGaveUp, appSilentTrackWatchdogGaveUp, micDeliveryUnrecovered) = (false, false, false)
        micCaptureStall = MicCaptureStall()

        // Ahead of both channels, because it is the one app-track precondition
        // that cannot touch the audio route. Failing it here costs nothing;
        // failing it after the microphone was open would have raised the
        // first-run microphone prompt and lit the recording indicator for a
        // recording that then never starts.
        var appFile: FileHandle?
        do {
            // Inside the `do` so that its own half-done state is cleaned up too:
            // the file is created before the descriptor is opened, and an open
            // that fails on a file that was created would otherwise leave the
            // empty temp behind. Both discards are no-ops when nothing was made.
            appFile = try openAppOutputFile()
            try startMicCapture()
            try startAppCapture(writingTo: appFile)
        } catch {
            // Unlike before the reorder, a failed tap can have a running
            // microphone behind it. Everything this start opened goes back.
            discardMicCapture()
            discardAppOutputFile(appFile)
            throw error
        }

        logger.info("Capture session started (PIDs \(self.config.pids), rate: \(self.config.sampleRate), channels: \(self.config.channels))")
    }

    /// Create the app track's output file and open a descriptor onto it, or nil
    /// when no app track was requested.
    private func openAppOutputFile() throws -> FileHandle? {
        guard let appOutputURL = config.appOutputURL else { return nil }

        // Restrict permissions to owner-only (0600): audio may contain
        // sensitive meeting content. No `setAttributes` follow-up, unlike the
        // microphone's WAV, because none is needed. The documentation does not
        // say whether these attributes apply when an existing file is
        // overwritten, and it was measured that they do: a 0644 temp comes back
        // 0600 after this call (macOS 26). Adding the follow-up anyway would be
        // a line no test could tell from its absence.
        FileManager.default.createFile(
            atPath: appOutputURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600],
        )
        return try FileHandle(forWritingTo: appOutputURL)
    }

    /// Open the microphone, when one was asked for.
    ///
    /// A failure is swallowed when an app track is *also* being recorded: what
    /// is left is a degradation, and the recording is still worth keeping.
    /// Without an app track the microphone IS the recording, so the same
    /// swallow would hand back a session that captures nothing while reporting
    /// success.
    ///
    /// The condition is "an app track was requested", not "an app capture is
    /// running". Those were the same question while the tap came up first; the
    /// tap now comes up after this, so there is never one running here.
    private func startMicCapture() throws {
        guard config.capturesMic else { return }

        let micURL = config.micOutputURL
        micFileWasAbsentBeforeStart = micURL.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
        let mic = micHandlerFactory?(micURL, eventLog)
            ?? Self.makeMicCapture(config, outputURL: micURL, sessionFactory: micSessionFactory, eventLog: eventLog)
        // Only for a handler that follows the system default input, the one
        // whose changes need a "before"; one on a stand-in session reads
        // nothing of the host. Through the same seam and guard as its own reads.
        if mic.listensForInputDeviceChanges {
            eventLog.noteCurrentDevice(.mic, readingUID: mic.inputListenerRegistrar.readDefaultInputUID)
        }
        // Stored before the start rather than after it, so that both ways out of
        // here tear down through `discardMicCapture` instead of one of them
        // repeating what it does. The stop that follows on the failure path is
        // deliberate rather than load-bearing: `deinit` would reach the same
        // teardown when the local goes out of scope, which is why no test can
        // separate the two. Releasing a device is not something to leave to a
        // release that happens to be prompt.
        micCapture = mic
        // Before the engine starts, so not one buffer reaches the file unmuted.
        if config.micStartsMuted { mic.setMuted(true) }
        do {
            try mic.start(deviceUID: config.micDeviceUID)
            wireMicCallbacks(mic)
        } catch {
            if keepForRecovery(mic, after: error) { return }
            // `MicCaptureHandler` creates its WAV part-way through starting, so
            // a failure can leave one behind.
            discardMicCapture()
            guard config.capturesApp else { throw error }
            // A start that did not return within its deadline and was not
            // kept is not a missing microphone, whose advice is to check the
            // device. Reported as a give-up too, so it is told at once.
            if case MicCaptureError.firstStartTimedOut = error {
                micCaptureStartTimedOut = true
                micCaptureGaveUp = true
                mic.recordEvent(.giveUp)
            }
            // "Will continue", not "continuing": the tap has not been
            // attempted yet and can still fail after this line.
            logger.error("Failed to start mic capture: \(error.localizedDescription, privacy: .public). Will continue with app audio only.")
        }
    }

    private func wireMicCallbacks(_ mic: MicCaptureHandler) {
        mic.onGiveUp = { [weak self] in
            self?.micCaptureGaveUp = true
            self?.micCaptureStall.noteGaveUp()
        }
        mic.onStall = { [weak self] details in self?.micCaptureStall.noteStalled(details) }
        mic.onResume = { [weak self] in self?.micCaptureStall.noteResumed() }
        mic.onDeliveryUnrecovered = { [weak self] in self?.micDeliveryUnrecovered = true }
    }

    /// A first start that missed its deadline may still come back, and is
    /// then recovered (issue #1092). With an app track the handler is kept
    /// for that, and nothing is reported lost yet: the handler gives up
    /// through `onGiveUp` if the start does not come back in time or the
    /// recovery fails. The recovery waits for the app tap's first buffer, so
    /// the input does not open under a tap that has not run its first cycle
    /// (issue #693). Without an app track the timeout is thrown.
    private func keepForRecovery(_ mic: MicCaptureHandler, after error: any Error) -> Bool {
        guard case MicCaptureError.firstStartTimedOut = error, config.capturesApp,
              mic.firstStartMayRecover else { return false }
        micCaptureStartTimedOut = true
        micKeptForRecovery = true
        wireMicCallbacks(mic)
        mic.firstStartRecovery.mayLaunch = appHasDelivered ?? { [weak self] in
            self?.appCapture?.allowsOpeningTheInput ?? false
        }
        mic.firstStartRecovery.onRecovered = { [weak self] in self?.micCaptureStartTimedOut = false }
        logger.error("Mic: first start timed out; continuing with app audio and recovering the microphone if its start comes back")
        return true
    }

    /// Bring the app-audio tap up on the descriptor opened for it, or do nothing
    /// when no app track was requested. Throws: with an app track requested it is
    /// the primary one, so a tap that cannot start fails the session rather than
    /// degrading it.
    private func startAppCapture(writingTo handle: FileHandle?) throws {
        guard config.capturesApp else { return }

        let capture = appCaptureFactory(handle?.fileDescriptor, eventLog)
        // Only for a capture that follows the system default output; one on a
        // stand-in tap reads nothing of the host. Through the capture's own
        // seam and the recording's guard: after a microphone first start that
        // timed out, its thread may still be in coreaudiod (issue #588).
        if capture.followsDefaultOutput {
            eventLog.noteCurrentDevice(.app, readingUID: capture.readDefaultOutputUID)
        }
        try capture.start()
        appFileHandle = handle
        capture.onGiveUp = { [weak self] in self?.appCaptureGaveUp = true }
        capture.onSilentTrackWatchdogGaveUp = { [weak self] in self?.appSilentTrackWatchdogGaveUp = true }
        appCapture = capture
    }

    /// The app capture a configuration describes. Split out so the mapping from
    /// configuration to capture options is assertable without starting a tap:
    /// an option dropped here falls back to its default for every real
    /// recording, which is the failure `AudioCaptureConfiguration` exists to
    /// make visible.
    static func makeAppCapture(
        _ config: AudioCaptureConfiguration,
        fileDescriptor: Int32?,
        attemptBody: (() throws -> AppTapSession?)?,
        eventLog: CaptureEventLog,
    ) -> AppAudioCapture {
        AppAudioCapture(
            pids: config.pids,
            outputFileDescriptor: fileDescriptor,
            sampleRate: config.sampleRate,
            channels: config.channels,
            debugLogging: config.debugLogging,
            liveSink: config.appLiveSink,
            attemptBody: attemptBody,
            droppedHelpers: config.droppedHelpers,
            silentTrackWatchdog: config.silentTrackWatchdog,
            eventLog: eventLog,
        )
    }

    /// The app capture a session builds by default: `makeAppCapture` on the
    /// log the session hands in.
    static func productionAppCapture(
        _ config: AudioCaptureConfiguration,
        attemptBody: (() throws -> AppTapSession?)?,
    ) -> (Int32?, CaptureEventLog) -> AppAudioCapture {
        { fd, eventLog in makeAppCapture(config, fileDescriptor: fd, attemptBody: attemptBody, eventLog: eventLog) }
    }

    /// The microphone handler a configuration describes, with the real engine
    /// session unless a test stands one in. Split out for the same reason as
    /// `makeAppCapture`, and so that whether the handler hears the host's
    /// device changes is assertable without opening an input.
    static func makeMicCapture(
        _ config: AudioCaptureConfiguration,
        outputURL: URL?,
        sessionFactory: (() -> any MicEngineSessionProviding)?,
        eventLog: CaptureEventLog,
    ) -> MicCaptureHandler {
        MicCaptureHandler(
            outputURL: outputURL,
            debugLogging: config.debugLogging,
            liveSink: config.micLiveSink,
            debugFault: config.micDebugFault,
            boostsQuietBuiltInMic: config.boostQuietBuiltInMic,
            rawArrayStartGains: config.micRawArrayStartGains,
            // `MicCaptureHandler`'s own convenience init builds the same
            // session, and going through it would mean restating this call's
            // four arguments in a second branch. The cost of not doing so: its
            // default is no longer on any production path, so changing the
            // session it builds would leave this line on the old one. It cannot
            // be collapsed the other way either, since a public init may not
            // name an internal protocol.
            sessionFactory: sessionFactory ?? { MicEngineSession() },
            eventLog: eventLog,
        )
    }

    /// Stop a microphone this start opened and remove the file it created.
    private func discardMicCapture() {
        guard let mic = micCapture else { return }

        mic.stop()
        micCapture = nil

        // Removing the file is the point rather than tidiness: nothing
        // downstream reads a microphone track the result does not report, and no
        // cleanup pass collects one either, since `cleanupTempFiles` and the
        // crash recovery both key on a raw app temp that a discarded start does
        // not leave behind.
        //
        // Only a path that was free when this start reached it is removed, which
        // covers exactly one arm: a failure before `MicCaptureHandler` opens its
        // WAV. Past that point the handler has already truncated whatever was
        // there, so what the check preserves is a header-only husk rather than
        // the caller's recording. Worth having for the arm it does cover, and
        // worth not claiming more.
        guard micFileWasAbsentBeforeStart, let micURL = config.micOutputURL else { return }

        try? FileManager.default.removeItem(at: micURL)
    }

    /// Close the app track's descriptor and remove the file it was opened on.
    ///
    /// No ownership check here, unlike the microphone's, and the asymmetry has a
    /// reason: `createFile` has already truncated whatever was at that path, so
    /// there is no caller's recording left to spare. The microphone's file may
    /// genuinely be untouched, which is why that side checks.
    ///
    /// That file is this start's own, `openAppOutputFile` having created it, and
    /// an empty one left behind is exactly the signature crash recovery looks
    /// for: a raw app temp with no mix beside it. It would be picked up at the
    /// next launch, fail to recover, and be reported as a lost recording.
    private func discardAppOutputFile(_ handle: FileHandle?) {
        try? handle?.close()
        guard let appOutputURL = config.appOutputURL else { return }

        try? FileManager.default.removeItem(at: appOutputURL)
    }

    /// Instantaneous app-audio level in dBFS, decayed to -120 when no buffer has
    /// arrived in the last 0.5 s. Drives the menu-bar asymmetric-silence indicator.
    public var appLevelDBFS: Double {
        appCapture?.currentLevelDBFS ?? -120
    }

    /// Instantaneous mic level in dBFS, decayed to -120 when no buffer has arrived
    /// in the last 0.5 s. Drives the menu-bar asymmetric-silence indicator.
    public var micLevelDBFS: Double {
        micCapture?.currentLevelDBFS ?? -120
    }

    /// How long ago the app-audio channel last delivered a buffer, and last
    /// delivered one carrying signal. `.unknown` when the channel was never
    /// opened, which the level cannot express (it reports -120 for that, for a
    /// muted device and for a dead tap alike).
    public var appSignalAges: ChannelSignalAges {
        appCapture?.currentSignalAges ?? .unknown
    }

    /// The app tap's noise-floor verdict (issue #699), false when the channel
    /// was never opened. See `AppNoiseFloorSensor`.
    public var appCarriesOnlyNoiseFloor: Bool {
        appCapture?.carriesOnlyNoiseFloor ?? false
    }

    /// Whether this recording captured audio from the built-in mic's raw array
    /// (issue #1090, see `MicRawArrayDetector`). Latched for the recording:
    /// the track already holds the quiet stretch, so it drives the notice.
    public var micEnteredRawArrayState: Bool {
        micCapture?.enteredRawArrayState ?? false
    }

    /// Whether this recording's raw-array audio was boosted (`MicRawArrayGain`):
    /// the latch above, with the boost on. Every session on the array gets the
    /// gain when it is on, so the two cannot disagree.
    public var micRawArrayBoosted: Bool {
        config.boostQuietBuiltInMic && micEnteredRawArrayState
    }

    /// Whether the microphone session in use right now is on the raw array.
    /// Live, unlike the latch: false again once a restart brought the mic back
    /// to 1ch.
    public var micOnRawArray: Bool {
        micCapture?.isOnRawArray ?? false
    }

    /// The microphone counterpart of `appSignalAges`.
    public var micSignalAges: ChannelSignalAges {
        micCapture?.currentSignalAges ?? .unknown
    }

    /// False when there is no microphone, or one that failed to open on an app
    /// recording: the session swallows that failure. True for a first start
    /// that missed its deadline and may still recover (issue #1092), so a mute
    /// meanwhile applies once it does.
    public var hasOpenMic: Bool {
        micCapture != nil
    }

    /// Silence or restore the microphone track. Nil when this session has no
    /// open microphone, otherwise the timeline after the change.
    @discardableResult
    public func setMicMuted(_ muted: Bool) -> MicMuteTimeline? {
        micCapture?.setMuted(muted)
    }

    /// What both channels did so far, oldest first (issue #1108). Once
    /// `stop()` returned it no longer changes: the stop seals the log after
    /// both channels stopped, so a call that comes back later (an attempt, a
    /// bridge chunk) records nothing.
    public var captureEvents: CaptureEventLogSnapshot {
        eventLog.snapshot()
    }

    /// `captureEvents`'s version, without copying the events.
    public var captureEventsVersion: Int {
        eventLog.version
    }

    /// Stop all capture and return the result.
    public func stop() -> AudioCaptureResult {
        appCapture?.stop()
        micCapture?.stop()
        // After both channels stopped: their stops record what was still
        // under way (a stall bridge's padding), and nothing records after.
        eventLog.seal()
        // A microphone kept to recover from an overdue first start has a track
        // only if the recovery was adopted. A recovery that failed may have
        // left a file nothing reads, which goes like a discarded start's.
        let micCaptured = micCapture.map { !micKeptForRecovery || $0.recoveredFirstStart } ?? false
        let micRecorded = config.micOutputURL != nil && micCaptured
        if micCapture != nil, !micRecorded, micFileWasAbsentBeforeStart, let micURL = config.micOutputURL {
            try? FileManager.default.removeItem(at: micURL)
        }

        // Gather the raw per-track readings and hand the delay/rate/channel
        // arithmetic to a pure, unit-tested builder. The app file is what
        // `AppAudioCapture` actually WROTE — 16 kHz mono after the in-IOProc
        // resample, not the device's raw capture format.
        let appRecorded = config.appOutputURL != nil && appCapture != nil
        var result = AudioCaptureResult.make(
            appOutputURL: config.appOutputURL,
            micOutputURL: config.micOutputURL,
            configured: (sampleRate: config.sampleRate, channels: config.channels),
            app: .init(
                firstFrameTicks: appRecorded ? (appCapture?.appFirstFrameTime ?? 0) : 0,
                sampleRate: appRecorded ? (appCapture?.outputSampleRate ?? 0) : 0,
                channels: appRecorded ? (appCapture?.outputChannels ?? 0) : 0,
            ),
            mic: .init(
                recorded: micRecorded,
                firstFrameTicks: micRecorded ? (micCapture?.firstFrameTime ?? 0) : 0,
            ),
        )
        result.micMuteIntervals = micRecorded ? (micCapture?.muteIntervals ?? []) : []
        // After the mic's stop, which collects what its last session earned.
        result.micRawArraySettledGain = micCapture?.rawArraySettledGain

        try? appFileHandle?.close()
        appFileHandle = nil
        appCapture = nil
        micCapture = nil

        logger.info("Capture session stopped (rate: \(result.actualSampleRate), channels: \(result.actualChannels), micDelay: \(result.micDelay))")
        return result
    }
}
