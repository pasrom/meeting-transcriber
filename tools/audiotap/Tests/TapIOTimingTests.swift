@testable import AudioTapLib
import Darwin
import XCTest

/// The numbers a field report carries about sound missing from the app track.
@available(macOS 14.2, *)
final class TapIOTimingTests: XCTestCase {
    private let tap = ScriptedTap()

    /// Cycles 5 and 10 to 77 never come: the shortest gap there is, and the
    /// longest one seen in a test recording.
    func testSkippedCyclesAreCountedWithTheirLength() throws {
        let track = ScriptedTrack(for: self)
        let capture = tap.makeCapture(writingTo: track.fd)
        try capture.start()
        let start = mach_absolute_time()

        for cycle in 0 ..< 100 where cycle != 5 && !(10 ..< 78).contains(cycle) {
            tap.deliver(0.5, stamped: start + secondsToMachTicks(Double(cycle) * ScriptedTap.cycleSeconds))
        }
        capture.stop()

        let total = capture.ioTiming.total
        XCTAssertEqual(total.gaps, 2, "and not the resampler's first frames")
        XCTAssertEqual(total.filledSeconds, 69 * ScriptedTap.cycleSeconds, accuracy: 0.001)
        XCTAssertEqual(total.longestGapSeconds, 68 * ScriptedTap.cycleSeconds, accuracy: 0.001)
        XCTAssertEqual(track.samples.count, Int(100 * ScriptedTap.cycleSeconds * 16000), accuracy: 32)
    }

    /// A slow write shows in the ring and not in the callback, a callback that
    /// comes late shows as its delay and not in the ring.
    func testASlowWriteAndALateCallbackAreToldApart() throws {
        let slow = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        let (writing, mayWrite) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        slow.trackWriter.writeBytes = { fd, data, count in
            writing.signal()
            mayWrite.wait()
            mayWrite.signal()
            return Darwin.write(fd, data, count)
        }
        try slow.start()
        // Stamped ahead of the callback, so that no delay is possible however
        // busy the machine is.
        tap.deliver(0.5, stamped: mach_absolute_time() + secondsToMachTicks(60))
        XCTAssertEqual(writing.wait(timeout: .now() + 10), .success)
        for _ in 0 ..< 2 {
            tap.deliver(0.5, stamped: mach_absolute_time() + secondsToMachTicks(60))
        }
        usleep(300_000)
        mayWrite.signal()
        slow.stop()
        let total = slow.ioTiming.total
        XCTAssertGreaterThanOrEqual(total.longestWaitSeconds, 0.3)
        XCTAssertGreaterThan(total.longestCallbackSeconds, 0, "of the callbacks before the last")
        XCTAssertLessThan(total.longestCallbackSeconds, 0.3)
        XCTAssertEqual(total.longestDelaySeconds, 0)

        let late = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        try late.start()
        for _ in 0 ..< 2 {
            tap.deliver(0.5, stamped: mach_absolute_time() - secondsToMachTicks(5))
        }
        late.stop()
        XCTAssertGreaterThanOrEqual(late.ioTiming.total.longestDelaySeconds, 5)
        XCTAssertLessThan(late.ioTiming.total.longestWaitSeconds, 5)
    }

    /// Not of any tap, or every restart would look like a slow write.
    func testTheWaitForTheAdoptionOfATapIsNotCounted() throws {
        let capture = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        for _ in 0 ..< 2 {
            let session = try XCTUnwrap(capture.performAttempt())
            for _ in 0 ..< 3 {
                tap.deliver(0.5, stamped: mach_absolute_time())
            }
            usleep(20000)
            capture.install(session)
            capture.stopCapture()
            XCTAssertTrue(session.hasDelivered, "precondition: the buffers were handled")
        }
        XCTAssertEqual(capture.ioTiming.total.longestWaitSeconds, 0)
    }

