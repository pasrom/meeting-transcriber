@preconcurrency import AVFoundation
import CMicInput
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicInputSession")

/// The thread between the ring and the capture: the tap block allocates,
/// converts, takes locks and writes files, none of which may happen on the
/// HAL's realtime thread.
///
/// It owns the ring once started and frees it on its way out, if whoever
/// closed it could rule out a callback still inside.
///
/// Unchecked: `assembler` and `reportedDrops` belong to the thread, the rest is
/// behind locks.
final class MicInputWorker: @unchecked Sendable {
    private struct State {
        var closing = false
        /// Whether what is still in the ring is wanted when closing.
        var finishing = false
        var mayFreeRing = false
        var suspended = false
        /// The recording is over, so the device's changes no longer matter.
        var isLast = false
        /// What was taken up to now belongs to a device that changed. Outlives
        /// `suspended` until the thread has thrown it away.
        var stale = false
        /// Set by the thread itself. A later thread can only have the same
        /// identity once this one ended, and then there is nothing to wait for.
        var thread: ObjectIdentifier?
    }

    /// How long it sleeps with nothing arriving before it hands on what it
    /// has. Longer than any device's callback interval.
    private static let idleMilliseconds: UInt32 = 200

    private let ring: OpaquePointer
    private let block: AVAudioNodeTapBlock
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Held while the block runs.
    private let delivering = NSLock()
    /// Entered until the block has run for the last time.
    let ended = DispatchGroup()
    private var assembler: MicInputAssembler
    private var reportedDrops = false

    init(ring: OpaquePointer, format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) {
        self.ring = ring
        self.block = block
        assembler = MicInputAssembler(format: format)
        ended.enter()
        let thread = Thread { [self] in run() }
        thread.name = "com.meetingtranscriber.audiotap.mic-input"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Whether to drop what arrives: the device no longer delivers what the
    /// block's converter was built for.
    func setSuspended(_ suspended: Bool) {
        state.withLock { state in
            guard !state.isLast else { return }
            state.suspended = suspended
            state.stale = state.stale || suspended
            // To throw away what is stale before anything good arrives.
            if !state.closing { MicInputRingWake(ring) }
        }
    }

    /// Nothing more is coming, and what waits was captured before any change the
    /// device reports from here on: keep it.
    func keepWhatWaits() {
        state.withLock { $0.isLast = true }
    }

    /// End the thread, `finishing` after it handed on everything captured.
    /// Returns whether no block is running and none will run any more, waiting
    /// at most `timeout` for one that is: a block can be
    /// inside a file write, and one to a stuck volume does not return.
    /// `finishing`, the thread goes on after that with what is left until
    /// `ended`.
    ///
    /// Called from inside the block, which drops the handler's last reference
    /// if the recording was let go of meanwhile, it does not wait for itself.
    func close(callbacksAreOver: Bool, finishing: Bool, timeout: TimeInterval) -> Bool {
        let isOwnThread = state.withLock { $0.thread } == ObjectIdentifier(Thread.current)
        state.withLock { state in
            state.closing = true
            state.finishing = finishing && !isOwnThread
            state.mayFreeRing = callbacksAreOver
            // Under the lock: the thread frees the ring only after it saw
            // `closing`, so not before this returned.
            MicInputRingWake(ring)
        }
        guard !isOwnThread else { return true }
        if finishing, ended.wait(timeout: .now() + timeout) == .timedOut { return false }
        guard delivering.lock(before: Date(timeIntervalSinceNow: timeout)) else { return false }
        delivering.unlock()
        return true
    }

    private func run() {
        let thread = ObjectIdentifier(Thread.current)
        state.withLock { $0.thread = thread }
        defer { ended.leave() }
        var slice = MicInputSlice()
        while true {
            let (closing, finishing) = state.withLock { ($0.closing, $0.finishing) }
            if closing, !finishing { break }
            discardStale()
            guard MicInputRingPeek(ring, &slice) else {
                if closing || !MicInputRingWait(ring, Self.idleMilliseconds) { deliver(assembler.flush()) }
                if closing { break }
                continue
            }
            autoreleasepool {
                let blocks = assembler.add(slice) { MicInputRingCopyChannel(ring, $0, $1) }
                MicInputRingConsume(ring)
                deliver(blocks)
            }
            reportDrops()
        }
        logTotals()
        if state.withLock({ $0.mayFreeRing }) { MicInputRingDestroy(ring) }
    }

    /// Throw away what a changed device delivered, on this thread because
    /// ring and open block are its own. Without it, audio from before and
    /// after the change would be joined under the first one's stamp.
    private func discardStale() {
        let stale = state.withLock { state in
            defer { state.stale = state.suspended }
            return state.stale
        }
        guard stale else { return }
        _ = assembler.flush()
        var slice = MicInputSlice()
        while MicInputRingPeek(ring, &slice) {
            MicInputRingConsume(ring)
        }
    }

    private func deliver(_ blocks: [MicInputAssembler.Block]) {
        for next in blocks {
            delivering.lock()
            defer { delivering.unlock() }
            guard state.withLock({ (!$0.closing || $0.finishing) && !$0.stale }) else { continue }
            autoreleasepool { block(next.buffer, next.time) }
        }
    }

    /// Once: a consumer that cannot keep up drops with every callback.
    private func reportDrops() {
        guard !reportedDrops, MicInputRingDroppedFrames(ring) > 0 else { return }
        reportedDrops = true
        logger.warning("Mic: the capture could not keep up with the microphone, audio was dropped")
    }

    private func logTotals() {
        let dropped = MicInputRingDroppedFrames(ring)
        let rejected = MicInputRingRejectedCallbacks(ring)
        guard dropped > 0 || rejected > 0 else { return }
        logger.warning(
            "Mic: dropped \(dropped, privacy: .public) frames, and \(rejected, privacy: .public) callbacks in another layout than the input was opened for",
        )
    }
}
