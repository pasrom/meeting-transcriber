import Foundation
import os

/// What one microphone engine's buffers said about the device behind them
/// since the progress watchdog last asked (issue #1107).
struct MicDeliveryFindings: Equatable, Sendable {
    /// A rate the buffers were confirmed arriving at, in frames per second of
    /// host time, that is not the rate the engine was started for.
    var departedRate: Int?
    /// A run of exact zeros reached `MicDeliveryTracker.minZeroRunSeconds`:
    /// its length when it did. Reported once per run.
    var zeroRunSeconds: Double?
    /// Signal came back after such a run: the run's length.
    var signalReturnedAfterSeconds: Double?
}

/// Whether one check's own buffers held two regular windows at the expected
/// rate (windows that carried signal, or any, zeros included), and which
/// check of this engine it is, counted from 1.
struct MicRateConfirmation: Equatable {
    var withSignal: Bool
    var any: Bool
    var checksOnEngine: Int
}

/// Follows one engine's buffers: the rate they arrive at and runs of exact
/// zeros. Pure arithmetic on what the tap block already has, so it is safe on
/// the render thread: no HAL call, and no allocation after it is built
/// (issue #588).
///
/// Measured in host time, from the buffers' own presentation stamps, so a
/// run that begins and ends between two of the watchdog's checks is still
/// seen, and its length does not depend on when the check happens to fall.
struct MicDeliveryTracker {
    /// How long a run of exact zeros must last before the engine is asked how
    /// it stands. Not a length no healthy microphone reaches: a hardware mute
    /// does, and so can a pause in speech behind a device that gates its
    /// noise to digital zeros. That is affordable because a run only asks for
    /// a reading and never rebuilds on its own. It is short enough to catch
    /// the field's run of 5.7 to 6.2 s (issue #1107) with room to spare, and
    /// long enough that the short runs of zeros a gate makes between words
    /// do not each cost a HAL read.
    static let minZeroRunSeconds: Double = 2
    /// How far one buffer's own rate may stray from a candidate and still
    /// count for it. Looser than `SampleRateQuery.rateTolerance`, which judges
    /// a half-second average: one gap carries the stamps' jitter alone. Tight
    /// enough to keep 24, 32 and 48 kHz apart.
    static let bufferRateTolerance = 0.05
    /// Per-buffer rates kept for that check: one second of 160-frame buffers
    /// at 48 kHz, more than two windows of any tap seen.
    static let bufferRateCapacity = 300

    /// The rate the engine was started for, in Hz.
    let expectedRate: Int
    private var rate = DeliveredRateTracker()
    /// Windows since the last `takeExpectedRateConfirmed` that measured the
    /// expected rate, and those of them that carried signal. A window of
    /// exact zeros at the right rate is what the field's dying headset
    /// delivered for 6 s, so on its own it is evidence only once an engine
    /// has outlived that run (a muted microphone).
    private var windowsAtExpectedRate = 0
    private var signalWindowsAtExpectedRate = 0
    /// Checks taken on this engine so far.
    private var checks = 0
    /// Whether a buffer with signal arrived in the window now open.
    private var signalInWindow = false
    /// The last buffer's stamp and frame count, for the next one to measure
    /// its gap against.
    private var previousStamp: Double?
    private var previousFrames = 0
    /// A ring of per-buffer rates (frames over the gap to the next stamp),
    /// with the stamp each was measured at. Allocated once, here.
    private var bufferRates = [Double](repeating: 0, count: bufferRateCapacity)
    private var bufferStamps = [Double](repeating: -.infinity, count: bufferRateCapacity)
    private var ringNext = 0
    /// Host time the current run of zeros began at, nil while there is signal.
    private var zeroRunStart: Double?
    /// Host time the last zero buffer of the current run ended at.
    private var zeroRunEnd: Double = 0
    private var zeroRunReported = false
    private var pending = MicDeliveryFindings()

    init(expectedRate: Int) {
        self.expectedRate = expectedRate
    }

    /// Whether at least two regular windows measured the rate the engine was
    /// started for since the last call, counting those that carried signal
    /// and all of them apart: positive evidence, from this check's own
    /// buffers, that it delivers as it should. Counted per call because an
    /// engine that delivered well before the last check and has departed
    /// since is not evidence of anything now.
    mutating func takeExpectedRateConfirmed() -> MicRateConfirmation {
        checks += 1
        defer {
            windowsAtExpectedRate = 0
            signalWindowsAtExpectedRate = 0
        }
        return MicRateConfirmation(
            withSignal: signalWindowsAtExpectedRate >= 2, any: windowsAtExpectedRate >= 2, checksOnEngine: checks,
        )
    }

