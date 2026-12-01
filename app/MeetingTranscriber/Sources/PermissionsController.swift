import Foundation
import Observation
import UserNotifications

// MARK: - PermissionsController

/// Owns live TCC permission-health state and the debounced re-check.
///
/// Extracted from `AppState` as the first concern-specific controller (see the
/// AppState god-class split). `AppState` exposes it as a sub-controller and
/// composes its `health` into `currentBadge`.
///
/// The `probe` seam lets tests exercise the debounce + notification logic
/// without the real ~500 ms `PermissionHealthCheck.runLive()` TCC probe, which
/// churns the audio HAL and was untestable while wired directly into AppState.
@Observable
@MainActor
final class PermissionsController {
    /// Latest health result from `check()` / `handle(_:)`. Drives the menu-bar
    /// permission-problem overlay and the `currentBadge` `.error` state.
    private(set) var health: HealthCheckResult?

    /// Timestamp of the last completed `check()` run. Used to debounce repeated
    /// calls triggered by `NSApplication.didBecomeActiveNotification` so the
    /// 500 ms mic probe doesn't churn the audio HAL on every Cmd-Tab.
    private(set) var lastCheckAt: Date?

    /// Latest notification visibility, refreshed by `check()`. Deliberately
    /// NOT folded into `HealthCheckResult`: it only matters when browser
    /// watching is on (see `BrowserConsentReadiness`), so treating it as a
    /// general problem would badge the menu bar for a permission most users
    /// never need, and `handle(_:)` reports problems BY posting a notification,
    /// which cannot work when the problem is that notifications do not arrive.
    /// The browser-meeting consent prompt depends on it, so Settings warns
    /// there instead.
    private(set) var notificationVisibility: NotificationVisibility?

    private let notifier: any AppNotifying
    private let probe: () async -> HealthCheckResult

    /// A second `check()` joins the check that is out rather than opening a
    /// second engine on the same microphone. The debounce below cannot do
    /// that: it only knows about checks that have finished, because
    /// `lastCheckAt` is written after the probe returns. That mattered most
    /// while the probe had no deadline (issue #778): a wedged probe never
    /// finished, so every app activation started another one that wedged the
    /// same way. The probe is bounded now, so a joiner waits at most that bound.
    private let checkFlight = SingleFlight<Void>()

    init(
        notifier: any AppNotifying,
        probe: @escaping () async -> HealthCheckResult = { await PermissionHealthCheck.runLive() },
    ) {
        self.notifier = notifier
        self.probe = probe
    }

    convenience init(notifier: any AppNotifying, settings: AppSettings) {
        self.init(notifier: notifier) { [settings] in
            await PermissionHealthCheck.runLive(probeMicrophone: !settings.micDevicePriorityEnabled)
        }
    }

    func recordingHealthCheck(settings: AppSettings) -> () async -> HealthCheckResult {
        { [self, settings] in
            if settings.micDevicePriorityEnabled {
                return await PermissionHealthCheck.runLive(probeMicrophone: false)
            }
            if let health { return health }
            return await PermissionHealthCheck.runLive()
        }
    }

    /// Store the latest health result and notify on a newly-appeared problem
    /// set. A repeated identical problem set is deduped (no re-notify); a
    /// recovery to healthy clears the dedup memory so the next problem notifies.
    func handle(_ result: HealthCheckResult) {
        let previousProblems = health?.problems ?? []
        health = result
        let line = "[PermissionHealthCheck] screen=\(result.screenRecording) mic=\(result.microphone) " +
            "ax=\(result.accessibility) healthy=\(result.isHealthy) problems=\(result.problems)"
        PermissionHealthCheck.debugLog(line)

        let problems = result.problems
        if !problems.isEmpty, problems != previousProblems {
            PermissionHealthCheck.debugLog("[PermissionHealthCheck] Sending notification: \(result.notificationBody)")
            notifier.notify(
                title: "Permission Problem",
                body: result.notificationBody,
            )
        }
    }

    /// Run the live permission health check.
    ///
    /// - Parameter minimumInterval: if non-nil, skip the run when the last completed check
    ///   happened less than `minimumInterval` seconds ago. The initial startup call passes
    ///   `nil` so it always runs; the `didBecomeActive` handler passes a small value to
    ///   avoid HAL churn on rapid re-activations.
    func check(minimumInterval: TimeInterval? = nil) async {
        if let minimumInterval, let last = lastCheckAt,
           Date().timeIntervalSince(last) < minimumInterval {
            return
        }
        await checkFlight.run { [self] in await runCheck() }
    }

    private func runCheck() async {
        let result = await probe()
        // Cheap query, no HAL churn, so it rides along with the debounced TCC
        // probe rather than needing its own schedule.
        notificationVisibility = await notifier.notificationVisibility()
        lastCheckAt = Date()
        handle(result)
    }
}
