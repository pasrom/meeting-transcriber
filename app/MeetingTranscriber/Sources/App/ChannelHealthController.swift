import Audio
import AudioTapLib
import Core
import Foundation
import Observation

// MARK: - ChannelHealthController

/// Owns the per-channel + symmetric-silence detection that drives the menu-bar
/// red-tint indicators while recording.
///
/// Extracted from `AppState` as a concern-specific controller (see the AppState
/// god-class split). `AppState` holds it as a sub-controller, wires `start()` /
/// `stop()` to `WatchLoop` state transitions, and exposes the observable flags
/// to the menu-bar icon + RPC snapshot.
///
/// Two sibling state machines run off one 10 Hz poll:
/// - `ChannelHealthMonitor` — asymmetric silence (one channel dead while the
///   other carries speech), drives `micSilentActive` / `appSilentActive`.
/// - `SilentRecordingMonitor` — symmetric silence (both channels dead), the case
///   the asymmetric monitor intentionally ignores, drives `recordingSilentActive`.
///
/// The `debounceSeconds` / `indicatorEnabled` closures read live from settings;
/// `recorderProvider` is passed to `start()` (not stored at init) so the
/// controller never holds an `AppState` back-reference. This keeps the polling
/// + notification logic testable against a mock recorder without a `WatchLoop`.
@Observable
@MainActor
final class ChannelHealthController {
    /// True while the **mic** channel is silent and the app channel is carrying
    /// speech continuously for the debounce window. Drives the menu-bar
    /// **top-half** red tint. Latches until the dead channel recovers (or
    /// recording stops). At most one of `micSilentActive` / `appSilentActive`
    /// is true at a time — the monitor's channel-switch path resets when roles flip.
    private(set) var micSilentActive: Bool = false

    /// True while the **app-audio** channel is silent and the mic is carrying
    /// speech continuously for the debounce window. Drives the menu-bar
    /// **bottom-half** red tint.
    private(set) var appSilentActive: Bool = false

    /// True while **both** capture channels have been below the silence
    /// threshold continuously for the debounce window — the failure mode
    /// `ChannelHealthMonitor` intentionally ignores (symmetric silence). Drives
    /// the menu-bar **full red** waveform (both halves tinted simultaneously).
    private(set) var recordingSilentActive: Bool = false

    /// Pure state machine driven by the 10-Hz level poll while recording. Lives
    /// here (not on WatchLoop) so its lifecycle outlasts a single recording —
    /// observers of `micSilentActive` / `appSilentActive` keep their identity across the
    /// detect → record → process state churn.
    @ObservationIgnored private var channelHealthMonitor: ChannelHealthMonitor

    /// Sibling monitor that catches the symmetric-silence case
    /// `ChannelHealthMonitor` intentionally skips. Shares the same
    /// debounce threshold; lifecycle managed alongside the channel-health
    /// monitor in `start` / `stop`.
    @ObservationIgnored private var silentRecordingMonitor: SilentRecordingMonitor

    @ObservationIgnored private var levelMonitorTask: Task<Void, Never>?

    /// Which channels the recording being watched actually opened. Set by
    /// `start(source:recorderProvider:)`; the levels alone cannot say, because
    /// an unopened channel and a dead one both read -120 dBFS.
    @ObservationIgnored private var channels: CapturedChannels = .micAndApp

    /// The window both fault monitors were built with, frozen for the
    /// recording. Read from settings once, at `rebuild()`, so the threshold a
    /// fault is judged against and the one its corroboration is judged against
    /// cannot come apart if the slider moves mid-recording.
    @ObservationIgnored private var faultWindow: TimeInterval

    /// The capture fault reported for each channel in this recording, if any.
    /// The notification is gone the moment it is posted; this is what a driver
    /// script polls and what a field diagnosis reads back.
    private(set) var micFault: ChannelFault?
    private(set) var appFault: ChannelFault?