    /// The gap in front of that buffer is in the window, so its delay has to be.
    func testTheDelayOfTheBufferThatEndsAWindowIsInThatWindow() throws {
        let capture = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        _ = capture.debugRMS.tick(intervalSeconds: 0) // due with the next buffer
        try capture.start()
        tap.deliver(0.5, stamped: mach_absolute_time() - secondsToMachTicks(5))
        capture.stop()

        XCTAssertGreaterThanOrEqual(capture.ioTiming.total.longestDelaySeconds, 5)
        XCTAssertEqual(capture.ioTiming.takeReport(verbose: true)?.longestDelaySeconds, 0, "the next window starts empty")
    }

    // MARK: - What is logged

    func testAWindowWithoutAGapIsLoggedOnlyWhenVerbose() {
        var timing = TapIOTiming()
        timing.noteBuffer(stamped: 0, arrived: 10, handled: 20, longestCallback: 5, isFirstOfTap: false)
        XCTAssertNil(timing.takeReport(verbose: false))

        timing.noteBuffer(stamped: 0, arrived: 10, handled: 20, longestCallback: 5, isFirstOfTap: false)
        XCTAssertNotNil(timing.takeReport(verbose: true))
    }

    func testAReportCoversItsOwnWindowOnly() {
        var timing = TapIOTiming()
        timing.noteGap(seconds: 0.5)
        XCTAssertEqual(timing.takeReport(verbose: false)?.gaps, 1)
        timing.noteGap(seconds: 0.25)
        XCTAssertEqual(timing.takeReport(verbose: false)?.longestGapSeconds, 0.25)
        XCTAssertEqual(timing.takeReport(verbose: true), TapIOTiming.Window())
        XCTAssertEqual(timing.total.filledSeconds, 0.75)
    }

    func testReportsWithoutTheVerboseSettingAreBounded() {
        var timing = TapIOTiming()
        let logged = (0 ..< 100).count { _ in
            timing.noteGap(seconds: 0.5)
            return timing.takeReport(verbose: false) != nil
        }
        XCTAssertEqual(logged, TapIOTiming.maxUngatedReports)
        XCTAssertEqual(timing.total.gaps, 100, "the totals go on")
    }

    /// The capture passes its own setting on: a report it takes without the
    /// verbose one comes out of the bounded number, one it takes with it does not.
    func testTheCaptureTakesItsReportsByTheVerboseSetting() throws {
        for (verbose, left) in [(false, TapIOTiming.maxUngatedReports - 1), (true, TapIOTiming.maxUngatedReports)] {
            let capture = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd, debugLogging: verbose)
            try capture.start()
            capture.ioTiming.noteGap(seconds: 0.5)
            _ = capture.debugRMS.tick(intervalSeconds: 0) // due with the next buffer
            tap.deliver(0.5, stamped: mach_absolute_time())
            capture.stop()

            let logged = (0 ..< 100).count { _ in
                capture.ioTiming.noteGap(seconds: 0.5)
                return capture.ioTiming.takeReport(verbose: false) != nil
            }
            XCTAssertEqual(logged, left, "verbose: \(verbose)")
        }
    }

    func testAStampOfZeroIsNoDelay() {
        var timing = TapIOTiming()
        timing.noteBuffer(stamped: 0, arrived: 10, handled: 10, longestCallback: 0, isFirstOfTap: false)
        XCTAssertEqual(timing.total, TapIOTiming.Window())
    }

    /// A stamp can lie a moment ahead of the callback.
    func testAStampAheadOfTheCallbackIsNoDelay() {
        var timing = TapIOTiming()
        timing.noteBuffer(stamped: 20, arrived: 10, handled: 10, longestCallback: 0, isFirstOfTap: false)
        XCTAssertEqual(timing.total, TapIOTiming.Window())
    }

    func testTheSummaryNamesItsUnits() {
        var window = TapIOTiming.Window()
        window.noteGap(seconds: 0.725)
        window.noteBuffer(delay: 0.0127, wait: 0.0031, callback: 0.0004)
        window.droppedSeconds = 0.25
        XCTAssertEqual(
            window.summary,
            "gaps=1 filled=0.725s longestGap=0.725s longestCallback=0.4ms longestDelay=12.7ms longestWait=3.1ms dropped=0.250s",
        )
    }
}
