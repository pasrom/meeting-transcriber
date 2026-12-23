import CoreAudio
import Foundation
import os

/// Owns the three things the silent-track instrumentation needs that a value
/// type cannot hold: a queue the HAL reads may safely block on, a guard so a
/// read that never returns costs one parked thread instead of a growing pile,
/// and the observer's state, which the write queue updates and the main queue
/// reads at stop (issue #672).
///
/// One object rather than four stored properties on `AppAudioCapture`, which is
/// close enough to the 600-line lint cap that four would not fit.
///
/// **Why a dedicated queue.** The reads cannot go on `writeQueue`: that is the
/// IOProc's delivery queue, and `AppTapSession.destroy()` drains it with a
/// `sync`, so a HAL call wedged there would wedge every capture teardown and
/// restart behind it, which is the shape of issue #588. They cannot go on the
/// main queue for the same reason one step worse. And they must not go on
/// `restartQueue`, which is bounded by `RestartArbiter` for work that owns HAL
/// resources; a diagnostic sharing it could delay a restart that matters.
final class SilentTrackDiagnostics: @unchecked Sendable {
    /// One probe's worth of readings. Grouped rather than returned separately
    /// so both travel the same queue, the same in-flight guard and the same
    /// reason: the device state is only ever interesting next to the process
    /// state, and a second mechanism for it would have to re-earn the wedge
    /// protection this one already has (issue #693).
    struct ProbeSnapshot: Sendable, Equatable {
        let processes: [ProcessOutputState]
        /// Nil when there is no aggregate to ask about, which is every probe
        /// taken while no tap is installed.
        let device: AggregateRunState?
        /// The helpers the tap left out, empty unless the probe asked about
        /// them and there were any (issue #1096). Never part of `processes`:
        /// see `DroppedHelperState` for why the watchdog must not see them.
        var droppedHelpers: [DroppedHelperState] = []
    }

    typealias Probe = @Sendable ([TappedProcess], AudioObjectID) -> ProbeSnapshot

    /// The reading that ships. Both halves are synchronous HAL round trips, so
    /// this must only ever be called on the queue below.
    static let readAll: Probe = { processes, aggregateID in
        ProbeSnapshot(
            processes: ProcessOutputProbe.readAll(processes),
            device: aggregateID == kAudioObjectUnknown
                ? nil : AggregateRunProbe.read(aggregateID: aggregateID),
        )
    }

    /// What a probe request came to. `skipped` is reported rather than swallowed
    /// because the reason it happens is a read still inside coreaudiod, which is
    /// the failure class this whole object is shaped around: without a line, a
    /// wedged first probe would silence every later one for the whole recording
    /// and the log would simply be missing, with nothing saying why.
    enum Outcome: Equatable {
        case read(ProbeSnapshot)
        case skipped
    }

    /// Called on the diagnostics queue with the reason the probe was taken and
    /// what came of it, except for `skipped`, which is reported inline on the
    /// caller's thread because no work was queued. Injected rather than logging
    /// here so the wording and the privacy annotations stay next to the other
    /// capture logging, and so a test can assert without reading the system log.
    typealias Sink = @Sendable (String, Outcome) -> Void

    private let queue = DispatchQueue(
        label: "com.meetingtranscriber.audiotap.diagnostics", qos: .utility,
    )
    private let probe: Probe
    private let sink: Sink

    /// The helpers `ChromiumHelperFilter` left out of this capture's tap, the
    /// same for every tap the capture builds, since a restart taps the same pids.
    let droppedHelpers: [DroppedHelper]

    typealias DroppedHelperProbe = @Sendable ([DroppedHelper]) -> [DroppedHelperState]

    private let droppedHelperProbe: DroppedHelperProbe