    /// The ages the last tick saw, kept beside the verdict so the evidence for
    /// it is readable too: a channel called dead at ten seconds and one called
    /// dead at ten minutes are different bugs.
    ///
    /// Deliberately not observable, unlike the fault beside it. These change on
    /// every read by construction (an age is `now` minus a stamp), so a view
    /// bound to them would invalidate ten times a second forever, and the
    /// equality guard that looks like the fix would suppress nothing. The only
    /// reader is the RPC snapshot, which pulls on demand.
    @ObservationIgnored private(set) var micAges: ChannelSignalAges = .unknown
    @ObservationIgnored private(set) var appAges: ChannelSignalAges = .unknown

    /// The levels the last tick read. Not what decides a fault any more, but
    /// still what decides the menu-bar tint, and the only way to tell a channel
    /// sitting just under the silence threshold from one sitting just over it.
    /// Nothing exposed them before, so diagnosing why an episode did or did not
    /// latch meant inferring the level from the flag it produced.
    /// `@ObservationIgnored` for the same reason as the ages: written every
    /// tick, read only by the RPC snapshot.
    @ObservationIgnored private(set) var micLevelDBFS: Double?
    @ObservationIgnored private(set) var appLevelDBFS: Double?

    /// How often the microphone stalled in this recording, as of the last
    /// tick; nil before the first. A stall is told again each time, so the
    /// fault beside it cannot say whether a revival stalled once more.
    /// `@ObservationIgnored` like the ages: only the RPC snapshot reads it.
    @ObservationIgnored private(set) var micStallCount: Int?

    /// What `/state` serves of the recording last watched past its stop:
    /// `channelHealth.micGiveUpCount` and `channelHealth.events` (issue
    /// #1108), whose docs say what they mean. Set at each tick and once more
    /// by `recorderStopped(_:)`, the poll having lost the recorder before its
    /// stop; cleared only by `forgetLastRecording`, so not in
    /// `resetPerRecordingState`.
    @ObservationIgnored private var lastRecording: LastRecordingCapture?

    /// The event log's version the last tick copied, so a tick copies the
    /// events only when they changed.
    @ObservationIgnored private var lastEventsVersion: Int?

    var micGiveUpCount: Int? {
        lastRecording.map { $0.micGaveUp ? 1 : 0 }
    }

    var captureEvents: CaptureEventLogSnapshot? {
        lastRecording?.events
    }

    /// Which recorder the last tick read, so a stop reported by a loop that
    /// was let go of cannot overwrite the count of the recording that runs
    /// now. An identity, not a reference: holding a stopped recorder would
    /// keep its live caption sinks alive until the next recording.
    @ObservationIgnored private var lastTickedRecorder: ObjectIdentifier?

    /// The app tap's noise-floor verdict as of the last tick (issue #699).
    /// Live and uncorroborated, unlike `appFault`. `@ObservationIgnored`
    /// like the ages: written every tick, read only by the RPC snapshot.
    @ObservationIgnored private(set) var appNoiseFloorOnly = false

    /// Whether this recording told the user that the built-in mic records its
    /// raw array (issue #1090). A third state beside quiet and broken (#614):
    /// the channel delivers, far quieter and noisier, so it is neither a tint
    /// nor a `ChannelFault`. Latched per recording, so it is told once.
    @ObservationIgnored private var micRawArrayNoticed = false

    /// Whether the microphone session in use is on the raw array as of the
    /// last tick, for the RPC snapshot, like `appNoiseFloorOnly`. Live: false
    /// again after a restart back to 1ch, while the notice follows the
    /// capture layer's recording-long latch.
    @ObservationIgnored private(set) var micRawArray = false

    /// Whether this launch already spent its one time-sensitive raw-array
    /// notice. Not per recording: for someone who calls on the built-in mic
    /// and speakers the state is the normal case, and time-sensitive is
    /// reserved for what needs acting on now (`NotificationUrgency`). Spent on
    /// the attempt: whether macOS then showed it (authorisation, Focus) is the
    /// notifier's business, and it logs that.
    @ObservationIgnored private var micRawArrayPiercedFocus = false

