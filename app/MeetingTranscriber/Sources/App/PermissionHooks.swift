import Pipeline

/// The six questions about permissions that the health check and a start of
/// watching or recording ask macOS. In one place so that a test of the whole
/// `AppState` can stand in for these six. Asked for real, some open the
/// microphone or raise a system prompt. The links in Settings → General ask
/// through two of them (`PermissionPageOpener`). Captions without a recording
/// and the test recording ask for themselves.
struct PermissionHooks {
    var check: (_ probeHealthyMicrophone: Bool) async -> HealthCheckResult = { probeHealthyMicrophone in
        await PermissionHealthCheck.runLive(probeHealthyMicrophone: probeHealthyMicrophone)
    }

    var checkScreenRecording: () -> PermissionStatus = { PermissionHealthCheck.checkScreenRecordingLive() }
    var hasInputDevice: () -> Bool = { PermissionHealthCheck.inputDeviceExists() }
    var ensureMicAccess: () async -> Bool = { await Permissions.ensureMicrophoneAccess() }
    /// This and the next return whether macOS was asked, which is all that is
    /// known: not whether it showed a dialog, nor what the user answered.
    var requestScreenRecording: () -> Bool = { Permissions.ensureScreenRecordingAccess() }
    var requestAccessibility: () -> Bool = {
        PermissionHealthCheck.accessibilityApplies && Permissions.ensureAccessibilityAccess()
    }

    static var production: Self {
        Self()
    }
}
