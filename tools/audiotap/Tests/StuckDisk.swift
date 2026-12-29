@preconcurrency import AVFoundation
import Darwin
import XCTest

/// `write()` that does not come back before it is told to, as on a volume
/// that stopped answering. A test that never gets to the release, because
/// what it tests waits for the write, fails after `limit` instead of hanging.
final class StuckDisk: @unchecked Sendable {
    private static let limit: TimeInterval = 20
    private let condition = NSCondition()
    private var stuck = true
    private var arrived = false

    func write(_ fd: Int32, _ data: UnsafeRawPointer, _ count: Int) -> Int {
        waitForTheRelease()
        return Darwin.write(fd, data, count)
    }

    func waitForTheRelease() {
        condition.lock()
        arrived = true
        condition.broadcast()
        let deadline = Date(timeIntervalSinceNow: Self.limit)
        while stuck {
            guard condition.wait(until: deadline) else {
                XCTFail("the write was not released: something waits for it")
                stuck = false
                break
            }
        }
        condition.unlock()
    }

    /// Until the writer is inside the call.
    func waitForAWrite() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: 10)
        while !arrived {
            guard condition.wait(until: deadline) else { return false }
        }
        return true
    }

    func release() {
        condition.lock()
        stuck = false
        condition.broadcast()
        condition.unlock()
    }
}

/// The same for the microphone's track.
final class StuckAudioFile: AVAudioFile, @unchecked Sendable {
    let disk = StuckDisk()
    /// The writes work, and the one that brings the header up to date does not
    /// return. It comes when the file is let go of.
    var isStuckOnlyAtItsEnd = false

    override func write(from buffer: AVAudioPCMBuffer) throws {
        if !isStuckOnlyAtItsEnd { disk.waitForTheRelease() }
        try super.write(from: buffer)
    }

    deinit {
        if isStuckOnlyAtItsEnd { disk.waitForTheRelease() }
    }
}
