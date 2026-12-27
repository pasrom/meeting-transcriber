import Foundation

/// Phase machine that bounds a *single* capture-restart attempt (issue #588).
///
/// Why this exists: a restart attempt can enter an unbounded loop inside AVFAudio
/// and never return: any call can wait on a stuck audio server, and the case
/// seen in the field was `AVAudioEngine`. `-[AVAudioEngine inputNode]` on a fresh engine loops in
/// `AVAudioIOUnit_OSX::_GetHWFormat` when the per-process default-device
/// aggregate still holds dangling sub-device references to a Bluetooth device
/// that just vanished. The call cannot be cancelled, and in the field it returned
/// only when the device came back three hours later.
///
/// `CaptureRestartRetryPolicy` bounds how *many* attempts are made and is unaffected:
/// a restart that fails is the transient case it was built for. This type bounds
/// how *long* one attempt may take, and it makes the outcome safe if a wedged
/// attempt eventually returns:
///
/// - every attempt carries a generation, and a result whose generation is no
///   longer current is rejected rather than adopted,
/// - once an attempt has timed out, output-file creation is forbidden forever,
///   because the restart path recreates the WAV for writing when it finds no
///   open file, which would truncate the finished recording to zero,
/// - `stop()` learns that it must not touch the engine while an attempt is in
///   flight, since the wedged attempt holds the engine's mutex.
///
/// Pure value type so the whole transition table is unit-testable without an
/// engine, following `OutputDeviceChangeCoordinator` and `CaptureRestartRetryPolicy`.
struct RestartArbiter: Equatable {
    /// How long a single restart attempt may take before it counts as wedged.
    /// It bounds the microphone's first start too (issue #778), which also
    /// shows its number to the user (`MicStartLimits`).
    ///
    /// A healthy restart completes in roughly 300 ms (measured). How long a
    /// healthy first start takes is not measured; a Bluetooth profile switch
    /// or a first permission prompt may make it slower. The timeout only
    /// has to separate "never returns" from "slow", so it sits far above the
    /// healthy case: the cost of firing too early is a sacrificed microphone
    /// track on a Bluetooth renegotiation that would have succeeded.
    static let attemptTimeout: TimeInterval = 5.0

    enum Phase: Equatable {
        /// Nothing captured yet, or never started.
        case idle
        /// Capturing normally; no restart outstanding.
        case capturing
        /// A restart attempt, or the first start, was launched and has not
        /// reported back. It may be wedged, so nothing may touch the engine and no second attempt starts.
        case attemptInFlight(generation: Int)
        /// An attempt came back with an error and the next one is waiting out its
        /// backoff. A device change here is deliberately ignored: a flapping
        /// device would otherwise skip the pacing by supplying a fresh event.
        case backingOff
        /// An attempt succeeded and is waiting to be adopted. The work exists but
        /// is published to nothing yet, so a stop arriving now still wins.
        case committing(generation: Int)
        /// The track was abandoned, either because an attempt exceeded
        /// `attemptTimeout` or because the retry budget ran out. Terminal: the
        /// wedged thread and its engine are unrecoverable, and a further attempt
        /// in the same process can wedge again because HAL client state is
        /// process-global.
        case gaveUp
        /// The capture went without a buffer for the whole of
        /// `MicCaptureProgressPolicy.maxSecondsWithoutAudio` and released its
        /// engine. Unlike `gaveUp` nothing is wedged here, so a device change,
        /// the user switching the input or reconnecting a headset, may start it
        /// again. The output file stays open for that.
        case stalled
        /// The first start missed its deadline and has not come back (issue
        /// #1092). Like `gaveUp`, nothing may touch the engine it is in; unlike
        /// it, a return before `lateReturnWindowElapsed` shows that nothing is
        /// stuck, and leads to `recoveryPending`.
        case firstStartOverdue(generation: Int)
        /// The overdue first start came back and released its engine. One
        /// recovery attempt on a fresh session waits for `recoveryDue`, which
        /// the handler sends once the app tap in place delivered (issue #693), or
        /// for `recoveryWaitElapsed` if it never does.
        /// Nothing is in flight and no engine is held.
        case recoveryPending
        /// `stop()` was honoured. Terminal.
        case stopped
    }

