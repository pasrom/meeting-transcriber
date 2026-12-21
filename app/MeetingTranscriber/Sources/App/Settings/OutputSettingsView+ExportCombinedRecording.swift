import AppKit
import Audio
import Core
import SwiftUI
import UniformTypeIdentifiers

/// The "Export Combined Recording" row of Recording Storage.
extension OutputSettingsView {
    @ViewBuilder
    var exportCombinedRecordingRow: some View { // swiftlint:disable:this attributes
        if let export = combinedRecordingExport {
            HStack {
                Button("Export Combined Recording...") {
                    export.run(panels: combinedRecordingExportPanels, outputFolder: settings.effectiveOutputDir)
                }
                .accessibilityIdentifier(A11yID.exportCombinedRecordingButton)
                .disabled(export.isExporting)

                switch export.state {
                case let .exporting(name):
                    ProgressView()
                        .controlSize(.small)
                    Text("Exporting \(name)...")
                        .foregroundStyle(.secondary)
                    Button("Cancel") { export.cancel() }
                        .accessibilityIdentifier(A11yID.exportCombinedRecordingCancelButton)

                case .cancelling:
                    ProgressView()
                        .controlSize(.small)
                    Text("Cancelling...")
                        .foregroundStyle(.secondary)

                default:
                    EmptyView()
                }
            }

            if let status = export.state.statusText {
                Text(status)
                    .font(.caption)
                    .accessibilityIdentifier(A11yID.exportCombinedRecordingStatus)
            }

            Text(
                "Saves the single combined file of one recording where you choose. For a recording without one, it "
                    + "is rebuilt from the _app and _mic tracks with the offset in its _recording.json; a recording "
                    + "that still has one gets a copy. Select the two tracks or the _recording.json. Without a "
                    + "readable _recording.json nothing is exported, since the tracks would not line up.",
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

extension CombinedRecordingExport.State {
    /// The line under the button after an export, nil before and during one.
    var statusText: String? {
        switch self {
        case .idle, .exporting, .cancelling: nil
        case let .saved(url): "Saved \(url.lastPathComponent)."
        case let .refused(reason), let .failed(reason): reason
        case .cancelled: "Export cancelled."
        }
    }
}

/// The real panels of "Export Combined Recording". Shown with `begin`, not
/// `runModal`: a modal run loop started inside a main-actor task holds every
/// other main-actor task and main-queue block until it returns, so the watch
/// loop and the pipeline would stall while a panel is open.
struct SystemCombinedRecordingExportPanels: CombinedRecordingExportPanels {
    func chooseRecording(startingIn folder: URL) async -> [URL] {
        let panel = NSOpenPanel()
        panel.title = "Select a Recording"
        panel.message = "Select the _app and _mic tracks of one recording, or its _recording.json."
        panel.allowedContentTypes = [.wav, UTType(filenameExtension: RecordingFileSuffix.compressedExtension), .json]
            .compactMap(\.self)
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = folder
        return await Self.present(panel) ? panel.urls : []
    }

    func chooseDestination(suggestedName: String, fileExtension: String) async -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export Combined Recording"
        panel.nameFieldStringValue = suggestedName
        // Not where the open panel was: the recordings folder is refused.
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.allowedContentTypes = [UTType(filenameExtension: fileExtension)].compactMap(\.self)
        panel.canCreateDirectories = true
        return await Self.present(panel) ? panel.url : nil
    }

    /// Whether the user confirmed `panel`.
    private static func present(_ panel: NSSavePanel) async -> Bool {
        await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0 == .OK) }
        }
    }
}
