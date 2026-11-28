import Foundation
@testable import MeetingTranscriber

/// The two panels of "Export Combined Recording", answering with fixed
/// files and recording what they were asked.
@MainActor
final class FakeCombinedRecordingExportPanels: CombinedRecordingExportPanels {
    let picked: [URL]
    let destination: URL?
    /// One per save panel shown.
    private(set) var suggestedNames: [String] = []
    /// One per open panel shown.
    private(set) var foldersOffered: [URL] = []
    /// Called when the open panel is asked for, so a test that cannot hold
    /// the export's task can wait for it.
    var onChooseRecording: (() -> Void)?
    /// Called when the save panel is asked for, before it answers.
    var onChooseDestination: (() -> Void)?

    init(picked: [URL], destination: URL?) {
        self.picked = picked
        self.destination = destination
    }

    func chooseRecording(startingIn folder: URL) -> [URL] {
        foldersOffered.append(folder)
        onChooseRecording?()
        return picked
    }

    func chooseDestination(suggestedName: String, fileExtension _: String) -> URL? {
        suggestedNames.append(suggestedName)
        onChooseDestination?()
        return destination
    }
}