    /// Feed one buffer: its frame count before conversion, the host time of
    /// its first frame, and whether any of its samples was not zero.
    mutating func observe(frames: Int, hostSeconds: Double, hasEnergy: Bool) {
        guard frames > 0, hostSeconds.isFinite else { return }
        noteBufferRate(frames: frames, at: hostSeconds)
        // Always measured against the rate the engine started for, never
        // against one measured since: the engine's converter (or the lack of
        // one) was built for that rate and is not rebuilt in place. The buffer
        // that closes a window belongs to the next one, so its signal is noted
        // after the count, and every window that ends clears it, matched or
        // not, so signal is never credited to a later window.
        switch rate.observeWindow(frames: frames, hostSeconds: hostSeconds, current: expectedRate) {
        case .measuring:
            break

        case let .windowClosed(matchedCurrent):
            if matchedCurrent {
                windowsAtExpectedRate += 1
                if signalInWindow { signalWindowsAtExpectedRate += 1 }
            }
            signalInWindow = false

        case let .confirmed(measured):
            if mostBuffersArrive(at: measured, since: hostSeconds - 2 * DeliveredRateTracker.windowSeconds) {
                pending.departedRate = measured
            }
            signalInWindow = false
        }
        if hasEnergy { signalInWindow = true }
        noteZeroRun(end: hostSeconds + Double(frames) / Double(max(expectedRate, 1)), at: hostSeconds, hasEnergy: hasEnergy)
    }

    /// What was found since the last call, which clears it.
    mutating func takeFindings() -> MicDeliveryFindings {
        defer { pending = MicDeliveryFindings() }
        return pending
    }

    private mutating func noteZeroRun(end: Double, at hostSeconds: Double, hasEnergy: Bool) {
        if hasEnergy {
            if let start = zeroRunStart, zeroRunEnd - start >= Self.minZeroRunSeconds {
                pending.signalReturnedAfterSeconds = zeroRunEnd - start
            }
            zeroRunStart = nil
            zeroRunReported = false
            return
        }
        let start = zeroRunStart ?? hostSeconds
        zeroRunStart = start
        zeroRunEnd = end
        if !zeroRunReported, end - start >= Self.minZeroRunSeconds {
            zeroRunReported = true
            pending.zeroRunSeconds = end - start
        }
    }

    private mutating func noteBufferRate(frames: Int, at stamp: Double) {
        defer {
            previousStamp = stamp
            previousFrames = frames
        }
        guard let previousStamp, stamp > previousStamp else { return }
        bufferRates[ringNext] = Double(previousFrames) / (stamp - previousStamp)
        bufferStamps[ringNext] = previousStamp
        ringNext = (ringNext + 1) % Self.bufferRateCapacity
    }

    /// Whether more than half the buffers since `start` arrived, each on its
    /// own, at `candidate`, which makes their median `candidate` too.
    ///
    /// The window average the candidate comes from cannot tell a slower
    /// device from a regular loss: losing every third buffer spaces the rest
    /// at one and two periods, regular enough to pass, and averages 48 kHz
    /// down to 32 kHz. Its buffers' own rates are 48 and 24 kHz, none near the
    /// average, so the candidate is refused. Losing every second buffer is in
    /// host time exactly a device at half the rate and is not caught here.
    private func mostBuffersArrive(at candidate: Int, since start: Double) -> Bool {
        let target = Double(candidate)
        var considered = 0
        var matching = 0
        // Newest first, back to the first entry older than `start`.
        var index = ringNext
        for _ in 0 ..< Self.bufferRateCapacity {
            index = (index + Self.bufferRateCapacity - 1) % Self.bufferRateCapacity
            guard bufferStamps[index] >= start else { break }
            considered += 1
            if abs(bufferRates[index] - target) <= target * Self.bufferRateTolerance { matching += 1 }
        }
        return matching * 2 > considered
    }
}

/// One engine's `MicDeliveryTracker`, fed from its tap block on the render
/// thread and read by the progress watchdog on the main queue. Built with the
/// engine's session and dropped with it, so a rebuilt engine starts clean.
/// The lock holds for a few arithmetic steps per buffer, and a scan of a
/// few hundred numbers when a window proposes a rate, the bargain
/// `LevelPublisher` already makes on the same thread.
final class MicDeliveryMonitor: Sendable {
    /// The rate the engine was started for, in Hz.
    let expectedRate: Int
    private let tracker: OSAllocatedUnfairLock<MicDeliveryTracker>

