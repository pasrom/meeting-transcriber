@testable import AudioTapLib
import CMicInput
import Darwin
import os
import XCTest

/// The way of the app's audio from the IO proc to the file: the callback never
/// waits for the writer, and nothing is lost or out of place because of it.
@available(macOS 14.2, *)
final class AppTapIntakeTests: XCTestCase {
    private let tap = ScriptedTap()
    private let disk = StuckDisk()
    private let start = mach_absolute_time()

    private func stamp(_ cycle: Int) -> UInt64 {
        start + secondsToMachTicks(Double(cycle) * ScriptedTap.cycleSeconds)
    }

    private func deliver(_ level: Float, cycles: Range<Int>, frames: Int = ScriptedTap.framesPerCycle) {
        for cycle in cycles {
            tap.deliver(level, stamped: stamp(cycle), frames: frames)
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
        let capture = tap.makeCapture(writingTo: nil)
        try capture.start()
        defer { capture.stop() }
        func handleEveryOther(_ buffers: Range<Int>, lost: UInt64) {
            for buffer in buffers {
                var slice = MicInputSlice()
                slice.hostTime = stamp(2 * buffer)
                slice.lostFrames = lost
                capture.noteIOTiming(of: slice, droppedFrames: lost, isFirstOfTap: false)
                _ = capture.adoptDeliveredRate(frames: ScriptedTap.framesPerCycle, hostTicks: slice.hostTime)
            }
        }
        handleEveryOther(0 ..< 200, lost: UInt64(ScriptedTap.framesPerCycle))
        XCTAssertEqual(capture.actualSampleRate, ScriptedTap.rate)

        handleEveryOther(200 ..< 400, lost: 0)
        XCTAssertEqual(capture.actualSampleRate, ScriptedTap.rate / 2, "without a loss it is the device")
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
        // However slow this machine is, the change waits for the writer here.
        capture.writerRestartWait = 15
        try capture.start()
        deliver(0.25, cycles: 0 ..< 1)
        XCTAssertTrue(disk.waitForAWrite())
        deliver(0.25, cycles: 1 ..< 100)

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [disk] in disk.release() }
        capture.handleOutputDeviceChanged()
        XCTAssertEqual(track.samples.count, position(100), accuracy: 32, "all of it is written when the change returns")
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

    /// The old tap's last callback is held off for longer than the change waits
    /// for the writer. What it brings is still wanted.
    func testARestartWaitsForACallbackThatIsStillInside() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        capture.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.01) { _ in .giveUp }
        // Short, so that the callback is far from the second it is given.
        capture.writerRestartWait = 0.05
        try capture.start()
        deliver(0.25, cycles: 0 ..< 50)
        try tap.deliverSlowly(0.5, stamped: (50 ..< 60).map(stamp), after: 2 * capture.writerRestartWait)

        capture.handleOutputDeviceChanged()
        wait(until: "the new tap is adopted") { self.tap.tapsBuilt == 2 && capture.isRunning }
        deliver(0.75, cycles: 100 ..< 150)
        capture.stop()

        let samples = track.samples
        assert(part(samples, 0 ..< 50), are: 0.25)
        assert(part(samples, 50 ..< 60), are: 0.5)
        assert(part(samples, 60 ..< 100), are: 0)
        assert(part(samples, 100 ..< 150), are: 0.75)
    }

    /// A callback that takes long says nothing about the disk.
    func testTheTimeACallbackIsInsideIsNotTheWriters() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        try capture.start()
        try tap.deliverSlowly(0.5, stamped: [stamp(0)], after: 0.5)
        let limit = WriterLimit(10)

        let begin = DispatchTime.now().uptimeNanoseconds

        XCTAssertTrue(capture.stopCapture(within: limit))

        // How long the writer took is in both, so a slow machine is no matter.
        let took = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1e9
        var left: TimeInterval = 0
        _ = limit.spend { deadline in
            left = Double(deadline.uptimeNanoseconds - DispatchTime.now().uptimeNanoseconds) / 1e9
            return true
        }
        XCTAssertGreaterThan(took - (10 - left), 0.1, "the wait for the callback was counted")
        capture.stop()
    }

    /// The change returns although the disk holds the old tap's audio. The new tap
    /// is built only behind that audio, which is still converted from the old
    /// device's rate, and once, however often the output changes meanwhile.
    func testARestartOnAStuckDiskWaitsForTheWriterOffTheMainThread() throws {
        let track = ScriptedTrack(for: self)
        tap.rates.withLock { $0 = [ScriptedTap.rate, ScriptedTap.rate * 2] }
        let capture = tap.makeCapture(writingTo: track.fd)
        capture.trackWriter.writeBytes = disk.write
        capture.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.01) { _ in .giveUp }
        try capture.start()
        deliver(0.25, cycles: 0 ..< 1)
        XCTAssertTrue(disk.waitForAWrite())
        deliver(0.25, cycles: 1 ..< 100)

        let begin = Date()
        capture.handleOutputDeviceChanged()
        XCTAssertLessThan(Date().timeIntervalSince(begin), 3, "the main thread waits only briefly")
        capture.handleOutputDeviceChanged()
        capture.handleOutputDeviceChanged()
        XCTAssertEqual(track.samples.count, 0, "precondition: the disk is still stuck")
        // Long enough for the new tap, were it not to wait.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertEqual(tap.tapsDestroyed, 1)
        XCTAssertEqual(tap.tapsBuilt, 1, "the old tap's audio is not written yet")

        disk.release()
        wait(until: "the new tap is adopted") { self.tap.tapsBuilt == 2 && capture.isRunning }
        deliver(0.75, cycles: 200 ..< 300, frames: ScriptedTap.framesPerCycle * 2)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertEqual(tap.tapsBuilt, 2)
        capture.stop()

        XCTAssertEqual(tap.measuredRateReadings, 2, "each tap's own rate")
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
