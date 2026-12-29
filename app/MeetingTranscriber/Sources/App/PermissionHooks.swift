import Pipeline

/// The six questions about permissions that the health check and a start of
/// watching or recording ask macOS. In one place so that a test of the whole
/// `AppState` can stand in for these six. Asked for real, some open the
/// microphone or raise a system prompt. Captions without a recording, the test
/// recording and the Permissions section in Settings ask for themselves.
struct PermissionHooks {
    var check: (_ probeHealthyMicrophone: Bool) async -> HealthCheckResult = { probeHealthyMicrophone in
        await PermissionHealthCheck.runLive(probeHealthyMicrophone: probeHealthyMicrophone)
    }

    var checkScreenRecording: () -> PermissionStatus = { PermissionHealthCheck.checkScreenRecordingLive() }
    var hasInputDevice: () -> Bool = { PermissionHealthCheck.inputDeviceExists() }
    var ensureMicAccess: () async -> Bool = { await Permissions.ensureMicrophoneAccess() }
    var requestScreenRecording: () -> Void = { Permissions.ensureScreenRecordingAccess() }
    var requestAccessibility: () -> Void = {
        if PermissionHealthCheck.accessibilityApplies {
            Permissions.ensureAccessibilityAccess()
        }
    }

    static var production: Self {
        Self()
    }
}
