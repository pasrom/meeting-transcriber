import Core
import Foundation
import Observation
import Pipeline
import UserNotifications

// MARK: - PermissionsController

/// Owns live TCC permission-health state and the debounced re-check.
///
/// Extracted from `AppState` as the first concern-specific controller (see the
/// AppState god-class split). `AppState` exposes it as a sub-controller and
/// composes its `health` into `currentBadge`.
///
/// The `probe` seam lets tests exercise the debounce + notification logic
/// without the real `PermissionHealthCheck.runLive()`, which opens the
/// microphone for up to eight seconds and was untestable while wired directly into AppState.
@Observable
@MainActor
final class PermissionsController {
    /// Latest health result from `check()` / `handle(_:)`, as macOS answered.
    /// Whether a recording may start is judged by it.
    private(set) var health: HealthCheckResult?

    /// `health` without the permissions the settings make no use of. Drives the
    /// menu-bar permission-problem overlay, the `currentBadge` `.error` state
    /// and the notification. Worked out on reading, so the badge follows a
    /// change in Settings without a new check.
    var reportedHealth: HealthCheckResult? {
        health?.limited(to: needs())
    }

    /// What the user has been told, or was told by a start. Apart from `health`,
    /// so that a permission a changed setting makes use of again counts as news.
    @ObservationIgnored private var knownHealth: HealthCheckResult?

    /// Timestamp of the last completed `check()` run. Used to debounce repeated
    /// calls triggered by `NSApplication.didBecomeActiveNotification`; once the
    /// microphone is verified healthy, those calls skip the mic probe anyway.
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
    private let probe: (_ probeHealthyMicrophone: Bool) async -> HealthCheckResult
    private let needs: () -> PermissionNeeds
    private let appAudioHeard: AppAudioHeardStore?
    private let probeScreenRecording: () -> PermissionStatus
    private let hasInputDevice: () -> Bool

    /// A second `check()` joins the check that is out rather than opening
    /// the same microphone a second time. The debounce below cannot do
    /// that: it only knows about checks that have finished, because
    /// `lastCheckAt` is written after the probe returns. That mattered most
    /// while the probe had no deadline (issue #778): a wedged probe never
    /// finished, so every app activation started another one that wedged the
    /// same way. The probe is bounded now, so a joiner waits at most that bound
    /// (`PermissionHealthCheck.probeTotalDeadline`).
    private let checkFlight = SingleFlight<HealthCheckResult>()

    init(
        notifier: any AppNotifying,
        probe: @escaping (_ probeHealthyMicrophone: Bool) async -> HealthCheckResult = { probeHealthyMicrophone in
            await PermissionHealthCheck.runLive(probeHealthyMicrophone: probeHealthyMicrophone)
        },
        needs: @escaping () -> PermissionNeeds = { .all },
        appAudioHeard: AppAudioHeardStore? = nil,
        probeScreenRecording: @escaping () -> PermissionStatus = { PermissionHealthCheck.checkScreenRecordingLive() },
        hasInputDevice: @escaping () -> Bool = { PermissionHealthCheck.inputDeviceExists() },
    ) {
        self.notifier = notifier
        self.probe = probe
        self.needs = needs
        self.appAudioHeard = appAudioHeard
        self.probeScreenRecording = probeScreenRecording
        self.hasInputDevice = hasInputDevice
    }

    /// Whether a recording has shown that apps are heard without Screen Recording.
    var appAudioWasHeard: Bool {
        appAudioHeard?.wasHeard == true
    }

    /// A recording carries audio of an app. Called with every tick that does,
    /// so it can wait for the first check; stored once. Only while Screen
    /// Recording is off: with it on, the tap may owe the audio to that grant.
    /// macOS is asked again first, because `health` dates from the last time the
    /// app came to the front and the user may have allowed it since. A yes goes
    /// into `health`, so the next tick does not ask again.
    func noteAppAudioHeard() {
        guard let health, health.screenRecording != .healthy,
              let appAudioHeard, !appAudioHeard.wasHeard else { return }
        guard probeScreenRecording() != .healthy else {
            self.health = health.withScreenRecording(.healthy)
            knownHealth = knownHealth?.withScreenRecording(.healthy)
            return
        }
        appAudioHeard.note()
        PermissionHealthCheck.debugLog("[PermissionHealthCheck] app audio heard without Screen Recording")
    }

