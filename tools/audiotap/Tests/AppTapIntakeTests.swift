@testable import AudioTapLib
import Darwin
import os
import XCTest

/// The way of the app's audio from the IO proc to the file: the callback never
/// waits for the writer, and nothing is lost or out of place because of it.
@available(macOS 14.2, *)
final class AppTapIntakeTests: XCTestCase {
    /// `write()` that does not come back before it is told to, as on a volume
    /// that stopped answering. A test that never gets to the release, because
    /// the callback waits for the write, fails after `limit` instead of hanging.
    private final class StuckDisk: @unchecked Sendable {
        private static let limit: TimeInterval = 20
        private let condition = NSCondition()
        private var stuck = true
        private var arrived = false

        func write(_ fd: Int32, _ data: UnsafeRawPointer, _ count: Int) -> Int {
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
            return Darwin.write(fd, data, count)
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

    private let tap = ScriptedTap()
    private let disk = StuckDisk()
    private let start = mach_absolute_time()

    private func stamp(_ cycle: Int) -> UInt64 {
        start + secondsToMachTicks(Double(cycle) * ScriptedTap.cycleSeconds)
    }

    private func deliver(_ level: Float, cycles: Range<Int>) {
        for cycle in cycles {
            tap.deliver(level, stamped: stamp(cycle))
        }
    }

    /// Frames of the 16 kHz track up to the start of `cycle`.
    private func position(_ cycle: Int) -> Int {
        Int((Double(cycle) * ScriptedTap.cycleSeconds * speechSampleRate).rounded())
    }

    /// The track from `cycles`, clear of the resampler's edges.
    private func part(_ track: [Float], _ cycles: Range<Int>) -> ArraySlice<Float> {
        let range = (position(cycles.lowerBound) + 100) ..< (position(cycles.upperBound) - 100)
        guard track.count >= range.upperBound else {
            XCTFail("the track ends at \(track.count), before \(range.upperBound)")
            return []
        }
        return track[range]
    }

    /// But for the few frames the anchor puts in after a converter or a gap,
    /// see `TapIOTiming.shortestGapSeconds`.
    private func assert(_ samples: ArraySlice<Float>, are level: Float, line: UInt = #line) {
        let off = samples.indices.filter { abs(samples[$0] - level) > 0.01 }
        XCTAssertLessThanOrEqual(off.count, 11, "expected \(level) throughout \(samples.startIndex)..<\(samples.endIndex)", line: line)
    }

    /// Every callback is made while the first write is still out: if one waited
    /// for the writer, this test would not get to the release in time.
    func testTheCallbackReturnsWhileAWriteIsStuckAndNothingIsLost() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        capture.trackWriter.writeBytes = disk.write
        try capture.start()

        deliver(0.5, cycles: 0 ..< 1)
        XCTAssertTrue(disk.waitForAWrite())
        deliver(0.5, cycles: 1 ..< 200)
        XCTAssertTrue(track.samples.isEmpty, "precondition: the write is still out")
        disk.release()
        capture.stop()

        XCTAssertEqual(track.samples.count, position(200), accuracy: 32)
        assert(part(track.samples, 0 ..< 200), are: 0.5)
        XCTAssertEqual(capture.ioTiming.total.gaps, 0)
        XCTAssertEqual(capture.ioTiming.total.droppedSeconds, 0)
    }

    /// The stop has to wait for the writer, or the caller closes the file under it.
    func testTheStopWritesWhatIsStillWaiting() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        capture.trackWriter.writeBytes = disk.write
        try capture.start()
        deliver(0.5, cycles: 0 ..< 1)
        XCTAssertTrue(disk.waitForAWrite())
        deliver(0.5, cycles: 1 ..< 50)

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [disk] in disk.release() }
        capture.stop()

