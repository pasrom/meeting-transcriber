import Foundation

/// Main-queue state for one recording. A failed sweep is terminal; after a
/// healthy device fails a new sweep includes previously unavailable devices.
final class MicPriorityState {
    let devices: [String]
    let fileWasAbsent: Bool
    var tried = Set<String>()
    var wedged = Set<String>()
    var current: String?
    var generation = 0
    var adopted = false
    var healthy = false
    var startedAt: TimeInterval = 0

    init(devices: [String], fileWasAbsent: Bool) {
        self.devices = devices
        self.fileWasAbsent = fileWasAbsent
    }
}

private struct PriorityCandidate: @unchecked Sendable {
    let session: any MicEngineSessionProviding
}

extension MicCaptureHandler {
    func startPriorityCapture(_ devices: [String]) {
        priorityState = MicPriorityState(
            devices: devices, fileWasAbsent: !FileManager.default.fileExists(atPath: outputURL.path),
        )
        captureStartTicks = mach_absolute_time()
        noteDebugFaultStart()
        advancePriority()
    }

    /// Invalidates the previous generation under the same gate used by writes.
    /// Hardware calls, including teardown, never run on this queue.
    func advancePriority() {
        guard let state = priorityState else { return }
        let generation = bridgeGate.lock.withLock { arbiter.withLock { $0.nextPriorityAttempt() } }
        guard let generation else { return }
        if state.adopted {
            let outgoing = PriorityCandidate(session: session)
            DispatchQueue.global(qos: .userInitiated).async { outgoing.session.teardown() }
        }
        state.adopted = false
        state.healthy = false
        if savedFramesGeneration.withLock({ $0 != nil }) {
            armTimelineBridgeForRevival()
        }
        guard let uid = state.devices.first(where: { !state.tried.contains($0) && !state.wedged.contains($0) }),
              let factory = priorityFactory else {
            bridgeGate.lock.withLock { arbiter.withLock { $0.finishPriority() } }
            closeFileAfterBridgeChunk()
            if state.fileWasAbsent, savedFramesGeneration.withLock({ $0 == nil }) {
                try? FileManager.default.removeItem(at: outputURL)
            }
            onGiveUp?()
            return
        }
        state.tried.insert(uid)
        state.current = uid
        state.generation = generation
        state.startedAt = clock()
        prioritySavedAt.withLock { $0 = nil }
        let candidate = PriorityCandidate(session: factory())
        schedulePriorityCheck(generation: generation)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.writePendingTimelineBridge(generation: generation)
            do {
                _ = try self.startEngine(deviceUID: uid, on: candidate.session, generation: generation)
                DispatchQueue.main.async { [weak self] in
                    self?.adoptPriority(candidate, generation: generation)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.priorityState?.generation == generation,
                          self.arbiter.withLock({ $0.phase == .attemptInFlight(generation: generation) }) else { return }
                    self.advancePriority()
                }
                candidate.session.teardown()
            }
        }
    }

    private func adoptPriority(_ candidate: PriorityCandidate, generation: Int) {
        if let state = priorityState, state.generation == generation,
           clock() - state.startedAt >= RestartArbiter.attemptTimeout {
            DispatchQueue.global(qos: .userInitiated).async { candidate.session.teardown() }
            advancePriority()
            return
        }
        guard let state = priorityState, state.generation == generation,
              case .commit = arbiter.withLock({ $0.handle(.attemptReturned(generation: generation, succeeded: true)) }),
              case .adopt = arbiter.withLock({ $0.handle(.commitReady(generation: generation)) }) else {
            DispatchQueue.global(qos: .userInitiated).async { candidate.session.teardown() }
            return
        }
        session = candidate.session
        state.adopted = true
    }

    private func schedulePriorityCheck(generation: Int) {
        scheduleOnMain(1) { [weak self] in self?.checkPriority(generation: generation) }
    }

    private func checkPriority(generation: Int) {
        guard let state = priorityState, state.generation == generation,
              arbiter.withLock({ $0.isLatestAttempt(generation: generation) && $0.phase != .stopped }) else { return }
        let now = clock()
        let lastSaved = prioritySavedAt.withLock { $0 }
        if let lastSaved {
            if !state.healthy {
                state.healthy = true
                state.tried = Set(state.current.map { [$0] } ?? [])
            }
            if now - lastSaved >= MicCaptureProgressPolicy.firstBufferDeadline {
                advancePriority()
                return
            }
        } else if now - state.startedAt >= RestartArbiter.attemptTimeout {
            if !state.adopted, let uid = state.current {
                state.wedged.insert(uid)
                if savedFramesGeneration.withLock({ $0 == nil }) { startupRecoveryFollowedTimeout = true }
            }
            advancePriority()
            return
        }
        schedulePriorityCheck(generation: generation)
    }

    func stopPriorityCapture() {
        guard let state = priorityState else { return }
        bridgeGate.lock.withLock { _ = arbiter.withLock { $0.handle(.stopRequested) } }
        if state.adopted {
            state.adopted = false
            let outgoing = PriorityCandidate(session: session)
            DispatchQueue.global(qos: .userInitiated).async { outgoing.session.teardown() }
        }
        closeFileAfterBridgeChunk()
        if state.fileWasAbsent, savedFramesGeneration.withLock({ $0 == nil }) {
            try? FileManager.default.removeItem(at: outputURL)
        }
    }
}