    /// Whether the user was told that audio of this recording is not being saved.
    @ObservationIgnored private var writeFailureNoticed = false

    /// Per-channel "is this channel still delivering" decision, evaluated on
    /// every tick. Separate from `channelHealthMonitor`, which answers the
    /// louder-than-the-other question that drives the tint; see
    /// `ChannelFaultMonitor` for why one cannot serve for both.
    @ObservationIgnored private var micFaultMonitor: ChannelFaultMonitor
    @ObservationIgnored private var appFaultMonitor: ChannelFaultMonitor

    /// When this recording's first tick arrived, so a channel that has never
    /// delivered anything is judged against the age of the recording rather
    /// than against an absent timestamp.
    @ObservationIgnored private var firstTickAt: Date?

    /// When each channel last carried speech. A channel of digital silence is
    /// only reported while the *other* one proves the recording is capturing
    /// something; see `ChannelFaultMonitor.update(ages:elapsedSinceStart:corroborated:)`.
    @ObservationIgnored private var lastSpeechAt: [AudioChannel: Date] = [:]
    @ObservationIgnored private var isCallMissing = false // as of the current tick

    /// Red tint for the menu bar's **top** half. Composed here rather than at
    /// the call site so the topology that suppresses a phantom channel is
    /// applied in exactly one place, and so is the user's preference about the
    /// tint: the flags above stay the monitors' own truth, which is what
    /// `/state` reports and what the notifications are decided from, while this
    /// is the only place the icon setting can change anything.
    ///
    /// The observable flags are read into a local first, deliberately. Written
    /// as `channels.mic && (...)` the `&&` short-circuits, so on a recording
    /// without this channel the getters never run and `@Observable` registers no
    /// dependency on them for that render pass.
    var micSilentOverlay: Bool {
        let silent = micSilentActive || recordingSilentActive
        return indicatorEnabled() && channels.mic && silent
    }

    /// Red tint for the menu bar's **bottom** half. See `micSilentOverlay` for
    /// why the flags are read before the topology is consulted.
    var appSilentOverlay: Bool {
        let silent = appSilentActive || recordingSilentActive
        return indicatorEnabled() && channels.app && silent
    }

    /// Called with each tick of a recording whose app channel has carried a
    /// non-zero sample, which a tap without its permission never does.
    @ObservationIgnored var onAppAudioHeard: (() -> Void)?

    /// Whether Screen Recording is known to be on. An app of nothing but zeros is
    /// then not down to a permission, since that one lets the tap hear.
    @ObservationIgnored var screenRecordingIsOn: () -> Bool = { false }

    private let notifier: any AppNotifying
    private let debounceSeconds: () -> TimeInterval
    private let indicatorEnabled: () -> Bool
    private let log: any DiagnosticsLogging

    init(
        notifier: any AppNotifying,
        debounceSeconds: @escaping () -> TimeInterval,
        indicatorEnabled: @escaping () -> Bool,
        log: any DiagnosticsLogging = OSLogDiagnostics(category: "ChannelHealth"),
    ) {
        self.notifier = notifier
        self.debounceSeconds = debounceSeconds
        self.indicatorEnabled = indicatorEnabled
        self.log = log
        self.channelHealthMonitor = ChannelHealthMonitor(debounceSeconds: debounceSeconds())
        self.silentRecordingMonitor = SilentRecordingMonitor(debounceSeconds: debounceSeconds())
        self.faultWindow = debounceSeconds()
        self.micFaultMonitor = ChannelFaultMonitor(window: faultWindow)
        self.appFaultMonitor = ChannelFaultMonitor(window: faultWindow)
    }

