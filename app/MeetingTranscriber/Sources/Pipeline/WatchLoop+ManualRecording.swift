import Audio
import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WatchLoop")

/// The poll loop that decides when a manually started recording ends, split out
/// of `WatchLoop.swift` to keep that file under the line cap.
///
/// Only the monitor moved. The start and stop paths mutate `activeRecorder`,
/// `manualRecordingTask` and `watchTask`, all of which are private to the class
/// on purpose, and moving them here would mean widening those to internal for a
/// line count. The monitor reads nothing but injected dependencies.
package extension WatchLoop {
    var isManualRecording: Bool {
        manualRecordingInfo != nil
    }

    internal func monitorManualRecording(pid: pid_t?) async {
        let startTime = nowProvider()
        let limit = ManualRecordingLimit(maxDuration) { [nowProvider] in nowProvider().timeIntervalSince(startTime) }
        manualRecordingLimit = limit
        defer {
            limit.withdrawOffer()
            if manualRecordingLimit === limit { manualRecordingLimit = nil }
        }
        while !Task.isCancelled {
            // No PID means a microphone-only recording, which has no process
            // that could exit; the duration cap below is its only stop signal.
            let target: ManualRecordingTarget = pid.map { pidAliveCheck($0) ? .alive : .exited } ?? .untargeted
            let elapsed = nowProvider().timeIntervalSince(startTime)
            let decision = ManualRecordingMonitorPolicy.step(
                target: target, elapsed: elapsed, maxDuration: limit.allowed,
            )
            switch decision {
            case .continuePolling:
                if ManualRecordingMonitorPolicy.isNearLimit(elapsed: elapsed, maxDuration: limit.allowed) {
                    limit.offerToContinue(endingAt: startTime.addingTimeInterval(limit.allowed), notifier: notifier)
                }

            case .stopPidExited:
                logger.info("Monitored app (PID \(pid ?? 0)) exited — stopping manual recording")
                limit.withdrawOffer()
                await stopManualRecording()
                return

            case .stopMaxDurationExceeded:
                await limit.closeOffer()
                guard !Task.isCancelled else { return }
                if elapsed < limit.allowed { continue }
                logger.notice("Max recording duration reached, stopping manual recording")
                // Before the stop, whose mix can take a minute: what is said
                // meanwhile is lost already. Breaks through Focus for the same reason.
                notifier.notify(
                    title: ManualRecordingLimit.reachedTitle, body: limit.reachedBody, urgency: .timeSensitive,
                )
                await stopManualRecording()
                return
            }
            try? await sleepProvider(pollInterval)
        }
    }

    /// Only "no such process" means it has exited. The sandbox of the App Store
    /// build lets no signal through to another app and answers EPERM, also for
    /// signal 0, so a process that may not be signalled is there.
    nonisolated static func isRunning(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno != ESRCH
    }
}
