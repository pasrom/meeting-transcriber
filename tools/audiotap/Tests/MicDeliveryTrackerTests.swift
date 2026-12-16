@testable import AudioTapLib
import XCTest

/// The arithmetic behind the delivery watch (issue #1107): the rate buffers
/// arrive at, runs of exact zeros, and what the watchdog does with them.
/// The wiring into the handler is in `MicDeliveryWatchTests`.
final class MicDeliveryTrackerTests: XCTestCase {
    private typealias Tracker = MicDeliveryTracker

    // MARK: - Rate

    func testBuffersAtTheExpectedRateFindNothing() {
        var tracker = Tracker(expectedRate: 16000)
        feed(&tracker, from: 0, seconds: 5, rate: 16000, energy: true)
        XCTAssertEqual(tracker.takeFindings(), MicDeliveryFindings())
    }

    func testBuffersAtThreeTimesTheRateReportTheRateTheyArriveAt() {
        var tracker = Tracker(expectedRate: 16000)
        feed(&tracker, from: 0, seconds: 3, rate: 48000, energy: true)
        XCTAssertEqual(tracker.takeFindings().departedRate, 48000)
    }

    /// Taking the findings clears them.
    func testTakingTheFindingsClearsThem() {
        var tracker = Tracker(expectedRate: 16000)
        feed(&tracker, from: 0, seconds: 3, rate: 48000, energy: true)
        _ = tracker.takeFindings()
        XCTAssertEqual(tracker.takeFindings(), MicDeliveryFindings())
    }

    /// The field switch with the buffer sizes a real tap hands over.
    func testASwitchToThreeTimesTheRateIsReportedWithLargeBuffers() {
        for frames in [1600, 4800] {
            var tracker = Tracker(expectedRate: 16000)
            feed(&tracker, from: 0, seconds: 2, rate: 16000, energy: true, frames: frames)
            feed(&tracker, from: 2, seconds: 3, rate: 48000, energy: true, frames: frames)
            XCTAssertEqual(tracker.takeFindings().departedRate, 48000, "\(frames)-frame buffers")
        }
    }

    /// One lost buffer leaves one gap twice as long; the window holding it
    /// is not a measurement.
    func testASingleDroppedBufferIsNotARateChange() {
        for frames in [1600, 4800] {
            var tracker = Tracker(expectedRate: 48000)
            feed(&tracker, from: 0, seconds: 4, rate: 48000, energy: true, frames: frames, dropEvery: nil, dropAt: [10])
            XCTAssertNil(tracker.takeFindings().departedRate, "\(frames)-frame buffers")
        }
    }

    /// Losing every third buffer spaces the rest at one and two periods,
    /// regular enough for the window's average, which reads 32000. Half the
    /// buffers' own rates are 48000 and half 24000, none near 32000, so the
    /// candidate is refused.
    func testLosingEveryThirdBufferDoesNotReadAsThirtyTwoKilohertz() {
        for frames in [480, 1600, 4800] {
            var tracker = Tracker(expectedRate: 48000)
            feed(&tracker, from: 0, seconds: 6, rate: 48000, energy: true, frames: frames, dropEvery: 3)
            XCTAssertNil(tracker.takeFindings().departedRate, "\(frames)-frame buffers")
        }
    }

    /// Losing every second buffer is, in host time, exactly a device at half
    /// the rate: every buffer arrives two periods after the last. Nothing in
    /// the stamps tells them apart, so it is reported, and the rebuild it
    /// leads to is the right reaction to an engine losing half its audio too.
    func testLosingEverySecondBufferReadsAsHalfTheRate() {
        var tracker = Tracker(expectedRate: 48000)
        feed(&tracker, from: 0, seconds: 4, rate: 48000, energy: true, frames: 1600, dropEvery: 2)
        XCTAssertEqual(tracker.takeFindings().departedRate, 24000)
    }

    // MARK: - Evidence of a healthy engine

    /// Two regular windows at the expected rate are what clears the rebuild
    /// count, not a check that merely found nothing wrong.
    func testTwoRegularWindowsAtTheExpectedRateConfirmIt() {
        var tracker = Tracker(expectedRate: 16000)
        feed(&tracker, from: 0, seconds: 0.6, rate: 16000, energy: true)
        XCTAssertFalse(tracker.takeExpectedRateConfirmed().withSignal, "one window is not two")
        feed(&tracker, from: 0.6, seconds: 1.6, rate: 16000, energy: true)
        XCTAssertTrue(tracker.takeExpectedRateConfirmed().withSignal)
    }

