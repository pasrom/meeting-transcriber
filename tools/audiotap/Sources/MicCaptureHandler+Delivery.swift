@preconcurrency import AVFoundation
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "MicCapture")

/// The delivery watch (issue #1107): an engine that keeps delivering after its
/// device went away, with neither notification to say so. Judged at the
/// progress watchdog's check of an epoch that delivered, from what the
/// engine's `MicDeliveryMonitor` saw since the last one; no timer of its own,
/// and no HAL read but the one a zero run asks for, on the main queue. See
/// `MicDeliveryPolicy` for when it rebuilds and `MicDeliveryWatch` for the
/// bounds; this file only reads and acts.
extension MicCaptureHandler {
    /// Called once when the delivery watch stopped rebuilding an engine whose
    /// buffers still showed it delivering wrong (issue #1107): the
    /// microphone still records, possibly from another device or at the
    /// wrong rate. Main queue. Stored on `progress`, since an extension
    /// cannot hold it and the main file is at its length limit.
    public var onDeliveryUnrecovered: (() -> Void)? {
        get { progress.delivery.onUnrecovered }
        set { progress.delivery.onUnrecovered = newValue }
    }

    /// Main queue, from `checkProgress` once the next epoch is armed.
    func judgeDelivery() {
        guard let monitor = progress.delivery.monitor else { return }
        let (confirmation, findings) = monitor.take()
        let verdict = MicDeliveryPolicy.decide(findings) { session.configurationChangeReading() }
        let plan = progress.delivery.plan(
            verdict, findings: findings, confirmation: confirmation, configured: selectedDeviceUID != nil,
        )
        switch plan {
        case let .keep(logLine):
            guard logLine, case let .keep(pinned) = verdict else { return }
            let reason = pinned
                ? "the pinned engine still stands as it started, keeping it"
                : "on an unpinned engine; zeros alone do not rebuild it, keeping it"
            logger.info("Mic: \(Self.zeroRunDescription(findings), privacy: .public); \(reason, privacy: .public)")

        case .reportUnrecovered:
            let watch = progress.delivery
            let bound = watch.rebuildsInARow >= MicDeliveryPolicy.maxRebuildsInARow
                ? "\(MicDeliveryPolicy.maxRebuildsInARow) rebuilds in a row"
                : "\(MicDeliveryPolicy.maxRebuildsPerRecording) rebuilds in this recording"
            logger.error(
                "Mic: reached the limit of \(bound, privacy: .public) for what the engine's buffers deliver, and it still delivers it; keeping it",
            )
            recordEvent(.deliveryUnrecovered)
            watch.onUnrecovered?()

        case .rebuild, .rebuildOnDefault:
            if case let .rebuildForRate(rate) = verdict {
                logger.info(
                    "Mic: buffers arrive at \(rate, privacy: .public) Hz, the engine was started for \(monitor.expectedRate, privacy: .public) Hz; rebuilding it",
                )
            } else {
                logger.info(
                    "Mic: \(Self.zeroRunDescription(findings), privacy: .public), and the pinned engine no longer stands as it started; rebuilding it",
                )
            }
            let reason: CaptureRestartReason = if case .rebuildForRate = verdict {
                .deliveryRateChange
            } else {
                .deliveryMovedEngine
            }
            let launched = plan == .rebuildOnDefault
                ? rebuildOnSystemDefaultForNow()
                : handleDeviceChange(fromConfigurationChange: true, reason: reason)
            if launched { progress.delivery.noteRebuildLaunched() }
        }
    }

    /// The last rebuild before either bound: the configured microphone was
    /// rebuilt and still delivers wrong, so this once the engine is brought up
    /// on the system default input. `selectedDeviceUID` is left alone, so the
    /// next restart of any kind takes the configured device again, a retry of
    /// this one included, so a default that cannot come up costs no track.
    private func rebuildOnSystemDefaultForNow() -> Bool {
        guard case let .launchAttempt(generation) = arbiter.withLock({ $0.handle(.deviceChanged) }) else {
            return false
        }
        // The bound this is the last rebuild before: the row's, or else the
        // recording's, which may come first after rows that each ended.
        let watch = progress.delivery
        let rebuilt = watch.rebuildsInARow == MicDeliveryPolicy.maxRebuildsInARow - 1
            ? "\(watch.rebuildsInARow) times in a row"
            : "\(watch.rebuilds) times in this recording"
        logger.info(
            "Mic: the configured microphone was rebuilt \(rebuilt, privacy: .public) and still delivers wrong; trying the system default input for now, the next restart takes the configured one again",
        )
        recordEvent(.restart(.deliveryFallback))
        launchRestartAttempt(deviceUID: nil, generation: generation, asDeliveryFallback: true)
        return true
    }

    /// One line at the stop, whatever the watch did.
    func logDeliveryWatchSummary() {
        guard !progress.delivery.summaryLogged else { return }
        progress.delivery.summaryLogged = true
        let watch = progress.delivery
        logger.info(
            "Mic: delivery watch at stop: rebuilds=\(watch.rebuilds, privacy: .public) kept=\(watch.kept, privacy: .public) keptChecksNotLogged=\(watch.keptChecksNotLogged, privacy: .public) unrecovered=\(watch.unrecoveredReported, privacy: .public)",
        )
    }

    private static func zeroRunDescription(_ findings: MicDeliveryFindings) -> String {
        if let seconds = findings.signalReturnedAfterSeconds {
            return String(format: "signal is back after %.1f s of exact zeros", seconds)
        }
        return String(format: "%.1f s of exact zeros", findings.zeroRunSeconds ?? 0)
    }
}

extension MicDeliveryMonitor {
    /// From the tap block: the buffer's frames before conversion, stamped
    /// with its presentation time, or the callback's when that is not valid.
    func observe(buffer: AVAudioPCMBuffer, when: AVAudioTime, hasEnergy: Bool) {
        observe(
            frames: Int(buffer.frameLength),
            hostTicks: when.isHostTimeValid ? when.hostTime : mach_absolute_time(),
            hasEnergy: hasEnergy,
        )
    }
}
