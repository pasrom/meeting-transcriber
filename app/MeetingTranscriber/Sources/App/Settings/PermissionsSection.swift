import ApplicationServices
import AudioTapLib
import AVFoundation
import Core
import Pipeline
import SwiftUI

private enum PrivacyPane: String {
    case screenCapture = "Privacy_ScreenCapture"
    case microphone = "Privacy_Microphone"
    case accessibility = "Privacy_Accessibility"

    var url: String {
        "x-apple.systempreferences:com.apple.preference.security?\(rawValue)"
    }
}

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

    var body: some View {
        Section(.permissions) {
            PermissionRow(
                label: SettingID.screenRecordingPermission.name,
                detail: Self.screenRecordingDetail,
                granted: status.screenRecording,
                help: "\(SystemSettingsPaths.screenRecording) → enable Meeting Transcriber",
                settingsURL: PrivacyPane.screenCapture.url,
                identifier: SettingID.screenRecordingPermission.id,
            )
            .settingRow(.screenRecordingPermission)
            PermissionRow(
                label: SettingID.microphonePermission.name,
                detail: status.microphone == .authorized ? "Granted"
                    : status.microphone == .notDetermined ? "Will prompt on first recording"
                    : "Denied — click to open Settings",
                granted: status.microphone == .authorized,
                warning: status.microphone == .notDetermined,
                help: "System Settings → Privacy & Security → Microphone → enable Meeting Transcriber",
                settingsURL: PrivacyPane.microphone.url,
                identifier: SettingID.microphonePermission.id,
            )
            .settingRow(.microphonePermission)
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

    private var accessibilityRow: some View {
        PermissionRow(
            // A literal: the App Store build has the row's code but no such setting.
            label: "Accessibility",
            detail: "Optional — reads Teams participant names",
            granted: status.accessibility,
            optional: true,
            help: "System Settings → Privacy & Security → Accessibility → enable Meeting Transcriber",
            settingsURL: PrivacyPane.accessibility.url,
            identifier: A11yID.accessibilityPermissionRow,
        )
        #if !APPSTORE
        .settingRow(.accessibilityPermission)
        #endif
    }

    /// Meeting detection reads no window titles. The grant sharpens the meeting
    /// title and is one of the two grants the app-audio tap accepts, the other
    /// being Audio Recording, which has no row because it cannot be checked.
    private static let screenRecordingDetail = "Meeting titles, and app audio capture without Audio Recording"
}
