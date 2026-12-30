import Core
import Foundation
import Pipeline

extension PipelineController {
    /// The notification when the provider is None, and nothing was queued. The menu
    /// item asks before that, so it is left for a provider switched off meanwhile.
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
    ///
    /// Notes that exist are never replaced, and another set is made only on
    /// purpose: with `again`, or when `askToMakeAgain`, given the transcripts
    /// that have notes and whether others were queued, says yes. The other transcripts are queued before the
    /// question and do not depend on the answer.
    @discardableResult
    func generateNotes(
        fromTranscripts urls: [URL], pickedByUser: Bool = true, again: Bool = false,
        askToMakeAgain: ((_ withNotes: [URL], _ othersGoOn: Bool) -> Bool)? = nil,
    ) -> NotesFromTranscriptOutcome? {
        guard settings.protocolProvider != .none, !settings.isNotesProviderUnavailable else {
            if pickedByUser { notifier.notify(title: Self.notesProviderNoneNotice.title, body: Self.notesProviderNoneNotice.body) }
            return nil
        }
        ensureQueue()
        var outcome = queue.enqueueNotes(fromTranscripts: urls, pickedByUser: pickedByUser, again: again)
        if let askToMakeAgain, !outcome.notesExist.isEmpty {
            // A file given twice is one transcript to ask about.
            var seen: Set<String> = []
            let withNotes = outcome.notesExist.filter { seen.insert($0.standardizedFileURL.path).inserted }
            outcome = outcome.answered(
                again: askToMakeAgain(withNotes, !outcome.queued.isEmpty)
                    ? queue.enqueueNotes(fromTranscripts: withNotes, pickedByUser: pickedByUser, again: true) : nil,
            )
        }
        if pickedByUser, let notice = outcome.skippedNotice {
            notifier.notify(title: notice.title, body: notice.body)
        }
        return outcome
    }

    /// The menu item: `choose` is the file panel. Not opened while the provider is
    /// None or cannot be asked, so that nobody picks files for nothing; `offersProviderSettings`
    /// says so instead, and answers whether to open the setting.
    func generateNotes(
        choosing choose: () -> [URL],
        offersProviderSettings: (_ isProviderUnavailable: Bool) -> Bool,
        askToMakeAgain: @escaping (_ withNotes: [URL], _ othersGoOn: Bool) -> Bool,
    ) {
        guard settings.protocolProvider != .none, !settings.isNotesProviderUnavailable else {
            if offersProviderSettings(settings.isNotesProviderUnavailable) {
                settings.settingsPane = SettingID.notesProvider.tab
                NotificationCenter.default.post(name: .showSettings, object: nil)
            }
            return
        }
        let urls = choose()
        guard !urls.isEmpty else { return }
        generateNotes(fromTranscripts: urls, askToMakeAgain: askToMakeAgain)
    }
}
