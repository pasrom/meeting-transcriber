import AppKit
import ApplicationServices
import AudioTapLib
import AVFoundation
import Core
import os.log
import Pipeline
import SwiftUI

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "AdvancedSettingsView")

private enum PrivacyPane: String {
    case screenCapture = "Privacy_ScreenCapture"
    case microphone = "Privacy_Microphone"
    case accessibility = "Privacy_Accessibility"

    var url: String {
        "x-apple.systempreferences:com.apple.preference.security?\(rawValue)"
    }
}

struct AdvancedSettingsView: View {
    @Bindable var settings: AppSettings
    /// Whether to show the Accessibility row. A build that cannot use the
    /// grant has nothing to offer there (`PermissionHealthCheck.accessibilityApplies`).
    var showsAccessibility: Bool = PermissionHealthCheck.accessibilityApplies

    @State private var micPermission: AVAuthorizationStatus = .notDetermined
    @State private var screenRecordingOK = false
    @State private var accessibilityOK = false
    @State private var lastExportStatus: DiagnosticExportStatus?
    /// True while a `DiagnosticExporter.export` call is running off-main.
    /// Used to dim the button and surface a spinner so a 50-200 MB persistent
    /// log doesn't look like the app froze.
    @State private var isExportingDiagnostics = false

    var body: some View {
        // swiftlint:disable:next closure_body_length
        Form {
            Section(.permissions) {
                PermissionRow(
                    label: SettingID.screenRecordingPermission.name,
                    detail: Self.screenRecordingDetail,
                    granted: screenRecordingOK,
                    help: "\(SystemSettingsPaths.screenRecording) → enable Meeting Transcriber",
                    settingsURL: PrivacyPane.screenCapture.url,
                    identifier: SettingID.screenRecordingPermission.id,
                )
                PermissionRow(
                    label: SettingID.microphonePermission.name,
                    detail: micPermission == .authorized ? "Granted"
                        : micPermission == .notDetermined ? "Will prompt on first recording"
                        : "Denied — click to open Settings",
                    granted: micPermission == .authorized,
                    warning: micPermission == .notDetermined,
                    help: "System Settings → Privacy & Security → Microphone → enable Meeting Transcriber",
                    settingsURL: PrivacyPane.microphone.url,
                    identifier: SettingID.microphonePermission.id,
                )
                if showsAccessibility {
                    accessibilityRow
                }

                Button("Refresh") {
                    refreshPermissions()
                }
                .font(.caption)
                .accessibilityIdentifier(A11yID.permissionsRefreshButton)
            }

            // swiftlint:disable:next closure_body_length
            Section(.diagnostics) {
                SettingToggle(.verboseDiagnostics, isOn: $settings.verboseDiagnostics)
                Text(
                    "Logs detailed diagnostics across recording, transcription,"
                        + " diarization, and meeting notes generation. Used to debug"
                        + " issues. Off by default — toggle on, reproduce the"
                        + " problem, then click \"Export Diagnostics…\" below to"
                        + " attach a redacted log file to a bug report.",
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack {
                    SettingButton(.exportDiagnostics) { exportDiagnostics() }
                        .disabled(isExportingDiagnostics)
                    if isExportingDiagnostics {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                if let lastExportStatus {
                    DiagnosticExportStatusText(status: lastExportStatus)
                }

                #if !APPSTORE
                    SettingButton(.diagnosticLogsFolder) {
                        NSWorkspace.shared.activateFileViewerSelecting([PersistentDiagnosticLog.logDirectory])
                    }
                    Text(
                        "Persistent logs are kept for 30 days at"
                            + " ~/Library/Logs/MeetingTranscriber/. Useful when"
                            + " you need to attach logs from a session that"
                            + " happened earlier today (or yesterday).",
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    SettingToggle(.automationAPI, isOn: $settings.debugRPCEnabled)
                    Text(
                        "Exposes the local automation API + pipeline state on"
                            + " 127.0.0.1:9876 (POST /v1/transcribe, /v1/jobs, and"
                            + " /v1/watch to start/stop watching from a hotkey or"
                            + " Stream Deck; also `mt-cli`). Localhost-only,"
                            + " bearer-token auth. Off by default; enable for"
                            + " headless automation or shell-driven inspection.",
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                #endif
            }
        }
        .formStyle(.grouped)
        .onAppear { refreshPermissions() }
    }

    private var accessibilityRow: some View {
        PermissionRow(
            // A literal: the App Store build has the row's code but no such setting.
            label: "Accessibility",
            detail: "Optional — reads Teams participant names",
            granted: accessibilityOK,
            optional: true,
            help: "System Settings → Privacy & Security → Accessibility → enable Meeting Transcriber",
            settingsURL: PrivacyPane.accessibility.url,
            identifier: A11yID.accessibilityPermissionRow,
        )
    }

    /// Meeting detection reads no window titles. The grant sharpens the meeting
    /// title and is one of the two grants the app-audio tap accepts, the other
    /// being Audio Recording, which has no row because it cannot be checked.
    private static let screenRecordingDetail = "Meeting titles, and app audio capture without Audio Recording"

    private func refreshPermissions() {
        micPermission = AVCaptureDevice.authorizationStatus(for: .audio)
        screenRecordingOK = Permissions.checkScreenRecording()
        accessibilityOK = AXIsProcessTrusted()
    }

    private func exportDiagnostics() {
        guard !isExportingDiagnostics else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingTranscriber-diagnostics-\(stamp).log")
        let info = DiagnosticExporter.HeaderInfo(
            appVersion: Bundle.main.appVersion,
            commit: Bundle.main.gitCommitHash,
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            settings: [
                "verboseDiagnostics": "\(settings.verboseDiagnostics)",
                "diarize": "\(settings.diarize)",
                "vadEnabled": "\(settings.vadEnabled)",
                "transcriptionEngine": settings.transcriptionEngine.rawValue,
                "protocolProvider": settings.protocolProvider.rawValue,
                "recordOnly": "\(settings.recordOnly)",
            ],
        )

        isExportingDiagnostics = true
        // The persistent-log file source can be 50-200 MB and is decoded and
        // split into lines in one go, and the OSLogStore fallback's
        // `getEntries` is famously slow on the main actor. Detach
        // so the Settings UI stays responsive while the export runs.
        Task.detached(priority: .userInitiated) {
            let result = Result { try DiagnosticExporter.export(to: outURL, info: info) }
            await MainActor.run {
                isExportingDiagnostics = false
                lastExportStatus = DiagnosticExportStatus(fileName: outURL.lastPathComponent, outcome: result)
                switch result {
                case let .success(count):
                    NSWorkspace.shared.activateFileViewerSelecting([outURL])
                    let exportedFile = outURL.lastPathComponent
                    logger.info(
                        "diagnostics_exported entries=\(count, privacy: .public) file=\(exportedFile, privacy: .public)",
                    )

                case let .failure(error):
                    logger.error(
                        "diagnostics_export_failed error=\(error.localizedDescription, privacy: .public)",
                    )
                }
            }
        }
    }
}
