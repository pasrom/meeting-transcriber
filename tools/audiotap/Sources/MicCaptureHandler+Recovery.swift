import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// What the recovery of an overdue first start (issue #1092) needs beyond the
/// arbiter. Main queue only.
final class MicFirstStartRecovery: @unchecked Sendable {
    /// Whether the recovery, or a retry of it, may launch yet. Nil launches at
    /// once. Set by `AudioCaptureSession` to wait for the first buffer of the
    /// app tap in place, since opening the input under a tap that has not run
    /// its first cycle is what left that tap silent in issue #693.
    var mayLaunch: (() -> Bool)?
    /// When the wait for `mayLaunch` in progress began, on the handler's
    /// clock; nil while nothing waits.
    fileprivate(set) var waitingSince: TimeInterval?
    /// Called once the recovery was adopted and the microphone is capturing.
    var onRecovered: (() -> Void)?
    /// A recovery attempt is out, so the next adoption is it.
    fileprivate(set) var launched = false
    /// The recovery was adopted: the microphone records from here on.
    fileprivate(set) var adopted = false
}

/// Recovery of a first start that missed its deadline and then came back
/// (issue #1092).
///
/// The late attempt stays discarded; recovery is a new attempt on a fresh
/// session through the restart path, so its deadline is a timer and the main
/// thread does not wait for it. It is bounded to one: it launches with the
/// arbiter's first-start flag cleared, so failures that come back are retried
/// per `CaptureRestartRetryPolicy` and then given up, and a recovery that
/// misses its deadline is given up for good, its late return discarded.
///
/// A first start that never comes back is given up after
/// `firstStartLateReturnWindow`, and one whose recovery waits in vain for the
/// app track after `recoveryGateTimeout`, so the user hears about it.
/// Until then nothing reports the microphone lost, since it may still recover.
extension MicCaptureHandler {
    /// How long an overdue first start may take to come back and still be
    /// recovered. In the field report on issue #1092 it came back 1.1 s after
    /// the deadline; how long others take is not measured.
    static let firstStartLateReturnWindow: TimeInterval = RestartArbiter.attemptTimeout

    /// How long the recovery waits for `mayLaunch`, the app tap's first
    /// buffer, before the microphone is given up. Without a bound a tap that
    /// never delivers (issues #693, #791) left the microphone neither
    /// recovered nor reported.
    ///
    /// A judgement call between two limits. A tap whose process is playing
    /// delivers well within a second (`NoFirstBufferProbeSchedule`), so this
    /// is ample for one. A tap stays dormant while the meeting app plays
    /// nothing, and one that wakes only after the bound costs the microphone.
    /// Above, the first start's deadline and grace, the late-return window and
    /// this wait add up to 25.5 s, under the 30 s that the recorder corrects
    /// between the two tracks' first buffers: the microphone track begins at
    /// the capture's start, so an app track that begins later than that sits
    /// early against it, as it does next to a microphone that was healthy all
    /// along. The sum holds for a main queue that runs its timers on time.
    ///
    /// A retry of the recovery gets the whole bound again. That does not add
    /// to the sum: the app track began before the attempt that failed.
    static let recoveryGateTimeout: TimeInterval = 15

    /// Polling interval while the recovery waits for `mayLaunch`.
    static let recoveryGatePollInterval: TimeInterval = 0.1

    /// Whether this capture's first start missed its deadline and its recovery
    /// is still to come. Asked once, by the session right after `start()`
    /// threw: false there means the attempt reported back at the deadline and
    /// did not end within the grace, which leaves nothing to recover.
    var firstStartMayRecover: Bool {
        let phase = arbiter.withLock { $0.phase }
        return switch phase {
        case .firstStartOverdue, .recoveryPending: true
        default: false
        }
    }

    /// Whether the recovery of an overdue first start was adopted.
    var recoveredFirstStart: Bool {
        firstStartRecovery.adopted
    }