    /// Each check asks about its own windows: what an engine delivered before
    /// the last check does not confirm it again after it departed.
    func testWindowsBeforeTheLastTakeDoNotConfirmAgain() {
        var tracker = Tracker(expectedRate: 16000)
        feed(&tracker, from: 0, seconds: 3, rate: 16000, energy: true)
        XCTAssertTrue(tracker.takeExpectedRateConfirmed().withSignal)
        feed(&tracker, from: 3, seconds: 3, rate: 48000, energy: true)
        XCTAssertFalse(tracker.takeExpectedRateConfirmed().withSignal, "earlier windows were counted at the last take")
    }

    /// Exact zeros at the right rate are what the field's dying headset
    /// delivered for 6 s, so they do not confirm with signal; they are still
    /// counted apart, for an engine that has outlived that run (a muted mic).
    func testZerosAtTheExpectedRateConfirmOnlyWithoutSignal() {
        var tracker = Tracker(expectedRate: 16000)
        feed(&tracker, from: 0, seconds: 6, rate: 16000, energy: false)
        let confirmation = tracker.takeExpectedRateConfirmed()
        XCTAssertFalse(confirmation.withSignal)
        XCTAssertTrue(confirmation.any)
    }

    /// Signal in a window that did not measure the expected rate is not
    /// credited to the next one: a regular window of zeros after an irregular
    /// one with signal does not count as carrying signal.
    func testSignalInAWindowThatDidNotMatchIsNotCreditedToTheNext() {
        var tracker = Tracker(expectedRate: 16000)
        feed(&tracker, from: 0, seconds: 0.6, rate: 16000, energy: true)
        feed(&tracker, from: 0.6, seconds: 1.0, rate: 16000, energy: true, burst: true)
        feed(&tracker, from: 1.6, seconds: 1.1, rate: 16000, energy: false)
        XCTAssertFalse(tracker.takeExpectedRateConfirmed().withSignal, "one window with signal, not two")
    }

    func testIrregularOrWrongRateBuffersNeverConfirmTheExpectedRate() {
        var irregular = Tracker(expectedRate: 16000)
        feed(&irregular, from: 0, seconds: 5, rate: 16000, energy: true, burst: true)
        XCTAssertFalse(irregular.takeExpectedRateConfirmed().withSignal)

        var wrong = Tracker(expectedRate: 16000)
        feed(&wrong, from: 0, seconds: 5, rate: 48000, energy: true)
        XCTAssertFalse(wrong.takeExpectedRateConfirmed().withSignal)
    }

    // MARK: - Zero runs

    func testARunShorterThanTheMinimumIsNotReported() {
        var tracker = Tracker(expectedRate: 16000)
        feed(&tracker, from: 0, seconds: 2, rate: 16000, energy: true)
        feed(&tracker, from: 2, seconds: Tracker.minZeroRunSeconds - 0.5, rate: 16000, energy: false)
        feed(&tracker, from: 2 + Tracker.minZeroRunSeconds - 0.5, seconds: 2, rate: 16000, energy: true)
        XCTAssertEqual(tracker.takeFindings(), MicDeliveryFindings())
    }

    /// Reported once when it reaches the minimum, however long it goes on,
    /// and once more when signal comes back, with the run's length.
    func testARunIsReportedOnceAndAgainWhenSignalReturns() throws {
        var tracker = Tracker(expectedRate: 16000)
        feed(&tracker, from: 0, seconds: 2, rate: 16000, energy: true)
        feed(&tracker, from: 2, seconds: 3, rate: 16000, energy: false)
        let during = tracker.takeFindings()
        XCTAssertEqual(try XCTUnwrap(during.zeroRunSeconds), Tracker.minZeroRunSeconds, accuracy: 0.05)
        XCTAssertNil(during.signalReturnedAfterSeconds)

        feed(&tracker, from: 5, seconds: 3, rate: 16000, energy: false)
        XCTAssertEqual(tracker.takeFindings(), MicDeliveryFindings(), "the same run is not reported twice")

        feed(&tracker, from: 8, seconds: 1, rate: 16000, energy: true)
        let after = tracker.takeFindings()
        XCTAssertNil(after.zeroRunSeconds)
        XCTAssertEqual(try XCTUnwrap(after.signalReturnedAfterSeconds), 6, accuracy: 0.05)
    }

    /// A run that begins and ends between two of the watchdog's checks is
    /// still there at the next one.
    func testARunThatEndedBeforeTheCheckIsStillReported() {
        var tracker = Tracker(expectedRate: 16000)
        feed(&tracker, from: 0, seconds: 3, rate: 16000, energy: false)
        feed(&tracker, from: 3, seconds: 1, rate: 16000, energy: true)
        let findings = tracker.takeFindings()
        XCTAssertNotNil(findings.zeroRunSeconds)
        XCTAssertNotNil(findings.signalReturnedAfterSeconds)
    }

    // MARK: - Policy

