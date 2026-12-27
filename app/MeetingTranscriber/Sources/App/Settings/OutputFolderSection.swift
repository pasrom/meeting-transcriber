import AppKit
import Core
import Pipeline
import SwiftUI

/// Where recordings, transcripts and meeting notes land. In General,
/// since it applies in record-only mode as well.
struct OutputFolderSection: View {
    let settings: AppSettings
    /// The pane's, which outlives a redraw of the section.
    let change: OutputFolderChange
    /// Nil when the user picks none. A test answers for the panel.
    var pickFolder: @MainActor () -> URL? = Self.pickInPanel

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
                    if let folder = pickFolder() { change.choose(folder, in: settings) }
                }
                .accessibilityIdentifier(A11yID.outputFolderChooseButton)

                Button("Reset") {
                    change.choose(nil, in: settings)
                }
                .disabled(settings.customOutputDirBookmark == nil)
                .accessibilityIdentifier(A11yID.outputFolderResetButton)

                Spacer()
            }
            .background(RecordingRetentionQuestionAlert(question: change.question) { question, deletes in
                if deletes { change.confirm(question, in: settings) } else { change.cancel() }
            })
        }
    }

    private var outputDirDisplay: String {
        OutputSettingsLogic.displayPath(
            for: settings.effectiveOutputDir,
            home: FileManager.default.homeDirectoryForCurrentUser,
        )
    }

    static func pickInPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder for recordings, transcripts and meeting notes"
        return panel.runModal() == .OK ? panel.url : nil
    }
}