    /// The observer and the in-flight flag, behind one lock. Scoped access
    /// rather than a queue hop because `observe` is called from the IOProc's
    /// write queue and must not hop anywhere, and `withLock` rather than a bare
    /// lock because it makes an unbalanced early return structurally impossible.
    /// Same primitive its neighbours use for a state machine behind a lock.
    private struct State {
        var observer = SilentTrackObserver()
        var probeInFlight = false
        /// The processes of the most recently installed tap. The stop summary
        /// cannot read them off the session: `.stopAndRetry` clears it before
        /// any restart attempt launches, and only adoption puts one back, so on
        /// every give-up and mid-restart stop the session is nil. That is
        /// exactly the recording whose process state is worth having.
        var lastInstalledProcesses: [TappedProcess] = []
        /// The aggregate of the most recently installed tap, for the same
        /// reason as the processes above: at stop the session is often gone.
        var lastInstalledAggregateID = AudioObjectID(kAudioObjectUnknown)
        /// The silent-track watchdog's state, nil unless the user opted in.
        /// Nil rather than a disabled policy so that "off" holds no state at
        /// all and every watchdog entry point below is a no-op by construction.
        /// Behind the same lock as the observer because it is ticked on the
        /// write queue and concluded on the diagnostics queue.
        var watchdog: SilentTrackWatchdogPolicy?
        /// Bumped by every adoption, so the watchdog can tell whether the tap
        /// it judged is still the one installed.
        var installGeneration = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The deadlines armed for the capture attempt currently installed, held so
    /// the first buffer and teardown can disarm them. Kept out of `State` and
    /// behind its own lock because `DispatchWorkItem` is not `Sendable` and
    /// `State` has to stay so; this class is already `@unchecked Sendable`, and
    /// cancelling a work item is documented as safe from any thread.
    private let armedLock = NSLock()
    private var armedNoBufferProbes: [DispatchWorkItem] = []
    private var armedNoBufferReread: DispatchWorkItem?
    /// Bumped by every arming and every disarming, under `armedLock`. A probe
    /// carries the value it was armed with and hands its reading to the
    /// watchdog only while that is still the current one. Cancelling the work
    /// item cannot stop a probe whose read is already inside coreaudiod, and a
    /// first buffer, a teardown or a newer tap's arming that lands during that
    /// read would otherwise put the tap installed now on trial for a reading
    /// taken about the one before it (issue #693).
    private var noBufferArming = 0

    /// How a deadline is armed. Nil means the diagnostics queue's own
    /// `asyncAfter`, which is what production uses; a test injects one so it
    /// decides when each deadline is reached. Proving a probe did *not* fire by
    /// sleeping past a real five-second deadline is a coin toss on a loaded
    /// machine, not an assertion.
    typealias DelayedWork = @Sendable (TimeInterval, DispatchWorkItem) -> Void

    private let delayedWork: DelayedWork?

    init(
        probe: @escaping Probe = SilentTrackDiagnostics.readAll,
        sink: @escaping Sink,
        delayedWork: DelayedWork? = nil,
        droppedHelpers: [DroppedHelper] = [],
        droppedHelperProbe: @escaping DroppedHelperProbe = { DroppedHelperState.readAll($0) },
    ) {
        self.probe = probe
        self.sink = sink
        self.delayedWork = delayedWork
        self.droppedHelpers = droppedHelpers
        self.droppedHelperProbe = droppedHelperProbe
    }

