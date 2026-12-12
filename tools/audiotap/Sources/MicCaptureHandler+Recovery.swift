import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// What the recovery of an overdue first start (issue #1092) needs beyond the
/// arbiter. Main queue only.
final class MicFirstStartRecovery: @unchecked Sendable {
    /// Whether the recovery may launch yet. Nil launches at once. Set by
    /// `AudioCaptureSession` to wait for the app track's first buffer, since
    /// opening the input under a tap that has not run its first cycle is what
    /// left that tap silent in issue #693.
    var mayLaunch: (() -> Bool)?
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
/// `firstStartLateReturnWindow`, so the user hears about it within seconds.
/// Until then nothing reports the microphone lost, since it may still recover.
extension MicCaptureHandler {
    /// How long an overdue first start may take to come back and still be
    /// recovered. In the field report on issue #1092 it came back 1.1 s after
    /// the deadline; how long others take is not measured.
    static let firstStartLateReturnWindow: TimeInterval = RestartArbiter.attemptTimeout

    /// Polling interval while the recovery waits for `mayLaunch`.
    static let recoveryGatePollInterval: TimeInterval = 0.1

    /// Whether this capture's first start missed its deadline and may still
    /// recover. False once it was given up, stopped, or recovered.
    var firstStartMayRecover: Bool {
        let phase = arbiter.withLock { $0.phase }
        return switch phase {
        case .firstStartOverdue, .recoveryPending: true
        case .attemptInFlight, .backingOff, .committing: firstStartRecovery.launched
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
        outputFile = nil
        recordEvent(.giveUp)
        onGiveUp?()
    }

    /// Main queue, once the overdue first start released its engine. Waits
    /// for `mayLaunch`, or for a stop, which moves the phase on.
    func launchFirstStartRecoveryWhenAllowed() {
        guard arbiter.withLock({ $0.phase == .recoveryPending }) else { return }
        if let mayLaunch = firstStartRecovery.mayLaunch, !mayLaunch() {
            scheduleOnMain(Self.recoveryGatePollInterval) { [weak self] in
                self?.launchFirstStartRecoveryWhenAllowed()
            }
            return
        }
        guard case let .launchAttempt(generation) = arbiter.withLock({ $0.handle(.recoveryDue) }) else { return }
        logger.info("Mic: the first start came back after its deadline; starting the microphone on a fresh engine")
        firstStartRecovery.launched = true
        // `start()` threw before arming these; a restart needs both.
        progress.lastKnownDeliveryAt = clock()
        installDeviceChangeListener()
        // The late attempt released its engine itself.
        launchRestartAttempt(deviceUID: currentRestartTarget(), generation: generation, outgoingReleased: true)
    }

    /// From `adopt`, after the session is published.
    func noteRecoveryAdoptedIfPending() {
        guard firstStartRecovery.launched, !firstStartRecovery.adopted else { return }
        firstStartRecovery.adopted = true
        logger.info("Mic: recovered the microphone after a first start that missed its deadline")
        firstStartRecovery.onRecovered?()
    }
}