    /// Starts a ~10 Hz polling task that feeds the active recorder's per-channel
    /// levels into the monitors and flips the observable flags based on the
    /// resulting events. Idempotent: calling while already running is a no-op.
    /// Skips entirely when the master toggle is off.
    ///
    /// `recorderProvider` is supplied by the caller (it resolves the live
    /// `WatchLoop.activeRecorder`) so the controller stays free of an AppState
    /// back-reference. A tick where it returns nil is skipped, not fatal.
    /// `isCallMissing`: the recording only waits for its call to come back.
    func start(
        source: RecordingSource,
        isCallMissing: @escaping @MainActor () -> Bool = { false },
        recorderProvider: @escaping @MainActor () -> (any RecordingProvider)?,
    ) {
        // Before the guards: a start that turns back still records which
        // channels this recording has, so a stale topology from the previous
        // one cannot decide what the icon paints.
        let previousChannels = channels
        channels = source.capturedChannels
        // Also before the guards, for the same reason: a new recording.
        forgetLastRecording()
        // NOT gated on `indicatorEnabled()`. That setting is named for the
        // menu-bar tint and its help text describes an indicator, but gating
        // the task here also silenced every capture-failure notification,
        // including the one failure that cannot recover on its own and whose
        // only remedy is restarting the app. Someone who finds a red icon
        // distracting was opting out of being told their microphone died. The
        // setting is applied where it belongs instead, in the two overlays.
        guard levelMonitorTask == nil else {
            log.notice(Self.restartIgnoredLogLine(channels: channels, previous: previousChannels))
            return
        }
        rebuild()
        log.notice(Self.startLogLine(channels: channels, window: faultWindow))
        levelMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let recorder = recorderProvider() {
                    self.applyTick(recorder: recorder, now: Date(), isCallMissing: isCallMissing())
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Stops the polling task and resets the monitors + UI flags. Called when
    /// recording ends or an error transition happens.
    func stop() {
        // Only after a watched recording: this also runs on every idle transition.
        if levelMonitorTask != nil {
            log.notice(stopLogLine)
        }
        levelMonitorTask?.cancel()
        levelMonitorTask = nil
        channelHealthMonitor.reset()
        silentRecordingMonitor.reset()
        micSilentActive = false
        appSilentActive = false
        recordingSilentActive = false
        resetPerRecordingState()
        // Per-recording state like the flags above. Defensive rather than
        // load-bearing: every `start` sets the topology before its own guards,
        // so no reader can reach a stale value. Deliberately untested for that
        // reason — a test for it passes with the line deleted.
        channels = .micAndApp
    }

    /// Rebuilds both monitors with the current settings-driven debounce. Also
    /// exposed as a test seam so the "user changed threshold between recordings"
    /// path can be simulated without spinning up the polling Task.
    func simulateStartForTests(channels: CapturedChannels = .micAndApp) {
        self.channels = channels
        rebuild()
    }

    #if !APPSTORE
        /// E2E hook: force the red-tint flags at launch so a driver script can
        /// assert the menu-bar pipeline end-to-end without orchestrating real
        /// audio. Keeps the flags `private(set)` for normal operation — only
        /// `AppState.init`'s env-var path calls this. See that call site for the
        /// `MEETINGTRANSCRIBER_DEBUG_SUPPRESS_AUTOWATCH` interaction.
        func applyForcedFlagsForE2E(micSilent: Bool, appSilent: Bool, recordingSilent: Bool) {
            micSilentActive = micSilent
            appSilentActive = appSilent
            recordingSilentActive = recordingSilent
        }
    #endif

    private func rebuild() {
        channelHealthMonitor = ChannelHealthMonitor(debounceSeconds: debounceSeconds(), channels: channels)
        silentRecordingMonitor = SilentRecordingMonitor(debounceSeconds: debounceSeconds())
        faultWindow = debounceSeconds()
        micFaultMonitor = ChannelFaultMonitor(window: faultWindow)
        appFaultMonitor = ChannelFaultMonitor(window: faultWindow)
        resetPerRecordingState()
    }

    /// Drop the give-up count of the recording before, and which recorder it
    /// came from. Called by `start` and by every recording attempt as it
    /// builds its recorder, so an attempt whose recorder never starts, and
    /// never reaches `start`, does not show the count of the one before.
    func forgetLastRecording() {
        lastRecording = nil
        lastEventsVersion = nil
        lastTickedRecorder = nil
    }

    /// The recorder of the recording last watched has stopped, and its capture
    /// with it, so its give-up flag is final: counted here as the tick would
    /// have, had one come after the give-up. Ignored for any other recorder.
    func recorderStopped(_ recorder: any RecordingProvider) {
        guard lastTickedRecorder == ObjectIdentifier(recorder) else { return }
        lastRecording = LastRecordingCapture(micGaveUp: recorder.micCaptureGaveUp, events: recorder.captureEvents)
    }

    /// Each tick's copy of what `lastRecording` keeps; the events only when
    /// the recorder changed or its log moved, since they are up to 200
    /// entries and the tick runs ten times a second.
    private func noteLastRecording(_ recorder: any RecordingProvider) {
        let identity = ObjectIdentifier(recorder)
        let version = recorder.captureEventsVersion
        let events = lastTickedRecorder == identity && lastEventsVersion == version
            ? lastRecording?.events ?? recorder.captureEvents
            : recorder.captureEvents
        lastRecording = LastRecordingCapture(micGaveUp: recorder.micCaptureGaveUp, events: events)
        lastEventsVersion = version
        lastTickedRecorder = identity
    }

    /// Everything that is scoped to one recording. Written once and called from
    /// both ends of the lifecycle, because as two hand-kept lists the two had
    /// already drifted: only `stop()` cleared the give-up latch, so a `start()`
    /// not preceded by a `stop()` would have swallowed the next give-up report.
    private func resetPerRecordingState() {
        micFaultMonitor.reset()
        appFaultMonitor.reset()
        micFault = nil
        appFault = nil
        micAges = .unknown
        appAges = .unknown
        micLevelDBFS = nil
        appLevelDBFS = nil
        micStallCount = nil
        appNoiseFloorOnly = false
        micRawArrayNoticed = false
        micRawArray = false
        writeFailureNoticed = false
        firstTickAt = nil
        lastSpeechAt.removeAll()
    }

    /// Internal test seam: drives one polling tick against an arbitrary
    /// recorder + clock. Production code's polling task calls this with the
    /// active recorder + wall clock.
    @discardableResult
    func applyTick(
        recorder: any RecordingProvider,
        now: Date,
        isCallMissing: Bool = false,
    ) -> ChannelHealthEvent? {
        let mic = recorder.micLevelDBFS
        let app = recorder.appLevelDBFS

        micAges = recorder.micSignalAges
        appAges = recorder.appSignalAges
        if channels.app, appAges.secondsSinceLastEnergy != nil { onAppAudioHeard?() }
        if firstTickAt == nil {
            firstTickAt = now
            log.notice(Self.firstTickLogLine(micAges: micAges, appAges: appAges))
        }
        micLevelDBFS = mic
        appLevelDBFS = app
        micStallCount = recorder.micCaptureStall.count
        noteLastRecording(recorder)
        appNoiseFloorOnly = recorder.appCarriesOnlyNoiseFloor
        micRawArray = channels.mic && recorder.micOnRawArray
        // The monitor's own threshold, not a copy of its default: the init
        // allows a different one, and a second constant could then disagree
        // with the episode the tint is drawn from.
        let speechThreshold = channelHealthMonitor.speechThresholdDBFS
        if mic >= speechThreshold { lastSpeechAt[.mic] = now }
        if app >= speechThreshold { lastSpeechAt[.app] = now }
        self.isCallMissing = isCallMissing
        if isCallMissing { holdSilenceWarnings(now: now) }

        // Before the monitors, because a terminal capture failure does not
        // depend on either monitor having something to say about it.
        notifyChannelFaults(recorder: recorder, now: now)
        notifyMicRawArray(recorder: recorder)

        let event = channelHealthMonitor.update(micDBFS: mic, appDBFS: app, now: now)
        switch event {
        case let .started(channel, _):
            switch channel {
            case .mic:
                micSilentActive = true
                appSilentActive = false

            case .app:
                appSilentActive = true
                micSilentActive = false
            }
            // No notification here any more. An episode says one channel is
            // quieter than the other, which is true of a muted microphone, of
            // a room where nobody is talking, and of a dead tap alike, and
            // reporting all three is what issue #614 is about. Whether this
            // channel is actually broken is decided per tick, from the buffer
            // ages, in `notifyChannelFaults`.

        case .recovered:
            micSilentActive = false
            appSilentActive = false

        case .none:
            break
        }

        let silentEvent = silentRecordingMonitor.update(micDBFS: mic, appDBFS: app, now: now)
        switch silentEvent {
        case .started:
            recordingSilentActive = true
            log.notice(Self.silentRecordingLogLine(micDBFS: mic, appDBFS: app, window: silentRecordingMonitor.debounceSeconds))
            notifier.notify(
                title: "Recording Appears Silent",
                body: Self.silentRecordingMessage(
                    for: channels,
                    appMayLackPermission: appAges.secondsSinceLastBuffer != nil
                        && appAges.secondsSinceLastEnergy == nil && !screenRecordingIsOn(),
                ),
                // Suppressible on purpose, see
                // `captureAlert(channel:fault:everCarriedSignal:)`: an auto-detected
                // recording starts when the detector confirms rather than when
                // anyone speaks, so a waiting room looks exactly like this.
                urgency: .standard,
            )

        case .recovered:
            recordingSilentActive = false
            log.notice(Self.silentRecordingRecoveredLogLine(micDBFS: mic, appDBFS: app))

        case .none:
            break
        }

        return event
    }

    /// Without its call a recording is silent as a matter of course. No warning
    /// about that while it lasts, and the silence does not count once the call
    /// is back. A fault that needs no silence to be judged is told all the same.
    private func holdSilenceWarnings(now: Date) {
        channelHealthMonitor.reset()
        silentRecordingMonitor.reset()
        if micSilentActive { micSilentActive = false }
        if appSilentActive { appSilentActive = false }
        if recordingSilentActive { recordingSilentActive = false }
        let elapsed = now.timeIntervalSince(firstTickAt ?? now)
        micFaultMonitor.disregardSilence(before: elapsed)
        appFaultMonitor.disregardSilence(before: elapsed)
    }

    /// Reports what is wrong with each channel this recording opened, at most
    /// once per kind per channel, from the ages the capture layer records per
    /// buffer plus the terminal give-up flag.
    ///
    /// One pass over both, rather than a give-up pass and a fault pass with a
    /// guard between them. Two passes meant the precedence lived in the call
    /// order and in a `contains` check rather than anywhere it could be read:
    /// a channel that gave up first never set a fault at all, so `/state`
    /// reported no fault for the most severe failure there is, and one that
    /// gave up second was announced twice.
    private func notifyChannelFaults(recorder: any RecordingProvider, now: Date) {
        let elapsed = now.timeIntervalSince(firstTickAt ?? now)
        for channel in [AudioChannel.mic, .app] {
            guard channel == .mic ? channels.mic : channels.app else { continue }
            let ages = channel == .mic ? micAges : appAges
            // A device change brought it back, so `/state` stops reporting a
            // stall that is over. The monitor re-arms itself on the same edge.
            if channel == .mic, !recorder.micCaptureStall.isActive, micFault == .stalled { micFault = nil }
            guard let fault = updateFaultMonitor(
                for: channel, ages: ages, recorder: recorder, elapsedSinceStart: elapsed, now: now,
            ) else { continue }
            switch channel {
            case .mic: micFault = fault
            case .app: appFault = fault
            }
            // "Never carried a non-zero sample in this recording" is what
            // separates a denied tap from one that died; see `faultMessage`.
            // Of a failed write the text says what either track knows of it.
            let diskIsFull = [recorder.micWriteFailure, recorder.appWriteFailure].contains(.diskFull)
            let alert = Self.captureAlert(
                channel: channel, fault: fault.isWriteFailure && diskIsFull ? .diskFull : fault,
                everCarriedSignal: ages.secondsSinceLastEnergy != nil,
                screenRecordingIsOn: screenRecordingIsOn(),
                stall: recorder.micCaptureStall.details,
                startTimedOut: channel == .mic && recorder.micCaptureStartTimedOut,
                appStartFailure: recorder.appCaptureStartFailure,
                otherApp: recorder.otherAppInCall,
            )
            // Whether it was then posted is logged by the notifier, which decides that.
            log.notice(Self.faultLogLine(channel: channel, fault: fault, ages: ages, elapsed: elapsed, window: faultWindow))
            // One notification for both tracks: the text speaks of the recording.
            if fault.isWriteFailure {
                guard !writeFailureNoticed else { continue }
                writeFailureNoticed = true
            }
            notifier.notify(title: alert.title, body: alert.body, urgency: alert.urgency)
        }
    }

    /// Tells the user once per recording that the microphone records the
    /// built-in mic's raw array (issue #1090), from the capture layer's
    /// recording-long latch, so a stretch that already ended is still told.
    /// Time-sensitive only the first time in a launch, see
    /// `micRawArrayPiercedFocus`.
    private func notifyMicRawArray(recorder: any RecordingProvider) {
        guard channels.mic, !micRawArrayNoticed, recorder.micEnteredRawArrayState else { return }
        micRawArrayNoticed = true
        let boosted = recorder.micRawArrayBoosted
        let alert = boosted ? Self.micRawArrayBoostedAlert : Self.micRawArrayAlert
        // A boosted track needs nothing done now: standard, and the launch's
        // time-sensitive notice stays unspent.
        let urgency: NotificationUrgency = boosted || micRawArrayPiercedFocus ? .standard : .timeSensitive
        if !boosted { micRawArrayPiercedFocus = true }
        log.notice(Self.micRawArrayLogLine(urgency: urgency, boosted: boosted))
        notifier.notify(title: alert.title, body: alert.body, urgency: urgency)
    }

    private func updateFaultMonitor(
        for channel: AudioChannel,
        ages: ChannelSignalAges,
        recorder: any RecordingProvider,
        elapsedSinceStart: TimeInterval,
        now: Date,
    ) -> ChannelFault? {
        let gaveUp = channel == .mic ? recorder.micCaptureGaveUp : recorder.appCaptureGaveUp
        // Only the app channel has a silent-track watchdog.
        let rebuildsExhausted = channel == .app && recorder.appSilentTrackWatchdogGaveUp
        let otherChannel: AudioChannel = channel == .mic ? .app : .mic
        // The window the monitors were built with, not the live setting: a
        // change mid-recording would otherwise judge the fault against one
        // threshold and its corroboration against another, and a corroboration
        // that was fresh a moment ago would expire retroactively.
        let corroborated = !isCallMissing && lastSpeechAt[otherChannel].map { speechAt in
            now.timeIntervalSince(speechAt) <= faultWindow
        } ?? false
        return switch channel {
        case .mic: micFaultMonitor.update(
                ages: ages, gaveUp: gaveUp, elapsedSinceStart: elapsedSinceStart,
                corroborated: corroborated, rebuildsExhausted: rebuildsExhausted,
                // Only the microphone stalls: the app tap's watchdog rebuilds
                // it but never releases it.
                stall: recorder.micCaptureStall,
                deliveryUnrecovered: recorder.micDeliveryUnrecovered,
                writeFailure: recorder.micWriteFailure,
            )

        case .app: appFaultMonitor.update(
                ages: ages, gaveUp: gaveUp, elapsedSinceStart: elapsedSinceStart,
                corroborated: corroborated, rebuildsExhausted: rebuildsExhausted,
                writeFailure: recorder.appWriteFailure,
                // Only the app tap has the noise-floor sensor (issue #699).
                // Read once per tick, so `/state` and the fault agree.
                noiseFloor: appNoiseFloorOnly,
                missesRunningCall: !isCallMissing && recorder.otherAppInCall != nil,
            )
        }
    }
}
