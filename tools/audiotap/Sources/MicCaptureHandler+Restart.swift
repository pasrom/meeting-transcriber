@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// The device-change restart path, split out of `MicCaptureHandler.swift` to keep
/// it under the 600-line lint cap (same pattern as `+Timeline`).
///
/// Everything here exists because a restart attempt can fail to return at all
/// (issue #588): `-[AVAudioEngine inputNode]` loops inside AVFAudio when the
/// default-device aggregate still references a Bluetooth device that just
/// vanished, holds the engine mutex while doing so, and cannot be cancelled.
/// Attempts therefore run off the main queue, carry a generation, and are bounded
/// by a deadline rather than only by a retry count.
extension MicCaptureHandler {
    /// A device change may launch at most one restart attempt, and the arbiter
    /// is what enforces that: an attempt already in flight may be wedged, and
    /// starting a second one would leak another thread into the same loop.
    ///
    /// `fromConfigurationChange` says the engine raised it rather than the
    /// system input changing. Only that ends a storm (below): a switch of the
    /// input is the user acting, often on a notification, and always gets its
    /// restart.
    ///
    /// `reason` names a caller's own trigger for the event log, the delivery
    /// watch's; otherwise the reason follows from the change and the phase.
    @discardableResult
    func handleDeviceChange(fromConfigurationChange: Bool = false, reason: CaptureRestartReason? = nil) -> Bool {
        let isDeviceAvailable = selectedDeviceUID
            .map { startSeams.resolveDeviceID($0) != kAudioObjectUnknown } ?? false
        // A capture that stalled for lack of audio released its engine and is
        // waiting for exactly this: a new device is the one thing that may
        // bring it back (see `+Progress`).
        let stalled = arbiter.withLock { $0.phase == .stalled }
        // Only a change of the input revives. A configuration change cannot
        // reach a stalled capture through its observer, which the stall
        // removed, and if one ever did it would be the storm it stalled for.
        if stalled, fromConfigurationChange { return false }
        guard !stalled || mayRevive else { return false }
        // A storm is ended here, at its next restart, once it has gone the
        // whole budget without audio, rather than at the adoption before:
        // that engine gets its first deadline, and a storm that settles just
        // past the budget keeps the engine it settled on.
        if fromConfigurationChange, !stalled, isRecording, isSilentPastBudget {
            stallSilentCapture()
            return false
        }
        let action = MicRestartPolicy.decideRestart(
            isRecording: isRecording || stalled,
            // The arbiter owns "an attempt is outstanding" now, including the
            // backoff window, so this only asks the policy about the device.
            isRestarting: false,
            selectedDeviceUID: selectedDeviceUID,
            isSelectedDeviceAvailable: isDeviceAvailable,
        )
        guard case let .restart(deviceUID) = action else { return false }
        guard case let .launchAttempt(generation) = arbiter.withLock({ $0.handle(.deviceChanged) })
        else { return false }
        if stalled { noteRevival() }
        recordRestart(stalled: stalled, fromConfigurationChange: fromConfigurationChange, reason: reason)
        // A stalled capture's engine was released when it stalled.
        launchRestartAttempt(deviceUID: deviceUID, generation: generation, outgoingReleased: stalled, reviving: stalled)
        return true
    }

    /// Runs one restart attempt off the main queue, which arms a deadline for
    /// itself once any bridge of the timeline is written.
    ///
    /// The deadline is the whole point: the call that brings an engine up can
    /// loop forever inside AVFAudio and cannot be cancelled, so the only way to
    /// find out is to stop waiting. `CaptureRestartRetryPolicy` still governs
    /// attempts that come back with an error; it never sees one that hangs.
    ///
    /// `asDeliveryFallback` marks the delivery watch's bring-up on the default
    /// (`+Delivery`), so that a retry of it, which goes back to the configured
    /// device, says so.
    func launchRestartAttempt(
        deviceUID: String?, generation: Int, outgoingReleased: Bool = false, reviving: Bool = false,
        asDeliveryFallback: Bool = false,
    ) {
        // Only when the device is in fact gone: the delivery watch's fallback
        // (`+Delivery`) also aims at the default with the device present.
        if deviceUID == nil, let uid = selectedDeviceUID, startSeams.resolveDeviceID(uid) == kAudioObjectUnknown {
            let device = eventLog.logToken(forUID: uid)
            logger.warning("Mic: selected device \(device, privacy: .public) no longer available, falling back to system default")
            recordPinFailure(.absent)
        }

        // Everything that owns the OUTGOING session happens here, on the main
        // queue, including its teardown, which every other owner of a session
        // does here too. It is short: `MicInputSession` gives the device back on
        // a thread of its own, and waits a second at most for a block that is
        // stuck in its write.
        //
        // The attempt therefore carries nothing but its device and its generation.
        // It never reads `session`, so a stop running later on this same queue
        // cannot interleave with an adoption.
        removeConfigChangeObserver()
        if !outgoingReleased { session.teardown() }
        noteSessionReleased()

        restartQueue.async { [weak self] in
            guard let self else { return }
            guard prepareTimelineForRestart(reviving: reviving) else {
                return retryAfterStuckWrite(
                    deviceUID: deviceUID, generation: generation, reviving: reviving, asDeliveryFallback: asDeliveryFallback,
                )
            }
            runRestartAttempt(deviceUID: deviceUID, generation: generation, asDeliveryFallback: asDeliveryFallback)
        }
    }