    /// Arm one probe per offset, replacing anything a previous attempt armed.
    ///
    /// Called from `startCapture()`, so a device-change restart re-arms rather
    /// than stacking: without the replacement the old attempt's deadlines would
    /// keep firing against an aggregate that no longer exists, and every rebuild
    /// would add another set.
    ///
    /// The processes and the aggregate are captured by value for the same
    /// reason the IOProc block captures its session: a deadline that outlives
    /// its own attempt must report the aggregate it was armed for, not whatever
    /// the newest attempt installed.
    ///
    /// `then` hears each probe's reading on the diagnostics queue, after the
    /// sink has logged it, with the offset the probe fired at: the watchdog
    /// acts on the read the log shows, not on a second one. Only while the
    /// probe's arming is still the current one, see `noBufferArming`.
    ///
    /// `rereads` go on after the last offset, see `NoBufferRereads`.
    func scheduleNoBufferProbes(
        _ processes: [TappedProcess],
        aggregateID: AudioObjectID,
        schedule: NoFirstBufferProbeSchedule = .production,
        rereads: NoBufferRereads? = nil,
        then: (@Sendable (_ afterSeconds: TimeInterval, _ snapshot: ProbeSnapshot) -> Void)? = nil,
    ) {
        // One critical section for disarming the old set, taking the new
        // arming and storing the new set, so no disarm can land between them.
        armedLock.lock()
        let previous = armedNoBufferProbes + [armedNoBufferReread].compactMap(\.self)
        armedNoBufferReread = nil
        noBufferArming += 1
        let arming = noBufferArming
        let items = schedule.offsets.map { offset in
            let reason = schedule.reason(after: offset)
            return (offset, DispatchWorkItem { [weak self] in
                guard let self else { return }
                var hook: (@Sendable (ProbeSnapshot) -> Void)?
                if let then {
                    hook = { snapshot in
                        guard self.noBufferProbesStillArmed(arming) else { return }
                        then(offset, snapshot)
                        if let rereads { self.armReread(rereads, of: processes, arming: arming) }
                    }
                }
                probeAsync(processes, aggregateID: aggregateID, reason: reason, readDroppedHelpers: true, then: hook)
            })
        }
        armedNoBufferProbes = items.map(\.1)
        armedLock.unlock()
        for item in previous {
            item.cancel()
        }
        for (offset, item) in items {
            arm(item, after: offset, on: queue)
        }
    }

    /// Quiet extra readings of a tap that has still not delivered: asked after
    /// each scheduled probe and each reread whether another one is wanted, and
    /// again when it is due, so a capture that never wants one never takes one.
    struct NoBufferRereads: Sendable {
        let every: TimeInterval
        let isWanted: @Sendable () -> Bool
        /// Hears the reading on the diagnostics queue.
        let then: @Sendable (ProbeSnapshot) -> Void
    }

    /// Arm the next reread unless one is pending. Skipped behind a read that is
    /// still outstanding, it tries again an interval later.
    private func armReread(_ rereads: NoBufferRereads, of processes: [TappedProcess], arming: Int) {
        guard rereads.isWanted() else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            armedLock.withLock { if noBufferArming == arming { armedNoBufferReread = nil } }
            // A probe in between may have settled it.
            guard rereads.isWanted() else { return }
            // No aggregate: only the processes are asked about.
            let started = probeAsync(
                processes, aggregateID: AudioObjectID(kAudioObjectUnknown), reason: "reread", reportToSink: false,
            ) { [weak self] snapshot in
                guard let self, noBufferProbesStillArmed(arming) else { return }
                rereads.then(snapshot)
                armReread(rereads, of: processes, arming: arming)
            }
            if !started { armReread(rereads, of: processes, arming: arming) }
        }
        let isNext = armedLock.withLock {
            guard noBufferArming == arming, armedNoBufferReread == nil else { return false }
            armedNoBufferReread = item
            return true
        }
        if isNext { arm(item, after: rereads.every, on: queue) }
    }

    /// Whether the probes armed as `arming` are still the armed ones: no
    /// first buffer, teardown or newer arming has happened since.
    private func noBufferProbesStillArmed(_ arming: Int) -> Bool {
        armedLock.lock()
        defer { armedLock.unlock() }
        return noBufferArming == arming
    }