    /// Store the latest health result and notify on a newly-appeared problem
    /// set. A repeated identical problem set is deduped (no re-notify); a
    /// recovery to healthy clears the dedup memory so the next problem notifies.
    /// Both sets leave out what the settings make no use of now, so taking a
    /// use away does not announce the rest a second time.
    func handle(_ result: HealthCheckResult) {
        let needs = needs()
        let previousProblems = knownHealth?.limited(to: needs).problems ?? []
        health = result
        let reported = result.limited(to: needs)
        knownHealth = reported
        let line = "[PermissionHealthCheck] screen=\(result.screenRecording) mic=\(result.microphone) " +
            "ax=\(result.accessibility) healthy=\(result.isHealthy) problems=\(result.problems)"
        PermissionHealthCheck.debugLog(line)

        let problems = reported.problems
        if !problems.isEmpty, problems != previousProblems {
            PermissionHealthCheck.debugLog("[PermissionHealthCheck] Sending notification: \(reported.notificationBody)")
            notifier.notify(
                title: reported.notificationTitle,
                body: reported.notificationBody,
            )
        }
    }

    /// Debounced check for `NSApplication.didBecomeActiveNotification`, so a permission
    /// toggled in System Settings shows up when the user returns to the app.
    /// Skips the live microphone probe while the microphone is verified `.healthy`
    /// and an input device exists, so opening Settings or Cmd-Tabbing does not force
    /// Bluetooth headsets into HFP.
    func checkOnActivation(minimumInterval: TimeInterval? = 3) async {
        await check(minimumInterval: minimumInterval, skipHealthyMicProbe: true)
    }

    /// Run the live permission health check.
    ///
    /// - Parameters:
    ///   - minimumInterval: if non-nil, skip the run when the last completed check
    ///     happened less than `minimumInterval` seconds ago.
    ///   - skipHealthyMicProbe: when true, `PermissionHealthCheck.checkMicrophoneLive` skips
    ///     opening the input while the last answered probe said `.healthy` and an
    ///     input device exists; TCC status, Screen Recording, Accessibility and notifications
    ///     are still checked.
    ///
    /// A call that joins a check already in flight gets that check's result, including
    /// its skipped probe.
    func check(minimumInterval: TimeInterval? = nil, skipHealthyMicProbe: Bool = false) async {
        if let minimumInterval, let last = lastCheckAt,
           Date().timeIntervalSince(last) < minimumInterval {
            return
        }
        _ = await runOrJoinCheck(probeHealthyMicrophone: !skipHealthyMicProbe)
    }

    /// The health a manual start is judged by: the stored result, or before
    /// there is one that of the launch check, which is joined if it is still
    /// out. A second check would open the microphone once more and hold the
    /// recording up for as long again, which costs its first words.
    ///
    /// Except when that result found no microphone and there is one now: it may
    /// have been connected without the app coming to the front since, as with a
    /// start from the menu or over the API. Asking for the device opens nothing,
    /// so a Mac still without one is not probed again, and neither is one whose
    /// settings leave the microphone out.
    func healthForStart() async -> HealthCheckResult {
        if let health, reportedHealth?.microphone != .noInputDevice || !hasInputDevice() { return health }
        return await runOrJoinCheck(probeHealthyMicrophone: true)
    }

    /// What macOS answered a start that asked for the microphone just now, which
    /// is newer than the last check. Returns whether it is a refusal that was
    /// not known yet. Posts nothing: the start that asked says what it means for
    /// it, and the next check finds the problem already known.
    ///
    /// A grant only takes back a denial: access allowed in System Settings
    /// counts at once, also for a start that does not activate the app. A
    /// microphone found broken stays broken, since the grant says nothing about
    /// that. Without a result yet there is nothing to correct; the check that
    /// brings one reads the answer itself.
    func noteMicrophoneAnswer(granted: Bool) -> Bool {
        guard let health else { return !granted }
        guard granted == (health.microphone == .denied) else { return false }
        self.health = health.withMicrophone(granted ? .healthy : .denied)
        knownHealth = knownHealth?.withMicrophone(granted ? .healthy : .denied)
        PermissionHealthCheck.debugLog("[PermissionHealthCheck] microphone \(granted ? "allowed" : "refused") at a start")
        return !granted
    }

    private func runOrJoinCheck(probeHealthyMicrophone: Bool) async -> HealthCheckResult {
        await checkFlight.run { [self] in await runCheck(probeHealthyMicrophone: probeHealthyMicrophone) }
    }

    private func runCheck(probeHealthyMicrophone: Bool) async -> HealthCheckResult {
        let result = await probe(probeHealthyMicrophone)
        // Cheap query, no HAL churn, so it rides along with the debounced TCC
        // probe rather than needing its own schedule.
        notificationVisibility = await notifier.notificationVisibility()
        lastCheckAt = Date()
        handle(result)
        return result
    }
}