    /// The outgoing input's last write has not ended, so no input is opened:
    /// nothing it captures could be written. Counts as a failed attempt, so a
    /// volume that answers again is recorded to and one that does not ends in
    /// `onGiveUp`; the attempt's own deadline is not armed yet.
    private func retryAfterStuckWrite(deviceUID: String?, generation: Int, reviving: Bool, asDeliveryFallback: Bool) {
        guard case .retry = arbiter.withLock({ state in
            state.handle(.attemptReturned(generation: generation, succeeded: false))
        }) else { return }
        logger.error("Mic: the last write has not finished, so no input is opened; scheduling retry")
        DispatchQueue.main.async { [weak self] in
            self?.scheduleRestartRetry(
                deviceUID: deviceUID, asDeliveryFallback: asDeliveryFallback, pinDidNotOpen: false, reviving: reviving,
            )
        }
    }

    /// Builds a fresh session and brings it up. Everything it produces stays
    /// local until the arbiter agrees this attempt is still the current one, so
    /// an attempt that returns after its deadline cannot adopt anything.
    private func runRestartAttempt(deviceUID: String?, generation: Int, asDeliveryFallback: Bool) {
        writePendingTimelineBridge(generation: generation)
        // A stop while the bridge was written ended it at the next chunk, and
        // nothing after it may open a microphone the recording no longer
        // wants: started anyway, the engine opened the input after the
        // recording ended, and a wedge there left this thread stuck in it.
        // From here on a stop is the in-flight case the arbiter already
        // handles, and a retry goes through the arbiter too.
        guard arbiter.withLock({ $0.phase == .attemptInFlight(generation: generation) }) else {
            logger.info("Mic: restart attempt ended while writing the missed time's silence; not starting an engine")
            return
        }
        // The deadline is for the engine, so it starts once the bridge is
        // written: after a long stall that write takes real time, and counted
        // against the deadline it would give a healthy revival up for good.
        // The recovery of a first start has no file yet and writes its silence
        // in `startEngine`, under the deadline: at most some 25 s of it.
        // Armed on the main queue, where every timer of this path lives.
        DispatchQueue.main.async { [weak self] in
            self?.scheduleOnMain(RestartArbiter.attemptTimeout) { [weak self] in
                self?.handleAttemptTimeout(generation: generation)
            }
        }
        // One session is one opened input, so an attempt always builds a new
        // one.
        let candidate = sessionFactory()
        var started: MicEngineStart?
        var thrown: (any Error)?
        var createdOutputFile = false
        do {
            started = try startEngine(deviceUID: deviceUID, on: candidate, generation: generation) {
                createdOutputFile = true
            }
        } catch {
            thrown = error
        }
        let failure = thrown
        let succeeded = failure == nil

        let outcome = arbiter.withLock { state in
            state.handle(.attemptReturned(generation: generation, succeeded: succeeded))
        }

        switch outcome {
        case .commit:
            // Publication happens on the main queue, where stop() also runs, so
            // the two are totally ordered instead of racing on `session`.
            DispatchQueue.main.async { [weak self] in
                self?.adopt(candidate, deviceUID: deviceUID, generation: generation, started: started)
            }

        case .retry:
            // A transient invalid format / installTap raise (issue #379) is
            // recoverable: the device usually settles within a few hundred ms.
            let reason = failure?.logText ?? "unknown error"
            logger.error(
                "Failed to restart mic after device change: \(reason, privacy: .public) — scheduling retry",
            )
            let pinDidNotOpen = Self.isPinThatDidNotOpen(failure, on: candidate)
            candidate.teardown()
            DispatchQueue.main.async { [weak self] in
                self?.scheduleRestartRetry(
                    deviceUID: deviceUID, asDeliveryFallback: asDeliveryFallback, pinDidNotOpen: pinDidNotOpen,
                )
            }

        default:
            // The session was sealed while this attempt was outstanding. It owns
            // nothing shared, so it tears its own work down and says nothing.
            logger.info("Mic: discarding a restart attempt that outlived its deadline")
            candidate.teardown()
            // Only the recovery of a first start finds no file open and
            // creates it (issue #1092); every other restart keeps its own.
            if createdOutputFile { removeOutputFileOfStaleAttempt() }
        }
    }