    /// Disarm every pending probe. Called when the first buffer arrives, which
    /// is why a healthy recording emits none of these lines, and again on
    /// teardown so a destroyed aggregate is never read.
    func cancelNoBufferProbes() {
        armedLock.lock()
        let pending = armedNoBufferProbes + [armedNoBufferReread].compactMap(\.self)
        armedNoBufferProbes = []
        armedNoBufferReread = nil
        noBufferArming += 1
        armedLock.unlock()
        for item in pending {
            item.cancel()
        }
    }

    /// Feed one tick's signal ages and hand back the edge, if this tick is one.
    /// Called on the write queue.
    func observe(_ ages: ChannelSignalAges) -> SilentTrackObserver.Event? {
        state.withLock { $0.observer.observe(ages) }
    }

    /// What the stop summary reports. Safe from any thread.
    var counters: (zeroRuns: Int, longestZeroRun: TimeInterval) {
        state.withLock { ($0.observer.zeroRuns, $0.observer.longestZeroRun) }
    }

    /// The processes of the most recently installed tap, which is what the stop
    /// summary asks about. See `State.lastInstalledProcesses`.
    var lastInstalledProcesses: [TappedProcess] {
        state.withLock { $0.lastInstalledProcesses }
    }

    /// The aggregate of the most recently installed tap. See
    /// `State.lastInstalledAggregateID`.
    var lastInstalledAggregateID: AudioObjectID {
        state.withLock { $0.lastInstalledAggregateID }
    }

    /// Turn the silent-track watchdog on for this capture (issue #672). Called
    /// once, from `AppAudioCapture`'s init, before any buffer can tick it.
    func armWatchdog() {
        state.withLock { $0.watchdog = SilentTrackWatchdogPolicy() }
    }

    /// Run one step of the armed watchdog under the lock, in place. Every
    /// entry point below goes through here, and each body reaches the policy
    /// through optional chaining, so with the watchdog off (nil) nothing runs
    /// and nothing changes. Unchecked because the body is generic: every
    /// caller runs a few value-type mutations and returns plain values.
    @discardableResult
    private func withWatchdog<T>(_ body: (inout SilentTrackWatchdogPolicy?, Int) -> T?) -> T? {
        state.withLockUnchecked { state in
            body(&state.watchdog, state.installGeneration)
        }
    }

    /// Feed one tick into the watchdog. Called on the write queue. The
    /// generation says which installed tap the tick judged, so a rebuild
    /// decided on it can be refused once another tap has replaced it.
    func watchdogTick(
        _ ages: ChannelSignalAges, now: TimeInterval,
    ) -> (event: SilentTrackWatchdogPolicy.TickEvent, generation: Int)? {
        withWatchdog { watchdog, generation in
            watchdog?.tick(ages, now: now).map { ($0, generation) }
        }
    }

    /// Decide on a no-first-buffer probe's reading. Called on the diagnostics
    /// queue. The generation is the tap installed when the reading came back:
    /// an adoption that lands between it and the re-check on the main queue
    /// drops the request as `tapReplaced`, and the next probe asks again. Nil
    /// when the policy opened nothing or the watchdog is off. See
    /// `SilentTrackWatchdogPolicy.noFirstBuffer`.
    func watchdogNoFirstBuffer(
        afterSeconds: TimeInterval, anyRunningOutput: Bool, now: TimeInterval,
    ) -> (result: SilentTrackWatchdogPolicy.CheckResult, generation: Int)? {
        withWatchdog { watchdog, generation in
            watchdog?.noFirstBuffer(afterSeconds: afterSeconds, anyRunningOutput: anyRunningOutput, now: now)
                .map { ($0, generation) }
        }
    }

    /// Close the open check. Called on the diagnostics queue.
    func watchdogConclude(anyRunningOutput: Bool) -> SilentTrackWatchdogPolicy.CheckResult? {
        withWatchdog { watchdog, _ in watchdog?.conclude(anyRunningOutput: anyRunningOutput) }
    }

