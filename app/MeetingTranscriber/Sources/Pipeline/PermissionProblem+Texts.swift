// What the user is told about a permission: the notification and the refusal of a
// recording that needs it.

import Audio
import AudioTapLib
import Core

package extension PermissionProblem {
    // Shared with the permission rows in Settings. "While it is off": what was
    // heard with Screen Recording on proves nothing (`AppAudioHeardStore`).
    static let lostWithoutScreenRecording =
        "Detected calls get no meeting title, the other side is recorded only if "
            + "Audio Recording is allowed, and Record App... does not work without a microphone "
            + "until a recording made while Screen Recording is off has heard an app."
    static let lostWithoutAccessibility = "Only the participant names in Teams need it."
}

extension PermissionProblem {
    /// What the permission notification says. A missing optional permission is
    /// named with what goes without it, since the user may well want it that way.
    var description: String {
        switch self {
        case .screenRecordingDenied:
            "Screen Recording is off. \(Self.lostWithoutScreenRecording)"

        case .accessibilityDenied:
            "Accessibility is off. \(Self.lostWithoutAccessibility)"

        case .microphoneDenied:
            "Microphone permission denied. Allow access in System Settings → Privacy & Security → Microphone."

        case .microphoneMissing:
            "No microphone is connected. Connect one, or turn on "
                + "\"\(SettingID.noMicrophone.name)\" in Settings → \(SettingID.noMicrophone.tab.label)."

        case .screenRecordingBroken, .microphoneBroken, .accessibilityBroken:
            "\(permissionName) looks enabled but isn't working: toggle it off and on in System Settings"
        }
    }

    /// Why a recording of `source`, which needs the permission, was not started.
    func refusal(of source: RecordingSource) -> String {
        switch self {
        case .screenRecordingDenied:
            "Screen Recording is off, and recording an app without a microphone needs it. "
                + "Allow it in \(SystemSettingsPaths.screenRecording), or record an app with the microphone once: "
                + "if the app is heard, it works without Screen Recording from then on."

        // "No microphone" would refuse this recording too.
        case .microphoneMissing where source == .micOnly:
            "No microphone is connected. Connect one to record it."

        default:
            description
        }
    }

    /// A permission the user can do without: Accessibility gives names only, and
    /// Audio Recording, which the app cannot check, captures the app's audio
    /// without Screen Recording. One that looks granted and does not work is not
    /// counted here.
    var isOptionalAndOff: Bool {
        self == .screenRecordingDenied || self == .accessibilityDenied
    }
}

package extension HealthCheckResult {
    var notificationTitle: String {
        let faults = problems.filter { !$0.isOptionalAndOff }
        if faults == [.microphoneMissing] { return "No Microphone Connected" }
        guard faults.isEmpty else { return "Permission Problem" }
        return problems.count == 1 ? "Optional Permission Off" : "Optional Permissions Off"
    }
}
