import AVFoundation
import os

/// The host's clock for a test that stamps its buffers itself: it moves only
/// when told, so no test depends on how long a sleep took.
final class ManualHostClock: Sendable {
    private let now = OSAllocatedUnfairLock(initialState: mach_absolute_time())

    var ticks: UInt64 {
        now.withLock { $0 }
    }

    func advance(_ seconds: Double) {
        now.withLock { $0 += AVAudioTime.hostTime(forSeconds: seconds) }
    }
}
