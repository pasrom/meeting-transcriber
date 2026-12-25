import Core
import Foundation
import Pipeline

extension PipelineController {
    /// The notification when the provider is None, and nothing was queued.
    static let notesProviderNoneNotice = (
        title: "Meeting Notes Not Generated",
        body: "Choose a meeting notes provider in \(SettingID.notesProvider.tab.location) first.",
    )

    /// Generate Meeting Notes from Transcript: one notes-only job per file
    /// (`PipelineQueue.enqueueNotes(fromTranscripts:)`). Files it leaves out
    /// are named in a notification. Nil, with nothing queued, while the
    /// provider is None: the jobs would finish without notes.
    /// `pickedByUser: false` for `/v1`: its caller has the answer in the
    /// response, and naming a path is not the user picking the file.
    @discardableResult
    func generateNotes(fromTranscripts urls: [URL], pickedByUser: Bool = true) -> NotesFromTranscriptOutcome? {
        guard settings.protocolProvider != .none else {
            if pickedByUser { notifier.notify(title: Self.notesProviderNoneNotice.title, body: Self.notesProviderNoneNotice.body) }
            return nil
        }
        ensureQueue()
        let outcome = queue.enqueueNotes(fromTranscripts: urls, pickedByUser: pickedByUser)
        if pickedByUser, let notice = outcome.skippedNotice {
            notifier.notify(title: notice.title, body: notice.body)
        }
        return outcome
    }
}