    /// Re-check a requested rebuild on the main queue; nil means go ahead.
    /// See `SilentTrackWatchdogPolicy.beginRebuild`.
    func watchdogBeginRebuild(
        _ ages: ChannelSignalAges, judgedGeneration: Int, captureRunning: Bool, now: TimeInterval,
    ) -> SilentTrackWatchdogPolicy.Abandoned? {
        withWatchdog { watchdog, generation in
            guard watchdog != nil else { return .captureNotRunning }
            return watchdog?.beginRebuild(
                ages, sameTap: generation == judgedGeneration, captureRunning: captureRunning, now: now,
            )
        }
    }

    func watchdogRebuildStarted(now: TimeInterval) -> Int? {
        withWatchdog { watchdog, _ in watchdog?.rebuildStarted(now: now) }
    }

    func watchdogRebuildNotStarted() {
        withWatchdog { watchdog, _ in watchdog?.rebuildNotStarted() }
    }

    /// A restart gave up; returns the watchdog rebuild it ended, if one was
    /// open. See `SilentTrackWatchdogPolicy.restartGaveUp`.
    func watchdogRestartGaveUp() -> Int? {
        withWatchdog { watchdog, _ in watchdog?.restartGaveUp() }
    }

    /// See `SilentTrackWatchdogPolicy.rebuiltTapInstalled`.
    func watchdogRebuiltTapInstalled(now: TimeInterval) -> (rebuild: Int, install: Int)? {
        withWatchdog { watchdog, _ in watchdog?.rebuiltTapInstalled(now: now) }
    }

    /// See `SilentTrackWatchdogPolicy.rebuiltTapRemoved`.
    func watchdogRebuiltTapRemoved() {
        withWatchdog { watchdog, _ in watchdog?.rebuiltTapRemoved() }
    }

    /// See `SilentTrackWatchdogPolicy.rebuiltTapDeadlinePassed`.
    func watchdogRebuiltTapDeadlinePassed(
        rebuild: Int, install: Int, ages: ChannelSignalAges, now: TimeInterval,
    ) -> SilentTrackWatchdogPolicy.DeadlineOutcome? {
        withWatchdog { watchdog, _ in
            watchdog?.rebuiltTapDeadlinePassed(rebuild: rebuild, install: install, ages: ages, now: now)
        }
    }

    /// See `SilentTrackWatchdogPolicy.outputDeviceChanged`.
    func watchdogOutputDeviceChanged(
        _ ages: ChannelSignalAges, now: TimeInterval,
    ) -> SilentTrackWatchdogPolicy.DeviceChangeOutcome? {
        withWatchdog { watchdog, _ in watchdog?.outputDeviceChanged(ages, now: now) }
    }

    /// Run `work` after `delay` on a queue of its own, through the same
    /// injected scheduler as the no-first-buffer probes. Not the diagnostics
    /// queue: process-state reads run on it synchronously, and one wedged
    /// inside coreaudiod (issue #588) would hold back the deadline that closes
    /// a rebuild whose tap never delivered. The work needs no HAL access. Not
    /// cancelled by a stop or a newer installation: the policy decides whether
    /// the deadline still means anything when it lands.
    func scheduleWatchdogDeadline(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        arm(DispatchWorkItem(block: work), after: delay, on: Self.deadlineQueue)
    }

    private static let deadlineQueue = DispatchQueue(label: "com.meetingtranscriber.audiotap.watchdog-deadline")