    enum Event: Equatable {
        /// Capture started (or restarted) successfully.
        case startSucceeded
        /// The default input device changed underneath us.
        case deviceChanged
        /// A launched attempt reported back. Carries its own generation so a
        /// late report from a superseded attempt can be told apart.
        case attemptReturned(generation: Int, succeeded: Bool)
        /// A successful attempt reached the queue that owns publication and is
        /// asking to be adopted.
        case commitReady(generation: Int)
        /// The backoff elapsed. Carries no generation because every control event
        /// except `attemptReturned` arrives on the main queue, so at most one
        /// retry timer exists per backoff.
        case retryDue
        /// The retry budget ran out on attempts that all came back with errors.
        /// Deliberately distinct from `attemptTimedOut`, which is generation
        /// scoped and only meaningful for an attempt that never returned.
        case retryBudgetExhausted
        /// The watchdog for `generation` fired.
        case attemptTimedOut(generation: Int)
        /// The capture has not delivered within its current first-buffer
        /// deadline (`MicCaptureProgressPolicy`). Rebuild it.
        case progressDeadlineElapsed
        /// The capture has gone without a buffer for the whole budget, across
        /// however many restarts and rebuilds. Release it until a device
        /// change.
        case progressBudgetExhausted
        /// `stop()` was called.
        case stopRequested
        /// `start()` is bringing up the capture's first engine (issue #778). It
        /// runs as an attempt, because the call that wedges a restart is the
        /// call that brings up the first engine too, and nothing else bounded
        /// it: the first start ran on the main queue, so a wedge there froze
        /// the whole app until it was quit.
        case firstStartRequested
        /// The overdue first start for `generation` still has not come back
        /// after the window it was given to. Gives the microphone up for good.
        case lateReturnWindowElapsed(generation: Int)
        /// A recording's first app tap is due and `start()` has already
        /// returned (issue #693): `.retryDue`, but its attempts may miss the
        /// deadline once. Nothing sends it yet.
        case settledStartDue
        /// The recovery of an overdue first start may launch now.
        case recoveryDue
        /// The recovery of an overdue first start, or a retry of it, waited its
        /// whole bound for the app tap to deliver. Gives the microphone up for
        /// good.
        case recoveryWaitElapsed
    }

    enum Action: Equatable {
        case ignore
        /// Launch a restart attempt tagged with this generation.
        case launchAttempt(generation: Int)
        /// The attempt's result is good; hand it to the queue that publishes.
        case commit
        /// Publish the attempt's result now.
        case adopt
        /// Discard the attempt's result and let it tear down whatever it built.
        /// It must not touch shared state.
        case rejectStale
        /// `rejectStale` for an overdue first start that came back: discard it
        /// the same way, then recover with a new attempt (`recoveryDue`).
        case rejectStaleAndRecover
        /// The attempt missed its deadline and may still come back: leave
        /// everything alone until `lateReturnWindowElapsed`.
        case awaitLateReturn
        /// The track is abandoned: either an attempt never returned, or the retry
        /// budget ran out on attempts that did. Seal the session and notify; a
        /// channel that owns an output file also finalizes it. Never retry.
        case giveUp
        /// The attempt returned an error. The existing backoff budget applies.
        case retry
        /// The capture stalled: release its engine, keep its file, tell the
        /// user. Recoverable, unlike `giveUp`.
        case stall
        /// Normal `stop()`: touching the engine is safe.
        case teardown
        /// `stop()` after a stall: the engine was released when it stalled, so
        /// there is nothing to tear down and nothing wedged either.
        case nothingToRelease
        /// A restart the progress watchdog stands behind, a rebuild or a
        /// revival, ran out of retries on attempts that all came back with
        /// errors. Nothing is wedged and every engine is already released, so
        /// the capture stalls, keeps its file and tells the user, and the next
        /// device change may start it again, instead of ending for the
        /// recording.
        case returnToStall
        /// `stop()` while wedged or after giving up: seal the state and leave the
        /// engine alone, or the caller wedges too.
        case sealAndSkipEngine
        /// The first start came back with an error. Not a retry: `start()` is
        /// still waiting for this answer and throws it to its caller, which
        /// owns what happens next. Nothing is outstanding afterwards.
        case startFailed
    }

