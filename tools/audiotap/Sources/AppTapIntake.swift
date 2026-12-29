import CMicInput
import Foundation
import os

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppTapIntake")

/// Between one tap's IO proc and the app track.
///
/// The IO proc copies its buffer into a ring and returns
/// (`MicInputGateIOProc`, shared with the microphone). Everything that can
/// block or take long, resampling, the file, locks, logs and the live captions,
/// runs on the capture's write queue, which a thread of this type calls. It used
/// to run inside the callback, so a slow write held up the IO thread, and
/// coreaudiod skips the cycles a client is late for.
///
/// **Order.** The write queue is what keeps the track in order across a
/// restart: `close` empties the ring on it before it returns, and the next
/// tap's ring is emptied on the same queue, after it was adopted. It is also
/// why `close` waits: what is in the ring belongs to the old tap's rate.
///
/// **Adoption.** The ring fills from the first callback, but nothing leaves it
/// before `start`. An attempt that is never adopted is closed without it, and
/// what it captured is thrown away.
///
/// Unchecked: `ring` and `gate` are set by `open` before the device runs and
/// not changed again, everything else is confined to the write queue.
@available(macOS 14.2, *)
final class AppTapIntake: @unchecked Sendable {
    /// One buffer: its stamps, its interleaved samples, their size in bytes, and
    /// whether another one waits behind it, which then follows at once.
    typealias Deliver = @Sendable (MicInputSlice, UnsafeMutableRawPointer, Int, Bool) -> Void

    /// How much audio the ring holds while the writer is held up. The longest
    /// stretch lost so far was 0.72 s, so this is for a disk that stops
    /// answering for some seconds; it is chosen, not measured. 3.8 MB for
    /// stereo at 48 kHz. The ring also ends at 2048 callbacks, which is 5.5 s
    /// for a device with buffers of 128 frames and 21.8 s with the usual 512.
    static let ringSeconds = 10
    /// The tap is a stereo mixdown. One with more channels gets less time.
    private static let ringChannels = 2
    /// What a rate has to be in for the ring to be sized by it.
    private static let ringRates = 8000 ... 192_000

    /// How long a teardown waits for a callback to leave: microseconds, unless
    /// its thread is held off.
    private static let teardownTimeout: TimeInterval = 1
    /// Every callback and the close wake the thread; this is for an owner that
    /// went away while the tap delivers nothing.
    private static let idleMilliseconds: UInt32 = 1000

    private let queue: DispatchQueue
    private var ring: OpaquePointer?
    private var gate: OpaquePointer?
    private let closed = OSAllocatedUnfairLock(initialState: false)

    private var deliver: Deliver?
    private var buffer: [Float] = []
    private var mayFreeRing = false
    private var reportedDrops: UInt64 = 0

    /// `queue` is the capture's write queue, serial.
    init(queue: DispatchQueue) {
        self.queue = queue
    }

    deinit {
        if let ring, mayFreeRing { MicInputRingDestroy(ring) }
    }

    /// Frames lost since the last call because the ring was full. Write queue.
    /// Asked for every buffer that is handed on, so none is missed: a full
    /// ring still has buffers to hand on.
    func takeDroppedFrames() -> UInt64 {
        let dropped = ring.map { MicInputRingDroppedFrames($0) } ?? 0
        defer { reportedDrops = dropped }
        return dropped - reportedDrops
    }

    /// Make the ring for a device at `sampleRate` and return what its IO proc
    /// gets as client data, nil when out of memory.
    func open(sampleRate: Int) -> MicInputGateReference? {
        let rate = min(max(sampleRate, Self.ringRates.lowerBound), Self.ringRates.upperBound)
        guard let ring = MicInputRingCreateForTap(UInt32(rate * Self.ringChannels * Self.ringSeconds)) else { return nil }
        guard let gate = MicInputGateCreate(ring) else {
            MicInputRingDestroy(ring)
            return nil
        }
        self.ring = ring
        self.gate = gate
        return MicInputGateReference(gate: gate)
    }

    /// The tap was adopted: hand on what it captured since it started, and go on.
    ///
    /// `owner` is not retained. If it is let go of without a stop, `orphaned`
    /// is called on this type's thread, within `idleMilliseconds`, and has to
    /// end in `close`; nobody else would, and the thread would go on for good.
    func start(for owner: any AnyObject & Sendable, orphaned: @escaping @Sendable () -> Void, deliver: @escaping Deliver) {
        guard ring != nil else { return }
        queue.async { self.deliver = deliver }
        let thread = Thread { [self, weak owner] in
            while true {
                let arrived = waitForCallback()
                // First: after a stop the owner may be gone as well.
                if closed.withLock({ $0 }) { return }
                if owner == nil { return orphaned() }
                if arrived { queue.sync { deliverWaiting() } }
            }
        }
        thread.name = "com.meetingtranscriber.audiotap.app-tap"
        // Behind it are 10 s of buffer, but the live captions wait for it.
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// No callback adds anything from here on; what waits is still handed on.
    /// Waits for nothing, one inside included: `close` does that.
    func takeNoMore() {
        if let gate { _ = MicInputGateClose(gate, 0) }
    }

    /// No callback adds anything from here on, and what an adopted tap
    /// captured is in the track when this returns. Waits for the write queue,
    /// so as long as a write to its file takes. Not to be called on that queue.
    func close() {
        let callbacksAreOver = gate.map { MicInputGateClose($0, UInt64(Self.teardownTimeout * 1e9)) } ?? true
        if !callbacksAreOver {
            logger.error("App audio: a tap callback did not end; leaving its buffer allocated")
        }
        queue.sync {
            deliverWaiting()
            deliver = nil
            mayFreeRing = callbacksAreOver
        }
        closed.withLock { $0 = true }
        if let ring { MicInputRingWake(ring) }
    }

    /// Whether one came within `idleMilliseconds`.
    private func waitForCallback() -> Bool {
        guard let ring else { return false }
        return MicInputRingWait(ring, Self.idleMilliseconds)
    }

    /// Write queue.
    private func deliverWaiting() {
        guard let ring, let deliver else { return }
        var slice = MicInputSlice()
        var waits = MicInputRingPeek(ring, &slice)
        while waits {
            var next = MicInputSlice()
            let count = Int(slice.frames) * Int(slice.channels)
            if buffer.count < max(count, 1) { buffer = [Float](repeating: 0, count: max(count, 1)) }
            buffer.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                MicInputRingCopyInterleaved(ring, base)
                // Before the delivery: a write that hangs keeps no room occupied.
                MicInputRingConsume(ring)
                waits = MicInputRingPeek(ring, &next)
                autoreleasepool { deliver(slice, UnsafeMutableRawPointer(base), count * MemoryLayout<Float>.size, waits) }
            }
            slice = next
        }
    }
}
