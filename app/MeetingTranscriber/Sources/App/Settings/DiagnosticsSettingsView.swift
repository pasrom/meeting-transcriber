import AppKit
import Audio
import Core
import os.log
import Pipeline
import SpeechProcessing
import SwiftUI

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "DiagnosticsSettingsView")

/// Settings → Diagnostics: what helps to find out why a run was slow or wrong.
struct DiagnosticsSettingsView: View {
    @Bindable var settings: AppSettings
    var recognitionStatsLog: RecognitionStatsLog
    var stageTimingLog: StageTimingLog

    @State private var lastExportStatus: DiagnosticExportStatus?
    /// True while a `DiagnosticExporter.export` call is running off-main.
    /// Used to dim the button and surface a spinner so a 50-200 MB persistent
    /// log doesn't look like the app froze.
    @State private var isExportingDiagnostics = false

    var body: some View {
        Form {
            loggingSection

            RecognitionStatsView(settings: settings, log: recognitionStatsLog)

            ProcessingStatsView(settings: settings, log: stageTimingLog)

            Section(.tools) {
                LabeledContent("ffmpeg") {
                    Label(
                        FFmpegHelper.isAvailable ? "Available" : "Not installed",
                        systemImage: FFmpegHelper.isAvailable ? "checkmark.circle.fill" : "xmark.circle.fill",
                    )
                    .foregroundStyle(FFmpegHelper.isAvailable ? .green : .secondary)
                    .font(.caption)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var loggingSection: some View {
        // swiftlint:disable:next closure_body_length
        Section(.logging) {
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
            #endif
        }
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