    private(set) var phase: Phase = .idle
    private var generation = 0
    /// The attempt in flight or backing off was launched by the progress
    /// watchdog, a rebuild or the revival of a stalled capture, rather than
    /// by a device change. Decides where running out of retries leads:
    /// `.stalled` for those, terminal `.gaveUp` for a device-change restart,
    /// as before the watchdog existed.
    private var recoverable = false
    /// The attempt in flight is the capture's first start. Decides only what
    /// a failure that came back leads to. Set by every launch, so a restart
    /// failing later is retried as before.
    private var firstStart = false
    /// The recording's first app tap is still being built, and may miss the
    /// deadline once: `AudioDeviceStart` may be waiting for the first "Audio
    /// Recording" question, which takes as long as the user does.
    private var mayBeLate = false
    /// It did, and is still out. The phase stays `.attemptInFlight`, because
    /// the same holds as for any attempt that is out.
    private var isLate = false

    /// Whether the attempt out now, or backing off, is a rebuild or revival:
    /// its failures are retried until the progress watchdog's budget is spent
    /// rather than for the retry schedule's count.
    var retriesUntilBudgetSpent: Bool {
        recoverable
    }

    /// False once the session is sealed. The restart path creates the output file
    /// whenever it finds none open, so a late-returning wedged attempt would
    /// otherwise overwrite a recording that was already finalized.
    var mayCreateOutputFile: Bool {
        switch phase {
        case .idle, .capturing, .attemptInFlight, .backingOff, .committing, .stalled: true
        case .gaveUp, .stopped, .firstStartOverdue, .recoveryPending: false
        }
    }

    /// True only while capture is actually running: the render-thread tap block
    /// uses this to short-circuit once a restart, a give-up or a stop has begun.
    var isCapturing: Bool {
        phase == .capturing
    }

    /// Whether audio the engine of `generation` captured belongs in the track.
    /// Not that of an engine a restart replaced, whose last block can still be
    /// on its way when the next one captures; but that of the one a stop
    /// ended, whose last blocks arrive after the stop sealed the session.
    func takesAudio(of generation: Int) -> Bool {
        generation == self.generation && (phase == .capturing || (phase == .stopped && stoppedWhileCapturing))
    }

    private var stoppedWhileCapturing = false

    /// Whether a HAL read for the capture event log is safe now. Not while an
    /// attempt is in flight or overdue, which may be wedged inside coreaudiod holding
    /// what the read would wait on, and not after a give-up, which may have
    /// left such a thread behind for good (issue #588). Only an optional
    /// field depends on it; the event is recorded either way.
    var mayReadDeviceState: Bool {
        switch phase {
        case .attemptInFlight, .firstStartOverdue: false
        default: !deviceReadsRefused
        }
    }

    /// Set by a give-up, and by a stop that leaves an attempt outstanding or
    /// follows a give-up: the stop moves the phase to `.stopped`, but the
    /// thread such an attempt may have left in coreaudiod stays. Lasts for
    /// the life of the handler; each recording builds new handlers.
    private var deviceReadsRefused = false