    /// Publish a successful attempt, or discard it if the session was sealed
    /// while it was on its way here. Main queue only.
    private func adopt(
        _ candidate: any MicEngineSessionProviding,
        deviceUID: String?,
        generation: Int,
        started: MicEngineStart?,
    ) {
        let rate = started?.sampleRate
        // Before the phase flips back to capturing; see `MicEpochHandover`.
        let handover = endEpoch()
        guard case .adopt = arbiter.withLock({ $0.handle(.commitReady(generation: generation)) }) else {
            logger.info("Mic: discarding a restart that succeeded after the session was sealed")
            candidate.teardown()
            return
        }
        session = candidate
        if let started { noteAdopted(started) }
        restartRetryCount = 0
        installConfigChangeObserver()
        logger.info(
            "Mic: engine restarted on \(deviceUID != nil ? "selected" : "default") device (\(Int(rate ?? 0)) Hz)",
        )
        if let rate, rate <= 0 {
            logger.warning("Mic: hardware format rate is \(rate) after restart — may produce incorrect audio")
        }
        noteRecoveryAdoptedIfPending()
        // After the lines above, so a stall it decides on is logged after the
        // adoption it judges.
        noteRestartAdopted(handover)
        watchForConfiguredDevice()
    }

    /// The attempt for `generation` never came back. Abandon the microphone
    /// track without touching the engine it is stuck inside.
    private func handleAttemptTimeout(generation: Int) {
        guard case .giveUp = arbiter.withLock({ $0.handle(.attemptTimedOut(generation: generation)) })
        else { return }

        logger.error(
            "Mic: restart attempt did not return within \(RestartArbiter.attemptTimeout, privacy: .public)s — giving up on the microphone track",
        )
        // Closing the file is the only cleanup that is safe here: the attempt
        // may be inside a call that holds the engine's mutex, so any engine
        // teardown would block this thread behind it.
        outputFile = nil
        recordEvent(.giveUp)
        onGiveUp?()
    }

    /// Throws `MicAttemptSuperseded` once the attempt for `generation` is no
    /// longer the one in flight: it was given up at its deadline, with or
    /// without a stop, or the capture was stopped. Called before the first
    /// engine call, before `installTap`, which only attaches a tap to a node
    /// and is checked as an early exit, and before `start`, the one step that
    /// opens the input; the file and the converter between them are not
    /// checked.
    ///
    /// What it cannot prevent: a step that passed this check and then takes
    /// longer than the deadline itself, a slow Bluetooth profile switch say,
    /// still opens the input after the deadline, under whatever records then,
    /// until the stale attempt is torn down when the step returns. Closing
    /// that would mean holding the arbiter's lock across a call that may never
    /// return.
    func ensureAttemptIsCurrent(_ generation: Int) throws {
        guard arbiter.withLock({ $0.phase == .attemptInFlight(generation: generation) }) else {
            logger.info("Mic: attempt \(generation) is no longer current, not going on with its engine")
            throw MicAttemptSuperseded()
        }
    }

    /// An engine configuration change restarts the engine unless it left a
    /// pinned engine as it started; see `MicConfigurationChangePolicy` for
    /// why that case exists. Main queue.
    func handleEngineConfigChange() {
        recordEvent(.configurationChange)
        if MicConfigurationChangePolicy.decide(session.configurationChangeReading()) == .ignore {
            logger.info("Mic: engine configuration change left the pinned engine unchanged; keeping it")
            return
        }
        logger.info("Mic: engine configuration changed (format/route change)")
        handleDeviceChange(fromConfigurationChange: true)
    }

    /// The system's default input changed. Main queue, where the listener is
    /// delivered.
    ///
    /// A running engine on a pinned microphone is not on the default input,
    /// so a headset connecting or going away elsewhere does not concern it:
    /// restarting it anyway cut a gap into the track for nothing, and every
    /// needless bring-up is one more chance at the wedge of issue #588. It is
    /// kept when the same reading a configuration change takes still shows it
    /// as it started, which also covers the pinned device itself vanishing.
    /// Only while capturing: a stalled capture or a pending attempt has no
    /// engine left to judge, and a change of the input is what they wait for.
    func handleDefaultInputDeviceChanged() {
        recordDefaultInputChange()
        if isRecording,
           MicConfigurationChangePolicy.decide(session.configurationChangeReading()) == .ignore {
            logger.info("Mic: default input device changed; the pinned engine is not on it, keeping it")
            return
        }
        // It followed already, when its own device went away for one. Not with
        // a configured microphone to go back to.
        if isRecording, currentRestartTarget() == nil, session.isOnDefaultInput() {
            logger.info("Mic: default input device changed to the one in use, keeping it")
            return
        }
        logger.info("Mic: default input device changed")
        handleDeviceChange()
    }