    init(expectedRate: Double) {
        self.expectedRate = Int(expectedRate.rounded())
        tracker = OSAllocatedUnfairLock(initialState: MicDeliveryTracker(expectedRate: self.expectedRate))
    }

    /// From the tap block, for every buffer that reaches the capture.
    func observe(frames: Int, hostTicks: UInt64, hasEnergy: Bool) {
        let hostSeconds = machTicksToSeconds(hostTicks)
        tracker.withLock { $0.observe(frames: frames, hostSeconds: hostSeconds, hasEnergy: hasEnergy) }
    }

    /// From the main queue, at each check: what the check's own buffers
    /// confirm, and what they found.
    func take() -> (MicRateConfirmation, MicDeliveryFindings) {
        tracker.withLock { ($0.takeExpectedRateConfirmed(), $0.takeFindings()) }
    }
}

/// What the progress watchdog does with an engine's findings (issue #1107).
enum MicDeliveryVerdict: Equatable, Sendable {
    /// Nothing was found.
    case nothingFound
    /// Buffers arrive at a rate the engine was not started for: rebuild.
    case rebuildForRate(Int)
    /// A run of zeros, or signal back after one, and the reading shows the
    /// pinned engine no longer stands as it started: rebuild.
    case rebuildForMovedEngine
    /// A run of zeros, or signal back after one, and nothing to rebuild for.
    /// Pinned: the engine still stands as it started, a mute, a gate, or a
    /// quiet room. Unpinned: there is no reading, and zeros alone never
    /// rebuild (a hardware mute delivers them too), while the configuration
    /// policy restarts on a missing reading.
    case keep(pinned: Bool)
}

/// When an engine that keeps delivering has to be rebuilt anyway (issue
/// #1107). The progress watchdog asks only whether buffers arrive, and the
/// two notifications a device change raises did not come in the field: a
/// pinned headset that was power-cycled delivered about 6 s of exact zeros
/// and then the engine carried on from another input device at 48 kHz,
/// written unconverted into the 16 kHz file.
///
/// Two signals, each enough on its own:
///
/// - The rate the buffers arrive at departs from the rate the engine was
///   started for. Its converter, or the lack of one, was built for that rate,
///   so every such buffer lengthens or shortens the track.
/// - A run of exact zeros, and signal coming back after one. Those alone
///   never rebuild: a hardware mute also delivers zeros. They take the same
///   reading a configuration change takes, and rebuild only if it shows the
///   pinned engine no longer standing as it started. That catches a fallback
///   device at the same rate, which the rate cannot.
///
/// Whether that reading shows the change in the field's state has not been
/// measured; the rate is the half that does not depend on it.
enum MicDeliveryPolicy {
    /// Rebuilds for the delivery in a row, after which the engine is kept and
    /// the user told: every bring-up is one more chance at the wedge of issue
    /// #588, and an engine that comes up wrong every time will not be put
    /// right by another. Only positive evidence ends a row: a check that does
    /// not rebuild, on an engine that has already lived through one check,
    /// whose own buffers held two regular windows at the expected rate that
    /// carried signal, or, once the engine outlived the field's zero run
    /// (`checksOutlivingZeroRun`), any two
    /// (`MicDeliveryTracker.takeExpectedRateConfirmed`). A check that merely
    /// found nothing may have come before a slow engine delivered, or while it
    /// delivered too irregularly to measure. With a microphone configured, the
    /// last rebuild before either bound runs on the system default input.
    static let maxRebuildsInARow = 3
    /// The check from which an engine's zeros at the expected rate confirm
    /// it too: the field's dying headset delivered 5.7 to 6.2 s of them after
    /// a rebuild, and the fourth check comes about 12 s after adoption. Below
    /// it, a muted microphone could never end a row, and spaced wrong-rate
    /// events while muted would end in a false fallback and fault.
    static let checksOutlivingZeroRun = 4
    /// Rebuilds for the delivery in one recording, however many clean checks
    /// came between them: the app tap's watchdog's bound, for the same reason.
    static let maxRebuildsPerRecording = SilentTrackWatchdogLimits.rebuildsPerRecording