    mutating func handle(_ event: Event) -> Action {
        if let action = handleFirstStartDeadline(event) { return action }
        switch (phase, event) {
        case (.idle, .startSucceeded), (.capturing, .startSucceeded):
            phase = .capturing
            return .ignore

        // The progress watchdog launches through here rather than around it,
        // because the attempt it would race may be wedged inside AVFAudio and a
        // second one would leak another thread into the same loop. A stalled
        // capture has released its engine and nothing is in flight, so a device
        // change may start it again. The first start launches here too: the
        // call that wedges a restart is the one that brings up the first
        // engine (issue #778). So does the recovery of a first start that
        // came back after its deadline (issue #1092): it is a restart from
        // here on, retried and bounded like one.
        case (.capturing, .deviceChanged), (.capturing, .retryDue), (.backingOff, .retryDue),
             (.capturing, .progressDeadlineElapsed), (.stalled, .deviceChanged), (.idle, .firstStartRequested),
             (.recoveryPending, .recoveryDue), (.capturing, .settledStartDue):
            if phase == .stalled || event == .progressDeadlineElapsed { recoverable = true }
            firstStart = event == .firstStartRequested
            generation += 1
            phase = .attemptInFlight(generation: generation)
            return .launchAttempt(generation: generation)

        case let (.attemptInFlight(current), .attemptReturned(reported, succeeded)) where reported == current:
            if succeeded {
                phase = .committing(generation: current)
                return .commit
            }
            // A failed first start goes back to its caller, not into a backoff.
            phase = firstStart ? .idle : .backingOff
            return firstStart ? .startFailed : .retry

        case let (.committing(current), .commitReady(reported)) where reported == current:
            (recoverable, mayBeLate) = (false, false)
            phase = .capturing
            return .adopt

        case (.capturing, .progressBudgetExhausted):
            phase = .stalled
            return .stall

        case (.stalled, .stopRequested), (.recoveryPending, .stopRequested):
            phase = .stopped
            return .nothingToRelease

        // Only failures that came back: a rebuild or revival that wedges still
        // times out into `.gaveUp` above, because its thread may hold the
        // engine mutex.
        case (.backingOff, .retryBudgetExhausted) where recoverable:
            recoverable = false
            phase = .stalled
            return .returnToStall

        case (.backingOff, .retryBudgetExhausted):
            phase = .gaveUp
            deviceReadsRefused = true
            return .giveUp

        case (.attemptInFlight, .stopRequested), (.gaveUp, .stopRequested), (.firstStartOverdue, .stopRequested):
            phase = .stopped
            deviceReadsRefused = true
            return .sealAndSkipEngine

        // Nothing holds the engine here: either no attempt is outstanding, or the
        // one that was has already returned. Sealing instead would leave a live
        // engine running until deinit.
        case (.idle, .stopRequested), (.capturing, .stopRequested),
             (.backingOff, .stopRequested), (.committing, .stopRequested):
            stoppedWhileCapturing = phase == .capturing
            phase = .stopped
            return .teardown

        // A result from an attempt that is no longer the current one. Reachable
        // hours later: the wedged call does return if the device comes back.
        case (_, .attemptReturned), (_, .commitReady):
            return .rejectStale

        // A watchdog whose attempt already reported back, or any control event in
        // a sealed session.
        case (_, .attemptTimedOut), (_, .deviceChanged), (_, .startSucceeded),
             (_, .stopRequested), (_, .retryDue), (_, .retryBudgetExhausted),
             (_, .progressDeadlineElapsed), (_, .progressBudgetExhausted), (_, .firstStartRequested),
             (_, .lateReturnWindowElapsed), (_, .recoveryDue), (_, .recoveryWaitElapsed),
             (_, .settledStartDue):
            return .ignore
        }
    }

    /// The first start's deadline and what follows it (issues #778, #1092),
    /// split out of `handle`. Nil leaves the event to the main table.
    private mutating func handleFirstStartDeadline(_ event: Event) -> Action? {
        switch (phase, event) {
        case (.capturing, .settledStartDue):
            mayBeLate = true
            return nil // launched by the main table

        case let (.attemptInFlight(current), .attemptTimedOut(reported)) where reported == current && mayBeLate:
            (mayBeLate, isLate) = (false, true)
            return .awaitLateReturn

        // Whatever it built was built before the user answered or the audio
        // server came back, so it counts as failed and a new attempt follows.
        case let (.attemptInFlight(current), .attemptReturned(reported, _)) where reported == current && isLate:
            isLate = false
            phase = .backingOff
            return .retry

        case let (.attemptInFlight(current), .lateReturnWindowElapsed(reported)) where reported == current && isLate:
            phase = .gaveUp
            deviceReadsRefused = true
            return .giveUp

        // Only an attempt that is still outstanding can time out. Once it has
        // returned, the generation still matches for a moment while the commit
        // hops queues; letting the match win there would kill a healthy
        // restart. A first start that times out may still come back (issue
        // #1092); `start()` throws either way.
        case let (.attemptInFlight(current), .attemptTimedOut(reported)) where reported == current:
            phase = firstStart ? .firstStartOverdue(generation: current) : .gaveUp
            deviceReadsRefused = phase == .gaveUp
            return .giveUp

        // It came back: nothing is stuck, so recover. Once only: the recovery
        // launches with `firstStart` cleared, so if it times out in turn it
        // lands in terminal `.gaveUp` and its own late return is plain
        // `rejectStale`.
        case let (.firstStartOverdue(current), .attemptReturned(reported, _)) where reported == current:
            phase = .recoveryPending
            return .rejectStaleAndRecover

        case let (.firstStartOverdue(current), .lateReturnWindowElapsed(reported)) where reported == current:
            phase = .gaveUp
            deviceReadsRefused = true
            return .giveUp

        case (.recoveryPending, .recoveryWaitElapsed), (.backingOff, .recoveryWaitElapsed):
            phase = .gaveUp
            deviceReadsRefused = true
            return .giveUp

        default:
            return nil
        }
    }
}
