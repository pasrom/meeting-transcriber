import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// The first start under a deadline (issue #778).
///
/// The call that brings up an engine can loop inside AVFAudio and never return
/// (issue #588). Restarts were bounded against that from the start; the first
/// start was not, and ran on the main queue, so the same wedge froze the whole
/// app until the user quit it. It now runs the way a restart does: on
/// `restartQueue`, under a generation from the arbiter, and the main queue
/// waits for it no longer than `RestartArbiter.attemptTimeout` plus
/// `firstStartReportGrace`.
///
/// `start()` stays synchronous and throwing, so `AudioCaptureSession` and the
/// microphone-first start order (issue #693) keep their shape: the main queue
/// waits for the answer, for the deadline and at most a short grace after it
/// (see `firstStartReportGrace`). That wait is a bound on a
/// block that used to have none, not a new one.
///
/// The deadline is a timed wait rather than a timer through `scheduleOnMain`,
/// which is what restarts use: a timer posted to the main queue cannot fire
/// while the main queue is the thread doing the waiting. `awaitFirstStart` is
/// the seam instead.
extension MicCaptureHandler {
    /// How long the main thread waits for the rest of an attempt's block when
    /// the deadline and the attempt's report cross. The rest does not block,
    /// so this is a grace, not a second deadline: the main thread's whole
    /// wait is at most `RestartArbiter.attemptTimeout` plus this.
    static let firstStartReportGrace: TimeInterval = 0.5

    /// The engine built at init, handed to the restart queue. Unchecked
    /// because the session is not `Sendable`; while the attempt runs nothing
    /// on the main queue reads or replaces it, since the main queue is
    /// waiting, and after a give-up only the attempt itself touches it again.
    private final class FirstEngine: @unchecked Sendable {
        var session: any MicEngineSessionProviding

        init(session: any MicEngineSessionProviding) {
            self.session = session
        }
    }

    /// `startEngine`, and once more on the system default when the configured
    /// microphone is there but does not open: a first start that fails leaves
    /// the recording without a microphone track. A restart is retried on the
    /// configured one first, see `scheduleRestartRetry`.
    private func startFirstEngine(
        _ engine: FirstEngine, deviceUID: String?, generation: Int, onOutputFileCreated: () -> Void,
    ) throws -> MicEngineStart {
        do {
            return try startEngine(
                deviceUID: deviceUID, on: engine.session, generation: generation, onOutputFileCreated: onOutputFileCreated,
            )
        } catch {
            guard Self.isPinThatDidNotOpen(error, on: engine.session) else { throw error }
            logger.warning(
                "Mic: the selected device did not open (\(error.localizedDescription, privacy: .public)), falling back to system default",
            )
            engine.session.teardown()
            try ensureAttemptIsCurrent(generation)
            recordPinFailure(.refused, didNotOpen: true)
            engine.session = sessionFactory()
            return try startEngine(
                deviceUID: nil, on: engine.session, generation: generation, onOutputFileCreated: onOutputFileCreated,
            )
        }
    }

    /// Whether a bring-up failed because the configured microphone, there and
    /// accepted, did not open: another process may hold it to itself. Asked
    /// before the session is torn down, which forgets its pin.
    static func isPinThatDidNotOpen(_ error: (any Error)?, on session: any MicEngineSessionProviding) -> Bool {
        guard case .callFailed = error as? MicInputError, case .set(_, _, noErr, _) = session.pinOutcome else { return false }
        return true
    }

