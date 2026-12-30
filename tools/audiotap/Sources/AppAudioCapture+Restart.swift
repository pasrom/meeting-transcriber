import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// The output-device restart path, split out of `AppAudioCapture.swift` to stay
/// under the 600-line lint cap.
///
/// `OutputDeviceChangeCoordinator` decides what a device change should do and how
/// many times to try. It cannot help when an attempt never comes back, because it
/// only runs again once one does, and `startCapture` is a chain of HAL calls
/// through a coreaudiod that can stop answering (issue #588). Attempts therefore
/// run off the main queue, carry a generation, and are bounded by a deadline.
@available(macOS 14.2, *)
extension AppAudioCapture {
    func handleOutputDeviceChanged() {
        // Before both guards: a change the restart path drops still moves the
        // device a watchdog rebuild's tap is built on.
        noteOutputDeviceChangeForWatchdog()
        // The UID is read only when the log's guards allow it (issue #588).
        let device = eventLog.recordDeviceChange(.app, readingUID: readDefaultOutputUID) ?? "?"
        guard isRunning else { return }
        let action = deviceChangeCoordinator.handle(.deviceChanged)
        guard action != .ignore else { return }
        eventLog.record(.app, .restart(.outputDeviceChange))

        logger.info("App audio: default output device changed, recreating tap...")
        if debugLogging {
            // What the event recorded, no read of its own: this is the main queue.
            logger.info("[debug] Output device change → device=\(device, privacy: .public)")
        }
        applyAction(action)
    }

    /// Run one attempt off the main queue under a deadline, then feed the result
    /// into the coordinator. A result that arrives after the deadline is dropped:
    /// the tap it built, if any, is not adopted.
    ///
    /// `due` is `.settledStartDue` for the first tap of a settled start.
    func completeRestart(due: RestartArbiter.Event = .retryDue) {
        // `.retryDue`, not `.deviceChanged`: every launch on this path arrives
        // through scheduleRetry, and after a failed attempt the phase is
        // `.backingOff`, where a device change is deliberately ignored.
        guard case let .launchAttempt(generation) = restartArbiter.withLock({ $0.handle(due) })
        else { return }
        // Read here: the coordinator is main queue state.
        let fallback = callAudioFallbackForRestart()

        DispatchQueue.main.asyncAfter(deadline: .now() + RestartArbiter.attemptTimeout) { [weak self] in
            self?.handleRestartTimeout(generation: generation)
        }

        restartQueue.async { [weak self] in
            guard let self else { return }
            var failure: String?
            var built: AppTapSession?
            do {
                built = try self.performAttempt(fallback: fallback)
            } catch {
                logger.error("Failed to restart app audio capture: \(error.logText, privacy: .public)")
                failure = error.localizedDescription
            }
            let succeeded = failure == nil
            let outcome = self.restartArbiter.withLock { state in
                state.handle(.attemptReturned(generation: generation, succeeded: succeeded))
            }
            guard outcome != .rejectStale else {
                logger.info("App audio: discarding a restart attempt that outlived its deadline")
                // A stale attempt that SUCCEEDED built a live tap. It has
                // returned, so the HAL is answering, and it releases what IT
                // built rather than reaching into fields a newer attempt may
                // already own.
                built?.destroy()
                // The no-first-buffer probes it armed go with it, or they
                // would read the aggregate just destroyed and, with the
                // watchdog on, open checks on a channel that was given up.
                silentTrackDiagnostics.cancelNoBufferProbes()
                return
            }
            if succeeded, outcome == .retry {
                logger.info("App audio: the first tap came back after its deadline, building a new one")
                built?.destroy()
                silentTrackDiagnostics.cancelNoBufferProbes()
                built = nil
            }
            DispatchQueue.main.async { [built, failure] in
                self.finishRestart(generation: generation, succeeded: outcome == .commit, built: built, failure: failure)
            }
        }
    }

    /// Publish or discard a returned attempt, then let the coordinator decide what
    /// comes next. Main queue only, so a stop and an adoption cannot interleave.
    private func finishRestart(generation: Int, succeeded: Bool, built: AppTapSession?, failure: String?) {
        if succeeded {
            guard case .adopt = restartArbiter.withLock({ $0.handle(.commitReady(generation: generation)) })
            else {
                logger.info("App audio: discarding a restart that succeeded after the session was sealed")
                // Same rule as the stale path above: destroy what this attempt
                // built, not whatever happens to be installed, and disarm the
                // probes it armed for it.
                built?.destroy()
                silentTrackDiagnostics.cancelNoBufferProbes()
                return
            }
            // Only start() and this adoption may declare capture running. Leaving
            // it to startCapture would let an attempt that returns after a give-up
            // resurrect a capture whose file descriptor the session closed.
            // Before the installation, whose first buffer looks at it.
            isRunning = true
            // Same as start(): a nil here is the test seam, not a successful
            // attempt that built nothing.
            if let built { install(built) }
            startFailure = nil
        } else if startFailure != nil {
            startFailure = failure.map(AppStartFailure.error) ?? .noAnswer
        }
        let event: OutputDeviceChangeCoordinator.Event = succeeded
            ? .startSucceeded(rate: actualSampleRate)
            : .startFailed
        applyAction(deviceChangeCoordinator.handle(event))
    }