    private static let config = MicEngineConfiguration(deviceID: 42, sampleRate: 16000, channelCount: 1)

    func testARateDepartureRebuildsWithoutAskingTheEngine() {
        let findings = MicDeliveryFindings(departedRate: 48000)
        let verdict = MicDeliveryPolicy.decide(findings) {
            XCTFail("a rate departure needs no HAL read")
            return nil
        }
        XCTAssertEqual(verdict, .rebuildForRate(48000))
    }

    func testNothingFoundAsksNothing() {
        let verdict = MicDeliveryPolicy.decide(MicDeliveryFindings()) {
            XCTFail("no finding, no HAL read")
            return nil
        }
        XCTAssertEqual(verdict, .nothingFound)
    }

    func testZerosWithoutAReadingAreKept() {
        XCTAssertEqual(MicDeliveryPolicy.decide(MicDeliveryFindings(zeroRunSeconds: 2)) { nil }, .keep(pinned: false))
    }

    func testZerosOnAnEngineThatStandsAsItStartedAreKept() {
        let reading = MicConfigurationChangeReading(atStart: Self.config, now: Self.config, isRunning: true)
        XCTAssertEqual(MicDeliveryPolicy.decide(MicDeliveryFindings(zeroRunSeconds: 2)) { reading }, .keep(pinned: true))
    }

    func testSignalBackOnAnEngineThatMovedRebuilds() {
        var moved = Self.config
        moved.deviceID = 7
        let reading = MicConfigurationChangeReading(atStart: Self.config, now: moved, isRunning: true)
        let findings = MicDeliveryFindings(signalReturnedAfterSeconds: 6)
        XCTAssertEqual(MicDeliveryPolicy.decide(findings) { reading }, .rebuildForMovedEngine)
    }

    func testZerosOnAVanishedPinnedDeviceRebuild() {
        let reading = MicConfigurationChangeReading(
            atStart: Self.config, now: Self.config, isRunning: true, pinnedDevicePresent: false,
        )
        XCTAssertEqual(MicDeliveryPolicy.decide(MicDeliveryFindings(zeroRunSeconds: 2)) { reading }, .rebuildForMovedEngine)
    }

    // MARK: - The watch's plan

    private static let departed = MicDeliveryVerdict.rebuildForRate(48000)
    private static let nothing = MicRateConfirmation(withSignal: false, any: false, checksOnEngine: 1)
    private static let rate = MicDeliveryFindings(departedRate: 48000)
    private static let zeroRun = MicDeliveryFindings(zeroRunSeconds: 2)
    private static let noFindings = MicDeliveryFindings()

    /// Plan a rebuild for a departed rate, and confirm its launch when it is
    /// one, as the handler does once the arbiter launched the attempt.
    private static func rebuildLaunching(_ watch: inout MicDeliveryWatch, configured: Bool) -> MicDeliveryPlan {
        let plan = watch.plan(departed, findings: rate, confirmation: nothing, configured: configured)
        if plan == .rebuild || plan == .rebuildOnDefault { watch.noteRebuildLaunched() }
        return plan
    }

    private static func check(_ number: Int, signal: Bool = false, any: Bool = false) -> MicRateConfirmation {
        MicRateConfirmation(withSignal: signal, any: any || signal, checksOnEngine: number)
    }

    /// Three in a row: the third, with a microphone configured, on the
    /// default; the fourth refused and reported once, then kept quietly.
    func testARowEndsOnTheDefaultAndIsReportedOnce() {
        var watch = MicDeliveryWatch()
        let plans = (0 ..< 5).map { _ in
            Self.rebuildLaunching(&watch, configured: true)
        }
        XCTAssertEqual(plans, [.rebuild, .rebuild, .rebuildOnDefault, .reportUnrecovered, .keep(logLine: false)])
    }

    func testWithoutAConfiguredMicrophoneTheLastRebuildIsAnOrdinaryOne() {
        var watch = MicDeliveryWatch()
        let plans = (0 ..< 3).map { _ in
            Self.rebuildLaunching(&watch, configured: false)
        }
        XCTAssertEqual(plans, [.rebuild, .rebuild, .rebuild])
    }

    /// Rows that each end in evidence still meet the recording's budget, and
    /// its last rebuild runs on the default.
    func testTheRecordingBudgetHoldsAcrossRows() {
        var watch = MicDeliveryWatch()
        var plans: [MicDeliveryPlan] = []
        for _ in 0 ..< MicDeliveryPolicy.maxRebuildsPerRecording + 1 {
            plans.append(Self.rebuildLaunching(&watch, configured: true))
            _ = watch.plan(.nothingFound, findings: Self.noFindings, confirmation: Self.check(2, signal: true), configured: true)
        }
        XCTAssertEqual(plans.filter { $0 == .rebuild }.count, MicDeliveryPolicy.maxRebuildsPerRecording - 1)
        XCTAssertEqual(plans.suffix(2), [.rebuildOnDefault, .reportUnrecovered])
    }