        // Asked of the gate: a callback into a freed ring may write nothing too.
        XCTAssertTrue(tap.gateIsShut(ofTap: 0))
        let atTheStop = track.samples
        XCTAssertEqual(atTheStop.count, position(50), accuracy: 32)
        deliver(0.9, cycles: 50 ..< 60)
        settle(0.2)
        XCTAssertEqual(track.samples, atTheStop, "a callback after the stop writes nothing")
    }

    /// More than the ring holds: the newest audio is lost, counted, and
    /// silence of its length keeps what follows where it belongs.
    func testAnOverflowIsCountedAndBecomesSilence() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        capture.trackWriter.writeBytes = disk.write
        try capture.start()
        deliver(0.25, cycles: 0 ..< 1)
        XCTAssertTrue(disk.waitForAWrite())

        // One buffer was taken out before its write got stuck.
        let held = 1 + AppTapIntake.ringSeconds * ScriptedTap.rate / ScriptedTap.framesPerCycle
        deliver(0.25, cycles: 1 ..< held)
        deliver(0.5, cycles: held ..< held + 100)
        disk.release()
        wait(until: "the ring is empty") { track.samples.count >= self.position(held) - 32 }
        deliver(0.75, cycles: held + 100 ..< held + 150)
        capture.stop()

        let samples = track.samples
        XCTAssertEqual(samples.count, position(held + 150), accuracy: 32)
        assert(part(samples, 0 ..< held), are: 0.25)
        assert(part(samples, held ..< held + 100), are: 0)
        assert(part(samples, held + 100 ..< held + 150), are: 0.75)
        let total = capture.ioTiming.total
        XCTAssertEqual(total.droppedSeconds, 100 * ScriptedTap.cycleSeconds, accuracy: 0.001)
        XCTAssertEqual(total.gaps, 1)
    }

    /// A stop or a restart waits for the backlog. With a write for every buffer
    /// that is minutes on a volume that takes 0.1 s for each.
    func testABacklogTakesFewWritesAndStaysInPlace() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        capture.trackWriter.writeBytes = { [disk] fd, data, count in
            writes.withLock { $0 += 1 }
            return disk.write(fd, data, count)
        }
        try capture.start()
        deliver(0.25, cycles: 0 ..< 1)
        XCTAssertTrue(disk.waitForAWrite())
        deliver(0.25, cycles: 1 ..< 400)
        deliver(0.75, cycles: 500 ..< 900)
        // Too short for the resampler to give anything back for it: the last
        // buffer must not be what brings the others into the file.
        tap.deliver(0.75, stamped: stamp(900), frames: 1)
        disk.release()
        capture.stop()

        let samples = track.samples
        XCTAssertEqual(samples.count, position(900), accuracy: 32)
        assert(part(samples, 0 ..< 400), are: 0.25)
        assert(part(samples, 400 ..< 500), are: 0)
        assert(part(samples, 500 ..< 900), are: 0.75)
        // 8.5 s in pieces of a second, and some that a gap or a rounding fill cut short.
        XCTAssertLessThanOrEqual(writes.withLock { $0 }, 20, "for 801 buffers")
    }

    /// The writer is half as fast as the audio and the ring is full: every other
    /// buffer is lost, and what is left looks like a device at half the rate.
    func testWhatAFullRingLeftOutIsNotTakenForAnotherRate() throws {
        let capture = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        capture.trackWriter.writeBytes = disk.write
        try capture.start()
        let begin = start - secondsToMachTicks(30)
        func deliverEveryOther(_ buffers: Range<Int>) {
            for buffer in buffers {
                tap.deliver(0.5, stamped: begin + secondsToMachTicks(Double(2 * buffer) * ScriptedTap.cycleSeconds))
            }
        }
        deliverEveryOther(0 ..< 1)
        XCTAssertTrue(disk.waitForAWrite())
        deliverEveryOther(1 ..< 1 + AppTapIntake.ringSeconds * ScriptedTap.rate / ScriptedTap.framesPerCycle + 20)
        disk.release()
        capture.stop()

        XCTAssertGreaterThan(capture.ioTiming.total.droppedSeconds, 0, "precondition")
        XCTAssertEqual(capture.actualSampleRate, ScriptedTap.rate)
    }

    // MARK: - Restarts

    /// The new tap's first buffer asks its device for the rate only while the
    /// capture runs, and it can already be waiting. The watchdog's clock is read
    /// inside the installation, before anything leaves the ring.
    func testARestartCountsAsRunningBeforeItsTapIsInstalled() throws {
        let observed = OSAllocatedUnfairLock<AppAudioCapture?>(initialState: nil)
        let readings = OSAllocatedUnfairLock<[(tap: ObjectIdentifier, running: Bool)]>(initialState: [])
        let tap = ScriptedTap {
            if Thread.isMainThread, let capture = observed.withLock({ $0 }), let session = capture.tapSession {
                let reading = (tap: ObjectIdentifier(session), running: capture.isRunning)
                readings.withLock { $0.append(reading) }
            }
            return machTicksToSeconds(mach_absolute_time())
        }
        let capture = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        capture.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.01)
        try capture.start()
        let first = try XCTUnwrap(capture.tapSession)
        observed.withLock { $0 = capture }
        defer { observed.withLock { $0 = nil } }

        capture.handleOutputDeviceChanged()
        wait(until: "the new tap is adopted") { tap.tapsBuilt == 2 && capture.isRunning }
        let second = try XCTUnwrap(capture.tapSession)
        capture.stop()

        XCTAssertNotIdentical(first, second, "precondition")
        let duringTheInstallation = readings.withLock { $0 }.first { $0.tap == ObjectIdentifier(second) }
        XCTAssertEqual(duringTheInstallation?.running, true)
    }

    /// The old tap's audio is still waiting when the device changes. It comes
    /// before the new tap's, whose device can have another rate.
    func testARestartKeepsWhatIsWaitingAndTheOrder() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        capture.trackWriter.writeBytes = disk.write
        let fastRetry: @Sendable (Int) -> CaptureRestartRetryAction = { _ in .giveUp }
        capture.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.01, decideRetry: fastRetry)
        try capture.start()
        deliver(0.25, cycles: 0 ..< 1)
        XCTAssertTrue(disk.waitForAWrite())
        deliver(0.25, cycles: 1 ..< 100)

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [disk] in disk.release() }
        capture.handleOutputDeviceChanged()
        wait(until: "the new tap is adopted") { self.tap.tapsBuilt == 2 && capture.isRunning }
        XCTAssertTrue(tap.gateIsShut(ofTap: 0))
        tap.deliver(0.9, stamped: stamp(120), toTap: 0)
        deliver(0.75, cycles: 200 ..< 300)
        capture.stop()

        let samples = track.samples
        XCTAssertEqual(samples.count, position(300), accuracy: 32)
        assert(part(samples, 0 ..< 100), are: 0.25)
        assert(part(samples, 100 ..< 200), are: 0)
        assert(part(samples, 200 ..< 300), are: 0.75)
    }

    /// An attempt that came back too late is destroyed without having been
    /// installed. What it captured belongs to no recording, and the file may
    /// be closed already.
    func testATapThatIsNeverAdoptedWritesNothing() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)

        let session = try XCTUnwrap(capture.performAttempt())
        deliver(0.5, cycles: 0 ..< 20)
        session.destroy()

        XCTAssertTrue(track.samples.isEmpty)
        XCTAssertEqual(capture.appFirstFrameTime, 0)
        XCTAssertFalse(session.hasDelivered)
    }

    /// Its device runs from inside the attempt, the adoption follows later.
    func testAudioFromBeforeTheAdoptionIsKept() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)

        let session = try XCTUnwrap(capture.performAttempt())
        deliver(0.5, cycles: 0 ..< 20)
        capture.install(session)
        deliver(0.5, cycles: 20 ..< 40)
        session.destroy()

        XCTAssertEqual(track.samples.count, position(40), accuracy: 32)
    }

    // MARK: - Warnings

    /// The noise-floor warning needs two full minutes. A buffer that waited must
    /// not stretch them: here silence is one second short when it arrives, and
    /// is handled after the two minutes are over.
    func testABufferThatWaitedIsJudgedByWhenItArrived() throws {
        let capture = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        let session = try XCTUnwrap(capture.performAttempt())
        deliver(0, cycles: 0 ..< 1)
        let second = machTicksToSeconds(mach_absolute_time()).rounded(.down)
        let silentSince = second - AppNoiseFloorLimits.windowSeconds + 1
        capture.noiseFloorSensor.withLock { $0.observe(sumOfSquares: 0, samples: 1024, now: silentSince) }

        while machTicksToSeconds(mach_absolute_time()) < second + 1 {
            usleep(10000)
        }
        capture.install(session)
        session.destroy()

        XCTAssertTrue(session.hasDelivered, "precondition: the buffer was handled")
        XCTAssertFalse(capture.carriesOnlyNoiseFloor)
    }

    // MARK: - Teardown

    func testTheFirstBufferOfARunningCaptureReadsTheMeasuredRate() throws {
        let capture = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        try capture.start()
        deliver(0.5, cycles: 0 ..< 20)
        wait(until: "the rate is read") { self.tap.measuredRateReadings > 0 }
        capture.stop()

        XCTAssertEqual(tap.measuredRateReadings, 1)
    }

    /// The main thread waits for the emptying of the ring. A question to a
    /// coreaudiod that hangs would hold it there.
    func testABufferLeftForTheTeardownAsksTheDeviceNothing() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        let session = try XCTUnwrap(capture.performAttempt())
        deliver(0.5, cycles: 0 ..< 20)

        XCTAssertFalse(capture.isRunning, "precondition: as `stopCapture` leaves it before the teardown")
        capture.install(session)
        session.destroy()

        XCTAssertEqual(track.samples.count, position(20), accuracy: 32)
        XCTAssertEqual(tap.measuredRateReadings, 0)
    }

    /// Nobody stops it any more, so its tap and its thread have to end by themselves.
    func testACaptureLetGoOfWithoutAStopGivesItsTapBack() throws {
        var capture: AppAudioCapture? = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        try capture?.start()
        weak let intake = capture?.tapSession?.intake
        XCTAssertNotNil(intake)
        capture = nil

        wait(until: "the tap is destroyed") { self.tap.tapsDestroyed == 1 }
        wait(until: "its thread has ended") { intake == nil }
    }

    // MARK: - Stamps

    /// The offset between the tracks and the echo reference go by when the
    /// audio came, not by when the writer got to it.
    func testABufferThatWaitedKeepsTheTimeItArrivedAt() throws {
        let stamps = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let capture = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd) { buffer in
            stamps.withLock { $0.append(buffer.hostTime) }
        }
        capture.trackWriter.writeBytes = disk.write
        let session = try XCTUnwrap(capture.performAttempt())
        deliver(0.5, cycles: 0 ..< 20)
        let delivered = mach_absolute_time()
        usleep(20000)
        capture.install(session)
        disk.release()
        session.destroy()

        let seen = stamps.withLock { $0 }
        XCTAssertEqual(seen.count, 20)
        XCTAssertTrue(seen.allSatisfy { (start ... delivered).contains($0) })
        XCTAssertTrue((start ... delivered).contains(capture.appFirstFrameTime))
    }

    // MARK: - Helpers

    private func wait(until what: String, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 10)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        XCTAssertTrue(condition(), "never came: \(what)", line: line)
    }
}
