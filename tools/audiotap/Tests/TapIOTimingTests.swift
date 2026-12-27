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

    func testASlowCallbackAndALateOneAreToldApart() throws {
        let slow = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        slow.trackWriter.writeBytes = { fd, data, count in
            usleep(80000)
            return Darwin.write(fd, data, count)
        }
        try slow.start()
        // Stamped ahead of the callback, so that no delay is possible however
        // busy the machine is.
        tap.deliver(0.5, stamped: mach_absolute_time() + secondsToMachTicks(60))
        XCTAssertEqual(slow.ioTiming.total.longestCallbackSeconds, 0, "the first of a tap is left out")
        tap.deliver(0.5, stamped: mach_absolute_time() + secondsToMachTicks(60))
        slow.stop()
        XCTAssertGreaterThanOrEqual(slow.ioTiming.total.longestCallbackSeconds, 0.08)
        XCTAssertEqual(slow.ioTiming.total.longestDelaySeconds, 0)

        let late = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        try late.start()
        for _ in 0 ..< 2 {
            tap.deliver(0.5, stamped: mach_absolute_time() - secondsToMachTicks(5))
        }
        late.stop()
        XCTAssertGreaterThanOrEqual(late.ioTiming.total.longestDelaySeconds, 5)
        XCTAssertLessThan(late.ioTiming.total.longestCallbackSeconds, 5)
    }

    /// Every tap's, not only the recording's: a restart builds a new one.
    func testTheFirstCallbackAfterARestartIsLeftOutToo() throws {
        let capture = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        capture.trackWriter.writeBytes = { fd, data, count in
            usleep(1000)
            return Darwin.write(fd, data, count)
        }
        for _ in 0 ..< 2 {
            try capture.start()
            tap.deliver(0.5, stamped: mach_absolute_time())
            capture.stopCapture()
        }
        XCTAssertEqual(capture.ioTiming.total.longestCallbackSeconds, 0)
        capture.stop()
    }

    /// The gap in front of that buffer is in the window, so its delay has to be.
    func testTheDelayOfTheBufferThatEndsAWindowIsInThatWindow() throws {
        let capture = tap.makeCapture(writingTo: ScriptedTrack(for: self).fd)
        try capture.start()
        _ = capture.debugRMS.tick(intervalSeconds: 0) // due with the next buffer
        tap.deliver(0.5, stamped: mach_absolute_time() - secondsToMachTicks(5))
        capture.stop()

        XCTAssertGreaterThanOrEqual(capture.ioTiming.total.longestDelaySeconds, 5)
        XCTAssertEqual(capture.ioTiming.takeReport(verbose: true)?.longestDelaySeconds, 0, "the next window starts empty")
    }

    // MARK: - What is logged

    func testAWindowWithoutAGapIsLoggedOnlyWhenVerbose() {
        var timing = TapIOTiming()
        timing.noteStart(stamped: 0, began: 10)
        XCTAssertNil(timing.takeReport(verbose: false))

        timing.noteStart(stamped: 0, began: 10)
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
        timing.noteStart(stamped: 0, began: 10)
        XCTAssertEqual(timing.total, TapIOTiming.Window())
    }

    /// A stamp can lie a moment ahead of the callback.
    func testAStampAheadOfTheCallbackIsNoDelay() {
        var timing = TapIOTiming()
        timing.noteStart(stamped: 20, began: 10)
        XCTAssertEqual(timing.total, TapIOTiming.Window())
    }

    func testTheSummaryNamesItsUnits() {
        var window = TapIOTiming.Window()
        window.noteGap(seconds: 0.725)
        window.noteDelay(0.0127)
        window.noteDuration(0.0004)
        XCTAssertEqual(
            window.summary, "gaps=1 filled=0.725s longestGap=0.725s longestCallback=0.4ms longestDelay=12.7ms",
        )
    }
}