    /// Run `item` on `queue` after `delay`, or hand it to the injected
    /// scheduler, which then decides when it runs.
    private func arm(_ item: DispatchWorkItem, after delay: TimeInterval, on queue: DispatchQueue) {
        if let delayedWork {
            delayedWork(delay, item)
        } else {
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    func watchdogClaimSkipLine() -> Bool {
        withWatchdog { watchdog, _ in watchdog?.claimSkipLine() } ?? false
    }

    /// See `SilentTrackWatchdogPolicy.abandonCheck`.
    func watchdogAbandonCheck() {
        withWatchdog { watchdog, _ in watchdog?.abandonCheck() }
    }

    /// Called from `AppAudioCapture.stop()`, before the stop summary.
    func stopWatchdog() {
        withWatchdog { watchdog, _ in watchdog?.stop() }
    }

    /// True once the recording stopped, and when the watchdog was never armed.
    var watchdogStopped: Bool {
        state.withLock { $0.watchdog?.stopped ?? true }
    }

    /// What the stop summary reports, nil when the watchdog was never armed.
    var watchdogCounters: SilentTrackWatchdogPolicy.Counters? {
        state.withLock { $0.watchdog?.counters }
    }

    /// Called from the tap adoption, on the main queue.
    func remember(_ processes: [TappedProcess], aggregateID: AudioObjectID) {
        state.withLock { state in
            state.lastInstalledProcesses = processes
            state.lastInstalledAggregateID = aggregateID
            state.installGeneration += 1
        }
    }

    /// Take a process-state reading off every hot queue, unless one is already
    /// running. Returns whether this call started one, which is what makes the
    /// guard assertable.
    ///
    /// `reportToSink` false keeps the outcome out of the log, a skip included,
    /// which is how a caller with its own log budget stays inside it; that
    /// caller owns the skip line `Outcome` asks for. `then` hears the snapshot
    /// on the diagnostics queue after the sink, and is how the watchdog acts on
    /// the same read the log shows rather than taking a second one.
    ///
    /// `readDroppedHelpers` adds the left-out helpers to the snapshot. Only
    /// the probes taken while the track is not delivering signal ask: at start
    /// and at stop nothing is expected to render (`NoFirstBufferProbeSchedule`).
    @discardableResult
    func probeAsync(
        _ processes: [TappedProcess],
        aggregateID: AudioObjectID,
        reason: String,
        reportToSink: Bool = true,
        readDroppedHelpers: Bool = false,
        then: (@Sendable (ProbeSnapshot) -> Void)? = nil,
    ) -> Bool {
        let started = state.withLock { state -> Bool in
            guard !state.probeInFlight else { return false }
            state.probeInFlight = true
            return true
        }
        guard started else {
            if reportToSink {
                sink(reason, .skipped)
            }
            return false
        }

        // Strongly, deliberately. The stop probe is requested from
        // `AppAudioCapture.stop()`, and `AudioCaptureSession.stop()` releases the
        // capture object a few statements later, before this queue gets to run
        // the block: with a weak reference the stop reading was lost almost every
        // time. Holding self here costs a queue, two closures and a lock until
        // the read returns, which is the same lifetime a wedged read already has.
        let dropped = readDroppedHelpers ? droppedHelpers : []
        queue.async {
            var snapshot = self.probe(processes, aggregateID)
            // Before the guard is cleared, so a read wedged on a helper is
            // covered by it just as one wedged on a tapped process is. Also
            // before `then`, so the no-first-buffer decision the watchdog takes
            // through it waits on these reads. Acceptable: per helper they are
            // one `proc_name`, one pid translation and, only for a helper with
            // a process object, one `isRunningOutput` read, and a wedged read
            // holds that decision back the same way a wedged tapped-process
            // read already does.
            if !dropped.isEmpty {
                snapshot.droppedHelpers = self.droppedHelperProbe(dropped)
            }
            // Cleared as soon as the read is back, before the sink hears of it,
            // so the guard means exactly what `Outcome.skipped` says: a read
            // still inside coreaudiod, never a line still being written. A
            // caller the sink wakes can therefore start the next probe straight
            // away. Reads still never overlap, since the queue is serial; the
            // flag only ever bounds how many blocks a wedged read can collect
            // behind it, and a clear the read must return to reach keeps that.
            self.state.withLock { $0.probeInFlight = false }
            if reportToSink {
                self.sink(reason, .read(snapshot))
            }
            then?(snapshot)
        }
        return true
    }
}
