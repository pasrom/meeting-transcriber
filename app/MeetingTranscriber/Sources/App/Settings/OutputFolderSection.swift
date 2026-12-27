import AppKit
import Combine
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
    /// See `NSWorkspace.volumesChanged`.
    @State private var volumeChanges = 0

    var body: some View {
        Section(.outputFolder) {
            HStack {
                Text(.outputFolder)
                Spacer()
                Text(Self.display(resolution.chosenPath ?? resolution.url.path))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .settingRow(.outputFolder)
            .onReceive(NSWorkspace.volumesChanged) { _ in volumeChanges += 1 }

            if case let .fallback(standIn, _) = resolution {
                Text(
                    "This folder cannot be reached right now. The app tries again before it saves something, "
                        + "and uses \(Self.display(standIn.path)) until then.",
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .accessibilityIdentifier(A11yID.outputFolderAwayNote)
            }

            buttons
        }
    }

    private var buttons: some View {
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

    private var resolution: OutputDirectoryResolution {
        _ = volumeChanges
        return settings.outputDirectoryResolution
    }

    private static func display(_ path: String) -> String {
        OutputSettingsLogic.displayPath(
            for: URL(fileURLWithPath: path),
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

@MainActor
extension NSWorkspace {
    /// A volume came or went. No setting tells a view that the chosen output
    /// folder is away, or back.
    static let volumesChanged = Publishers.Merge(
        shared.notificationCenter.publisher(for: didMountNotification),
        shared.notificationCenter.publisher(for: didUnmountNotification),
    )
}