    /// Brings up the first engine off the main queue and waits for it for at
    /// most `RestartArbiter.attemptTimeout` plus `firstStartReportGrace`. Throws the start's own error, or
    /// `MicCaptureError.firstStartTimedOut` when it did not return in time.
    ///
    /// The outcome is read only once the attempt's block has ended, which the
    /// group says: the block leaves it on its way out, whatever it did. So
    /// nothing depends on the order in which the block stores the outcome and
    /// reports to the arbiter, and a wait that gives up in the instant the
    /// attempt reports back waits for the rest of the block, which does not
    /// block, instead of reading an outcome that may not be stored yet.
    func bringUpFirstEngine(deviceUID: String?, generation: Int) throws {
        let engine = FirstEngine(session: session)
        let outcome = OSAllocatedUnfairLock<Result<MicEngineStart, any Error>?>(initialState: nil)
        let done = DispatchGroup()
        done.enter()

        restartQueue.async { [self] in
            defer { done.leave() }
            var createdOutputFile = false
            let result = Result {
                try startFirstEngine(engine, deviceUID: deviceUID, generation: generation) {
                    createdOutputFile = true
                }
            }
            let succeeded = if case .success = result { true } else { false }
            let action = arbiter.withLock { state in
                state.handle(.attemptReturned(generation: generation, succeeded: succeeded))
            }
            startSeams.afterFirstStartReport()
            outcome.withLock { $0 = result }
            if action == .rejectStale || action == .rejectStaleAndRecover {
                // Given up while it was out. Nothing reads this engine any
                // more, so it releases what it brought up itself.
                logger.info("Mic: discarding a first start that returned after its deadline")
                engine.session.teardown()
                if createdOutputFile { removeOutputFileOfStaleAttempt() }
                // Only now, with its engine released and its file gone, so the
                // recovery starts from where a recording without a microphone
                // stands (issue #1092).
                if action == .rejectStaleAndRecover {
                    DispatchQueue.main.async { [weak self] in self?.launchFirstStartRecoveryWhenAllowed() }
                }
            }
        }

        if !awaitFirstStart(done, RestartArbiter.attemptTimeout) {
            guard arbiter.withLock({ $0.handle(.attemptTimedOut(generation: generation)) }) != .giveUp else {
                // Nothing here touches the engine: the call it is in may hold
                // its mutex. The thread stays in it for as long as the call
                // takes, which may be until the app quits.
                logger.error(
                    "Mic: the first start did not return within \(RestartArbiter.attemptTimeout, privacy: .public)s, continuing without the microphone until it does",
                )
                armLateReturnWindow(generation: generation)
                throw MicCaptureError.firstStartTimedOut
            }
            // It reported back in the instant the wait gave up. The rest of its
            // block does not block; bounded anyway, so a defect there cannot
            // turn into the freeze this exists to prevent. The bound has a
            // price: should the rest of the block take longer than the grace,
            // which takes the restart queue's thread being held off for that
            // long, a start that came up is reported as timed out (and one
            // that failed as timed out rather than with its own error). Its
            // engine is not lost: the arbiter is committing, and the stop that
            // follows the throw tears it down.
            guard done.wait(timeout: .now() + Self.firstStartReportGrace) == .success else {
                session = engine.session
                throw MicCaptureError.firstStartTimedOut
            }
        }

        let result = outcome.withLock { $0 } ?? .failure(MicCaptureError.firstStartTimedOut)
        let started = try result.get()
        // Like the restart path's `adopt`: only a session the arbiter adopts
        // becomes the one in use. The other branch is defensive: nothing seals
        // the arbiter between this attempt's report and here.
        if case .adopt = arbiter.withLock({ $0.handle(.commitReady(generation: generation)) }) {
            session = engine.session
            noteAdopted(started)
        }
    }
}

/// Test seams on the first start, no-ops in production. A test parks the
/// attempt at one of these points to land the deadline exactly there; each is
/// set before the capture starts, like `TimelineBridgeGate.beforeChunk`.
final class MicStartSeams: @unchecked Sendable {
    /// On the restart queue, after the attempt was allowed to create the
    /// output file and before it does.
    var beforeOutputFile: @Sendable () -> Void = {}
    /// Restricts the file just created to its owner; a test makes it throw.
    var restrictToOwner: @Sendable (URL) throws -> Void = { url in
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// On the restart queue, after the first start reported back to the
    /// arbiter and before its outcome is stored.
    var afterFirstStartReport: @Sendable () -> Void = {}
    /// The host's clock, which what is captured is stamped by. A test that
    /// stamps its buffers moves it itself instead of sleeping.
    var hostTicks: @Sendable () -> UInt64 = { mach_absolute_time() }
    /// The space left where the track is written, asked for only after a write
    /// failed, because `AVAudioFile` does not say why it did.
    var freeBytes: @Sendable (URL) -> Int64? = { url in
        var volume = statfs()
        guard statfs(url.path, &volume) == 0 else { return nil }
        return Int64(volume.f_bavail) * Int64(volume.f_bsize)
    }

    /// Resolves a device UID for the restart path's "is the configured
    /// microphone there" question. The HAL lookup in production; a test
    /// makes a scripted UID resolve.
    var resolveDeviceID: @Sendable (String) -> AudioDeviceID = { deviceIDForUID($0) }
}

/// The recorder's limits for a microphone that is starting, for the app's copy
/// and its permission check, which cannot read the internal types behind them.
public enum MicStartLimits {
    /// Seconds the main thread waits for the microphone's first start.
    public static let firstStartDeadlineSeconds = Int(RestartArbiter.attemptTimeout)
    /// Seconds a fresh input may go without its first buffer.
    public static let firstBufferDeadline = MicCaptureProgressPolicy.firstBufferDeadline
}