    /// What ends a row: signal windows from the second check, windows of
    /// zeros only from `checksOutlivingZeroRun`, and never a first check.
    func testOnlyPositiveEvidenceEndsARow() {
        func rowAfter(_ confirmation: MicRateConfirmation) -> Int {
            var watch = MicDeliveryWatch()
            _ = Self.rebuildLaunching(&watch, configured: true)
            _ = watch.plan(.nothingFound, findings: Self.noFindings, confirmation: confirmation, configured: true)
            return watch.rebuildsInARow
        }
        XCTAssertEqual(rowAfter(Self.check(1, signal: true)), 1, "a first check")
        XCTAssertEqual(rowAfter(Self.check(2, signal: true)), 0)
        XCTAssertEqual(rowAfter(Self.check(2, any: true)), 1, "zeros before the field's run is outlived")
        XCTAssertEqual(rowAfter(Self.check(MicDeliveryPolicy.checksOutlivingZeroRun, any: true)), 0)
        XCTAssertEqual(rowAfter(Self.check(2)), 1, "a check that found nothing")
    }

    /// A rebuild is spent only once its restart launched: a plan whose
    /// launch the arbiter refused leaves the bounds where they were.
    func testARebuildThatNeverLaunchedSpendsNothing() {
        var watch = MicDeliveryWatch()
        for _ in 0 ..< 3 {
            _ = watch.plan(Self.departed, findings: Self.rate, confirmation: Self.nothing, configured: true)
        }
        XCTAssertEqual(
            watch.plan(Self.departed, findings: Self.rate, confirmation: Self.nothing, configured: true), .rebuild,
            "no budget was spent, so no fallback and no fault",
        )
        XCTAssertEqual(watch.rebuilds, 0)
        XCTAssertFalse(watch.unrecoveredReported)
    }

    /// The budget is in lines: a check that kept a run and its end logs one
    /// line for both, and the stop's not-logged count is checks denied a line,
    /// not findings that shared one.
    func testTheLineBudgetCountsLinesNotFindings() {
        var watch = MicDeliveryWatch()
        let both = MicDeliveryFindings(zeroRunSeconds: 2, signalReturnedAfterSeconds: 3)
        let plans = (0 ..< 15).map { _ in
            watch.plan(.keep(pinned: true), findings: both, confirmation: Self.nothing, configured: true)
        }
        XCTAssertEqual(plans.filter { $0 == .keep(logLine: true) }.count, 15, "15 lines, under the budget of 20")
        XCTAssertEqual(watch.kept, 30)
        XCTAssertEqual(watch.keptLinesLogged, 15)
        XCTAssertEqual(watch.keptChecksNotLogged, 0, "no check was denied its line")
    }

    func testKeptChecksLogUpToTheBudgetAndCountTheRest() {
        var watch = MicDeliveryWatch()
        let budget = MicDeliveryWatch.maxLoggedKeptLines
        let plans = (0 ... budget).map { _ in
            watch.plan(.keep(pinned: true), findings: Self.zeroRun, confirmation: Self.nothing, configured: true)
        }
        XCTAssertEqual(plans.last, .keep(logLine: false))
        XCTAssertEqual(plans.dropLast().filter { $0 == .keep(logLine: true) }.count, budget)
        XCTAssertEqual(watch.kept, budget + 1)
        XCTAssertEqual(watch.keptChecksNotLogged, 1)
    }

    // MARK: - Driving

    /// Buffers of `frames` frames at `rate` frames per second of host time.
    /// `dropEvery: n` loses every nth buffer (the 1st of each n is kept),
    /// `dropAt` loses those indices, and `burst` stamps every second buffer
    /// 0.8 periods late, so the gaps alternate 1.8 and 0.2 periods at the
    /// right average rate.
    private func feed(
        _ tracker: inout Tracker, from start: Double, seconds: Double, rate: Double, energy: Bool,
        frames size: Int = 480, dropEvery: Int? = nil, dropAt: Set<Int> = [], burst: Bool = false,
    ) {
        let period = Double(size) / rate
        var index = 0
        while Double(index) * period < seconds - 1e-9 {
            defer { index += 1 }
            if let dropEvery, index % dropEvery == dropEvery - 1 { continue }
            if dropAt.contains(index) { continue }
            let late = burst && index % 2 == 1 ? 0.8 * period : 0
            tracker.observe(frames: size, hostSeconds: start + Double(index) * period + late, hasEnergy: energy)
        }
    }
}
