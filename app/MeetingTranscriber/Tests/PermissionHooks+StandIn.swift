@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline

extension PermissionHooks {
    /// Answers without asking macOS: `health` to every check, yes to the
    /// microphone, nothing to the two requests. The default of the shared test
    /// helpers; a test that wants the live ones passes `.production`.
    static func standIn(health: HealthCheckResult = .allHealthy) -> Self {
        Self(
            check: { _ in health },
            checkScreenRecording: { health.screenRecording },
            hasInputDevice: { health.microphone != .noInputDevice },
            ensureMicAccess: { true },
            requestScreenRecording: { false },
            requestAccessibility: { false },
        )
    }
}

extension PermissionsController {
    /// A controller whose checks answer `health`. It has none until the first.
    static func standIn(notifier: any AppNotifying, health: HealthCheckResult = .allHealthy) -> PermissionsController {
        let hooks = PermissionHooks.standIn(health: health)
        return PermissionsController(
            notifier: notifier, probe: hooks.check,
            probeScreenRecording: hooks.checkScreenRecording, hasInputDevice: hooks.hasInputDevice,
        )
    }
}
