import ApplicationServices
import AudioTapLib
import AVFoundation
import Core
import Pipeline
import SwiftUI

/// What macOS grants the app right now, as the rows show it.
struct PermissionsStatus {
    var microphone: AVAuthorizationStatus = .notDetermined
    var screenRecording = false
    var accessibility = false

    @MainActor
    static func current() -> Self {
        Self(
            microphone: AVCaptureDevice.authorizationStatus(for: .audio),
            screenRecording: Permissions.checkScreenRecording(),
            accessibility: AXIsProcessTrusted(),
        )
    }
}

/// The Permissions section of Settings → General. The pane owns the status and
/// reads it again, as a row's `onAppear` would come only once it is scrolled to.
struct PermissionsSection: View {
    @Binding var status: PermissionsStatus
    /// Whether to show the Accessibility row. A build that cannot use the
    /// grant has nothing to offer there (`PermissionHealthCheck.accessibilityApplies`).
    var showsAccessibility: Bool = PermissionHealthCheck.accessibilityApplies
    var openPage: (SystemSettingsPane) -> Void = { pane in
        Task { await PermissionPageOpener.shared.lead(to: pane) }
    }

    var body: some View {
        Section(.permissions) {
            PermissionRow(
                label: SettingID.screenRecordingPermission.name,
                detail: screenRecordingDetail,
                granted: status.screenRecording,
                optional: true,
                help: "\(SystemSettingsPaths.screenRecording) → enable Meeting Transcriber",
                openPage: { openPage(.screenCapture) },
                identifier: SettingID.screenRecordingPermission.id,
            )
            .settingRow(.screenRecordingPermission)
            microphoneRow
            if showsAccessibility {
                accessibilityRow
            }

            Button("Refresh") {
                status = .current()
            }
            .font(.caption)
            .accessibilityIdentifier(A11yID.permissionsRefreshButton)
        }
    }

    /// Two states lead nowhere: a restricted microphone is one macOS keeps from
    /// the user too, and before macOS has asked, its page does not list the app.
    private var microphoneRow: some View {
        let page = "System Settings → Privacy & Security → Microphone → enable Meeting Transcriber"
        let (detail, help) = switch status.microphone {
        case .authorized: ("Granted", page)

        case .notDetermined:
            ("macOS asks when watching or a recording starts", "macOS asks for the microphone when watching or a recording starts.")

        case .restricted: ("Not allowed on this Mac, by its management or by Screen Time", "")

        default: ("Denied", page)
        }
        let isOnPage = ![.notDetermined, .restricted].contains(status.microphone)
        return PermissionRow(
            label: SettingID.microphonePermission.name,
            detail: detail,
            granted: status.microphone == .authorized,
            warning: status.microphone == .notDetermined,
            help: help,
            openPage: isOnPage ? { openPage(.microphone) } : nil,
            identifier: SettingID.microphonePermission.id,
        )
        .settingRow(.microphonePermission)
    }

    private var accessibilityRow: some View {
        PermissionRow(
            // A literal: the App Store build has the row's code but no such setting.
            label: "Accessibility",
            detail: status.accessibility ? "Optional, reads Teams participant names"
                : "Off, optional. \(PermissionProblem.lostWithoutAccessibility)",
            granted: status.accessibility,
            optional: true,
            help: "\(SystemSettingsPaths.accessibility) → enable Meeting Transcriber",
            openPage: { openPage(.accessibility) },
            identifier: A11yID.accessibilityPermissionRow,
        )
        #if !APPSTORE
        .settingRow(.accessibilityPermission)
        #endif
    }

    /// Meeting detection reads no window titles. The grant sharpens the meeting
    /// title and is one of the two grants the app-audio tap accepts, the other
    /// being Audio Recording, which has no row because it cannot be checked.
    private var screenRecordingDetail: String {
        status.screenRecording
            ? "Meeting titles, and app audio capture without Audio Recording"
            : "Off, optional. \(PermissionProblem.lostWithoutScreenRecording)"
    }
}