    /// `reading` is asked only when a zero run or its end needs it: it is a
    /// HAL read, on the main queue.
    static func decide(
        _ findings: MicDeliveryFindings,
        reading: () -> MicConfigurationChangeReading?,
    ) -> MicDeliveryVerdict {
        if let rate = findings.departedRate { return .rebuildForRate(rate) }
        guard findings.zeroRunSeconds != nil || findings.signalReturnedAfterSeconds != nil else {
            return .nothingFound
        }
        guard let reading = reading() else { return .keep(pinned: false) }
        return MicConfigurationChangePolicy.decide(reading) == .restart ? .rebuildForMovedEngine : .keep(pinned: true)
    }
}

/// What the watch does at one check, decided by `MicDeliveryWatch.plan`.
enum MicDeliveryPlan: Equatable {
    /// Rebuild on the usual target.
    case rebuild
    /// The last rebuild before a bound, with a microphone configured: on the
    /// system default input this once.
    case rebuildOnDefault
    /// Keep the engine; `logLine` says whether a kept zero run or its end
    /// still has a line left in the recording's budget.
    case keep(logLine: Bool)
    /// A bound stops the rebuild, for the first time in this recording: tell
    /// the user.
    case reportUnrecovered
}

/// The delivery watch's state for one recording, on `progress`. Pure: the
/// handler's `judgeDelivery` reads the engine, asks `plan`, and does the I/O.
struct MicDeliveryWatch {
    /// Lines a kept zero run or its end may log per recording; the rest are
    /// counted. The app tap's watchdog bounds its skip lines the same way.
    static let maxLoggedKeptLines = SilentTrackWatchdogPolicy.maxLoggedSkips

    /// The engine in use's monitor, set at its adoption and dropped with it.
    var monitor: MicDeliveryMonitor?
    /// Rebuilds since an engine last showed it delivers at its expected rate.
    var rebuildsInARow = 0
    /// Rebuilds in this recording.
    var rebuilds = 0
    /// Zero runs and returns of signal judged and kept.
    var kept = 0
    /// Lines logged for them; one line may cover a run and its end.
    var keptLinesLogged = 0
    /// A bound stopped a rebuild and the user was told.
    var unrecoveredReported = false
    /// The stop line was written; `deinit` stops a second time.
    var summaryLogged = false
    /// See `MicCaptureHandler.onDeliveryUnrecovered`.
    var onUnrecovered: (() -> Void)?

    /// Checks that kept an engine and were denied their line by the budget,
    /// for the stop line.
    var keptChecksNotLogged = 0

    /// A rebuild the plan asked for launched its restart: only now is it
    /// spent. The restart path can decline one (the arbiter, a stall), and a
    /// declined rebuild counted would move the fallback and the fault ahead
    /// of the rebuilds that happened.
    mutating func noteRebuildLaunched() {
        rebuildsInARow += 1
        rebuilds += 1
    }

    /// Rebuilds left before a bound: the row's or the recording's, whichever
    /// is nearer. None left refuses; the last one runs on the default.
    var rebuildsLeft: Int {
        min(MicDeliveryPolicy.maxRebuildsInARow - rebuildsInARow, MicDeliveryPolicy.maxRebuildsPerRecording - rebuilds)
    }

    /// Decide one check and record what it kept and whether it ends a row;
    /// a rebuild is recorded by `noteRebuildLaunched`. `configured` says a microphone is
    /// configured, so a fallback to the default means something.
    mutating func plan(
        _ verdict: MicDeliveryVerdict, findings: MicDeliveryFindings, confirmation: MicRateConfirmation,
        configured: Bool,
    ) -> MicDeliveryPlan {
        switch verdict {
        case .nothingFound, .keep:
            let evidence = confirmation.withSignal
                || (confirmation.any && confirmation.checksOnEngine >= MicDeliveryPolicy.checksOutlivingZeroRun)
            if evidence, confirmation.checksOnEngine >= 2 { rebuildsInARow = 0 }
            guard verdict != .nothingFound else { return .keep(logLine: false) }
            kept += (findings.zeroRunSeconds != nil ? 1 : 0) + (findings.signalReturnedAfterSeconds != nil ? 1 : 0)
            guard keptLinesLogged < Self.maxLoggedKeptLines else {
                keptChecksNotLogged += 1
                return .keep(logLine: false)
            }
            keptLinesLogged += 1
            return .keep(logLine: true)

        case .rebuildForRate, .rebuildForMovedEngine:
            let left = rebuildsLeft
            guard left > 0 else {
                guard !unrecoveredReported else { return .keep(logLine: false) }
                unrecoveredReported = true
                return .reportUnrecovered
            }
            // Spent in `noteRebuildLaunched`, once the restart launched.
            return left == 1 && configured ? .rebuildOnDefault : .rebuild
        }
    }
}