    func removeConfigChangeObserver() {
        session.onConfigurationChange = nil
    }

    /// Re-attempt a restart that came back with an error, bounded by the retry
    /// schedule's count, or for a rebuild or revival by the watchdog's budget
    /// (`restartRetryAction`). An attempt that never came back does not reach here:
    /// the deadline gives up instead, because each wedged attempt costs a thread
    /// and a good fraction of a core for the rest of the process's life.
    /// No `isRecording` guard anywhere in here: during the backoff the phase is
    /// `.backingOff`, so capture is deliberately not "running". The arbiter is the
    /// guard, and it answers `.ignore` for both events once the session is sealed.
    ///
    /// `pinDidNotOpen`: the attempt failed on a configured microphone that is
    /// there and refuses to open. When its retries are used up, one more goes to
    /// the system default instead of ending the track. That one cannot come
    /// back here with `pinDidNotOpen`, so it is the last. `reviving`: the
    /// attempt did not get to set the bridge over the stall up, so the next does.
    private func scheduleRestartRetry(deviceUID: String?, asDeliveryFallback: Bool, pinDidNotOpen: Bool, reviving: Bool = false) {
        switch restartRetryAction() {
        case .giveUp where pinDidNotOpen:
            restartRetryCount += 1
            whenRetryIsAllowed { [weak self] in self?.launchRetryOnDefault() }

        case .giveUp:
            let outcome = arbiter.withLock { $0.handle(.retryBudgetExhausted) }
            switch outcome {
            case .giveUp:
                logger.error("Mic: giving up restart after \(self.restartRetryCount) failed attempts")
                outputFile = nil
                recordEvent(.giveUp)
                onGiveUp?()

            case .returnToStall:
                // A rebuild or revival whose attempts kept failing until the
                // budget ran out: nothing is wedged and the engines are
                // released, so it stalls and waits for the next device change
                // with a fresh budget.
                logger.error(
                    "Mic: restarting the microphone failed \(self.restartRetryCount) times without audio for the whole budget, releasing it until the input device changes",
                )
                restartRetryCount = 0
                recordEvent(.stall)
                onStall?(stallDetails)
                watchForConfiguredDevice()

            default:
                break
            }

        case let .retry(delay):
            restartRetryCount += 1
            let attempt = restartRetryCount
            scheduleOnMain(delay) { [weak self] in
                self?.whenRetryIsAllowed { [weak self] in
                    self?.launchRetry(attempt, deviceUID: deviceUID, asDeliveryFallback: asDeliveryFallback, reviving: reviving)
                }
            }
        }
    }

    private func launchRetry(_ attempt: Int, deviceUID: String?, asDeliveryFallback: Bool, reviving: Bool) {
        guard case let .launchAttempt(generation) = arbiter.withLock({ $0.handle(.retryDue) }) else { return }
        logger.info("Mic: restart retry \(attempt)")
        recordEvent(.restart(.retry))
        // Re-resolve the target now rather than reusing the one captured
        // when the backoff started: a device change during the backoff is
        // ignored by design, so this is where a newer reality is picked up.
        // The attempt that failed already released the session, or the
        // stall did before a revival. A fallback to the default that
        // failed goes back to the configured device, so the recording
        // keeps a microphone track: retried on the default, a default
        // that cannot come up would spend the whole retry schedule and
        // give the track up, where without the fallback it was kept.
        let target = currentRestartTarget()
        if asDeliveryFallback, target != nil {
            logger.info("Mic: the system default input did not come up; going back to the configured microphone")
        }
        launchRestartAttempt(deviceUID: target ?? deviceUID, generation: generation, outgoingReleased: true, reviving: reviving)
    }

    /// `selectedDeviceUID` is left alone, so the next restart of any kind tries
    /// the configured microphone again. Its return causes one only after it was
    /// gone in between (`MicPinReport`).
    private func launchRetryOnDefault() {
        guard case let .launchAttempt(generation) = arbiter.withLock({ $0.handle(.retryDue) }) else { return }
        logger.warning("Mic: the selected device does not open, falling back to system default")
        recordPinFailure(.refused, didNotOpen: true)
        recordEvent(.restart(.retry))
        launchRestartAttempt(deviceUID: nil, generation: generation, outgoingReleased: true)
    }

    /// The device a restart should aim at right now, or nil to take the default.
    func currentRestartTarget() -> String? {
        guard let uid = selectedDeviceUID else { return nil }
        return startSeams.resolveDeviceID(uid) != kAudioObjectUnknown ? uid : nil
    }
}

/// An attempt found it was no longer the current one part-way through
/// bringing its engine up. Internal: it only ever reaches the arbiter, which
/// rejects the attempt as stale.
struct MicAttemptSuperseded: Error {}