    /// Main queue, right after the first start was found overdue.
    func armLateReturnWindow(generation: Int) {
        scheduleOnMain(Self.firstStartLateReturnWindow) { [weak self] in
            self?.handleLateReturnWindowElapsed(generation: generation)
        }
    }

    private func handleLateReturnWindowElapsed(generation: Int) {
        guard case .giveUp = arbiter.withLock({ $0.handle(.lateReturnWindowElapsed(generation: generation)) })
        else { return }
        logger.error(
            "Mic: the first start did not come back within \(Self.firstStartLateReturnWindow, privacy: .public)s of its deadline, giving up on the microphone track",
        )
        // A file the attempt created before it wedged is closed; the attempt
        // removes it should it ever return.
        abandonRecovery()
    }

    private func abandonRecovery() {
        outputFile = nil
        recordEvent(.giveUp)
        onGiveUp?()
    }

    /// Main queue, once the overdue first start released its engine.
    func launchFirstStartRecoveryWhenAllowed() {
        whenRecoveryIsAllowed(in: .recoveryPending) { [weak self] in self?.launchFirstStartRecovery() }
    }

    /// Main queue, from a restart's retry timer. A retry of the recovery waits
    /// for `mayLaunch` like its first attempt, since the app tap may have been
    /// replaced during the backoff; every other retry launches at once.
    func whenRetryIsAllowed(_ launch: @escaping @Sendable () -> Void) {
        if firstStartRecovery.launched, !firstStartRecovery.adopted {
            whenRecoveryIsAllowed(in: .backingOff, launch)
        } else {
            launch()
        }
    }

    /// Runs `launch` once `mayLaunch` allows it. Waits for
    /// `recoveryGateTimeout` at most, or for a stop, which moves the phase on
    /// from `phase`. The gate is asked before the time, so a main queue that
    /// was held up past the bound still launches a recovery whose gate has
    /// opened meanwhile.
    private func whenRecoveryIsAllowed(in phase: RestartArbiter.Phase, _ launch: @escaping @Sendable () -> Void) {
        guard arbiter.withLock({ $0.phase == phase }) else { return }
        if let mayLaunch = firstStartRecovery.mayLaunch, !mayLaunch() {
            let waitingSince = firstStartRecovery.waitingSince ?? clock()
            firstStartRecovery.waitingSince = waitingSince
            guard clock() - waitingSince < Self.recoveryGateTimeout else {
                handleRecoveryWaitElapsed()
                return
            }
            scheduleOnMain(Self.recoveryGatePollInterval) { [weak self] in
                self?.whenRecoveryIsAllowed(in: phase, launch)
            }
            return
        }
        firstStartRecovery.waitingSince = nil
        launch()
    }

    private func launchFirstStartRecovery() {
        guard case let .launchAttempt(generation) = arbiter.withLock({ $0.handle(.recoveryDue) }) else { return }
        logger.info("Mic: the first start came back after its deadline; starting the microphone on a fresh engine")
        firstStartRecovery.launched = true
        recordEvent(.restart(.firstStartRecovery))
        // `start()` threw before arming these; a restart needs both.
        progress.lastKnownDeliveryAt = clock()
        installDeviceChangeListener()
        // The late attempt released its engine itself.
        launchRestartAttempt(deviceUID: currentRestartTarget(), generation: generation, outgoingReleased: true)
    }

    private func handleRecoveryWaitElapsed() {
        guard case .giveUp = arbiter.withLock({ $0.handle(.recoveryWaitElapsed) }) else { return }
        logger.error(
            "Mic: the app tap in place delivered nothing within \(Self.recoveryGateTimeout, privacy: .public)s of the recovery's wait for it, giving up on the microphone track",
        )
        abandonRecovery()
    }

    /// From `adopt`, after the session is published.
    func noteRecoveryAdoptedIfPending() {
        guard firstStartRecovery.launched, !firstStartRecovery.adopted else { return }
        firstStartRecovery.adopted = true
        logger.info("Mic: recovered the microphone after a first start that missed its deadline")
        firstStartRecovery.onRecovered?()
    }
}