    /// The attempt for `generation` never came back. Abandon app-audio capture
    /// without touching the HAL resources it is stuck inside: any teardown here
    /// would block behind the same call.
    ///
    /// The first tap of a settled start is given until `lateFirstTapWindow` first.
    private func handleRestartTimeout(generation: Int) {
        let action = restartArbiter.withLock { $0.handle(.attemptTimedOut(generation: generation)) }
        switch action {
        case .awaitLateReturn:
            logger.warning("App audio: the first tap is not built after \(RestartArbiter.attemptTimeout, privacy: .public)s, still waiting for it")
            DispatchQueue.main.asyncAfter(deadline: .now() + lateFirstTapWindow) { [weak self] in
                guard let self,
                      case .giveUp = restartArbiter.withLock({ $0.handle(.lateReturnWindowElapsed(generation: generation)) })
                else { return }
                abandonWedgedAttempt(after: RestartArbiter.attemptTimeout + lateFirstTapWindow)
            }

        case .giveUp:
            abandonWedgedAttempt(after: RestartArbiter.attemptTimeout)

        default:
            break
        }
    }

    private func abandonWedgedAttempt(after seconds: TimeInterval) {
        // An earlier attempt's error is not why this one is given up.
        if startFailure != nil { startFailure = .noAnswer }
        logger.error("App audio: restart attempt did not return within \(seconds, privacy: .public)s, giving up on the app track")
        markStoppedAfterGiveUp()
        noteRestartGaveUpForWatchdog()
        eventLog.record(.app, .giveUp)
        onGiveUp?()
    }

    /// Internal rather than private so the silent-track watchdog drives the
    /// same restart path a device change does, not a copy of it.
    func applyAction(_ action: OutputDeviceChangeCoordinator.Action) {
        switch action {
        case .ignore:
            break

        case let .stopAndRetry(delay):
            // A retry once the coordinator counts one; the first launch of a
            // cycle is recorded with its trigger's reason by the caller.
            if case .retrying = deviceChangeCoordinator.state { eventLog.record(.app, .restart(.retry)) }
            if stopCapture(within: WriterLimit(writerRestartWait)) {
                scheduleRetry(after: delay)
            } else {
                scheduleRetryBehindTheWriter(after: delay)
            }

        case let .restart(delay):
            eventLog.record(.app, .restart(.retry))
            scheduleRetry(after: delay)

        case .complete:
            logger.info("App audio: tap restarted (rate: \(self.actualSampleRate) Hz)")
            // What appeared while the restart ran was not acted on.
            callAudio.check()
            checkForMissedOutputChange()

        case .giveUp:
            // The coordinator also emits this for a rate-zero "success" while
            // capture is genuinely running; there the arbiter is in .capturing
            // and answers .ignore, which keeps that case at its old behaviour.
            guard case .giveUp = restartArbiter.withLock({ $0.handle(.retryBudgetExhausted) }) else {
                // The coordinator also reports .giveUp for a rate-zero "success"
                // while capture is genuinely running. Keep the old breadcrumb:
                // a tap left running at rate 0 should not vanish from the log.
                logger.error("App audio: retry failed; giving up")
                return
            }
            logger.error("App audio: retry budget exhausted; giving up on the app track")
            noteRestartGaveUpForWatchdog()
            eventLog.record(.app, .giveUp)
            onGiveUp?()
        }
    }

    /// For a disk that does not answer: the new tap's audio has to come after the
    /// old one's, which can have another rate, so the write queue itself asks for
    /// the new tap. After a stop the arbiter refuses it.
    private func scheduleRetryBehindTheWriter(after delay: TimeInterval) {
        logger.warning("App audio: the old tap's audio was not written in time; the new tap waits for it")
        writeQueue.async { [weak self] in
            logger.info("App audio: the old tap's audio is written")
            DispatchQueue.main.async { self?.scheduleRetry(after: delay) }
        }
    }

    private func scheduleRetry(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.completeRestart()
        }
    }

    /// Seal the state after a give-up without touching any HAL resource: the
    /// wedged attempt may be inside a call that owns them.
    func markStoppedAfterGiveUp() {
        isRunning = false
    }

    /// `register` is a test seam; production registers with CoreAudio.
    func installOutputDeviceChangeListener(
        register: (@escaping @Sendable () -> Void) -> (@Sendable () -> Void)? = { listener in
            DefaultInputListenerRegistrar.register(listener, for: kAudioHardwarePropertyDefaultOutputDevice)
        },
    ) {
        guard listensForOutputDeviceChanges, removeOutputDeviceChangeListener == nil else { return }
        let changed: @Sendable () -> Void = { [weak self] in self?.handleOutputDeviceChanged() }
        // Not a block listener: removed from Swift, one stays registered.
        removeOutputDeviceChangeListener = register(changed)
        if removeOutputDeviceChangeListener != nil {
            logger.info("App audio: listening for default output device changes")
            checkForMissedOutputChange(reported: false)
        } else {
            logger.warning("App audio: not listening for default output device changes")
        }
    }
}
