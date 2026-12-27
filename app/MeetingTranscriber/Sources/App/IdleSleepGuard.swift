import Core
import Foundation
import Observation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "IdleSleepGuard")

/// Whether the Mac has to stay awake, and for how long without a sign of life.
enum IdleSleepNeed: Equatable {
    case sleepAllowed
    /// Until nothing has changed for `IdleSleepGuard.stallLimit`.
    case whileProgressing
    /// However long nothing changes. A recording is one state from start to stop.
    case always
}

/// Keeps the Mac from going to sleep on its own while there is work a sleep
/// would stop half-way. `AppState+IdleSleep.swift` says what counts as work.
///
/// Only idle system sleep: the display still turns off and locks as set up, and
/// closing the lid or choosing Sleep still puts the Mac to sleep. The work then
/// goes on when it wakes, as it did before.
///
/// Held on battery too. The usual case is a laptop unplugged after a call, the
/// one most likely to sleep, and the work ends by itself; stopped half-way, the
/// notes are missing until the owner is back. A battery about to run empty still
/// puts the Mac to sleep.
@MainActor
final class IdleSleepGuard {
    /// Shown by `pmset -g assertions`. `PowerAssertionDetector` reads every
    /// process's assertion names, so none of its keywords may be in here
    /// (`IdleSleepGuardTests` checks that).
    static let reason = "Recording or processing audio"

    /// How long work may go without an observed change before it counts as
    /// stuck. A model call that never returns, also one of a cancelled job, would
    /// otherwise keep the Mac awake until the app quits. No stage of a job
    /// comes near it.
    static let stallLimit: Duration = .seconds(12 * 60 * 60)

    /// Waits out the limit; injectable so tests decide when it passes.
    typealias Sleep = @MainActor (Duration) async throws -> Void

    private let sleep: Sleep
    private var need: () -> IdleSleepNeed = { .sleepAllowed }
    /// macOS ends the activity with the process, so a crash leaves none behind.
    private var activity: (any NSObjectProtocol)?
    private var stall: Task<Void, Never>?

    var isHolding: Bool {
        activity != nil
    }

    init(
        // The suspending clock: only time awake counts, or a night with the lid
        // closed would end the hold on waking.
        sleep: @escaping Sleep = { try await Task.sleep(for: $0, tolerance: nil, clock: .suspending) },
    ) {
        self.sleep = sleep
    }

    /// Follow `need` from now on. It has to read observable state only.
    func activate(need: @escaping () -> IdleSleepNeed) {
        self.need = need
        update()
    }

    /// Let go for good.
    func stop() {
        activate { .sleepAllowed }
    }

    /// Runs at every change of what `need` reads, which takes the activity again
    /// after a stall and starts the limit anew. `withObservationTracking` fires
    /// once, so each firing re-arms.
    private func update() {
        let needed = withObservationTracking(need) { [weak self] in
            Task { @MainActor in self?.update() }
        }
        stall?.cancel()
        stall = nil
        guard needed != .sleepAllowed else {
            release("nothing left to do")
            return
        }
        hold()
        guard needed == .whileProgressing else { return }
        stall = Task { [weak self, sleep] in
            do { try await sleep(Self.stallLimit) } catch { return }
            guard !Task.isCancelled else { return }
            self?.release("no change for \(Self.stallLimit.components.seconds) s")
        }
    }

    private func hold() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: Self.reason)
        logger.info("Keeping the Mac awake")
    }

    private func release(_ why: String) {
        guard let held = activity else { return }
        ProcessInfo.processInfo.endActivity(held)
        activity = nil
        logger.info("Letting the Mac sleep: \(why, privacy: .public)")
    }
}
