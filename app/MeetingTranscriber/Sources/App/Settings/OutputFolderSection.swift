import AppKit
import Core
import Pipeline
import SwiftUI

/// Where recordings, transcripts and meeting notes land. In General,
/// since it applies in record-only mode as well.
struct OutputFolderSection: View {
    let settings: AppSettings

    var body: some View {
        Section(.outputFolder) {
            HStack {
                Text(.outputFolder)
                Spacer()
                Text(outputDirDisplay)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .settingRow(.outputFolder)

            HStack {
                Button("Choose\u{2026}") {
                    chooseOutputFolder()
                }
                .accessibilityIdentifier(A11yID.outputFolderChooseButton)

                Button("Reset") {
                    settings.clearCustomOutputDir()
                }
                .disabled(settings.customOutputDirBookmark == nil)
                .accessibilityIdentifier(A11yID.outputFolderResetButton)

                Spacer()
            }
        }
    }

    private var outputDirDisplay: String {
        OutputSettingsLogic.displayPath(
            for: settings.effectiveOutputDir,
            home: FileManager.default.homeDirectoryForCurrentUser,
        )
    }

    private func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder for recordings, transcripts and meeting notes"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.setCustomOutputDir(url)
    }
}
