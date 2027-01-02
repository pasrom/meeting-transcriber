import Foundation

/// What a program outside the app says about the voices of one recording.
///
/// Only for the naming window, which offers each name as a button. In memory and a
/// value of its own, on purpose: `SpeakerNamingData.mapping` is accepted by a skip
/// and by the end of the wait, its participants are filled in by a re-run, and both
/// go to disk. A name in here reaches nothing unless the user takes it.
package struct SpeakerNameSuggestions: Equatable, Sendable {
    package enum State: Equatable, Sendable {
        case asking
        /// By label, and who else may have been there. Both empty when the program
        /// knows nobody.
        case names([String: String], participants: [String] = [])
        case failed
    }

    /// Who suggests, as the user knows it.
    package let source: String
    /// The naming data the labels belong to, see `SpeakerNamingData.revision`.
    package let revision: UUID
    package let state: State

    package init(source: String, revision: UUID, state: State) {
        self.source = source
        self.revision = revision
        self.state = state
    }

    package var names: [String: String] {
        if case let .names(names, _) = state { names } else { [:] }
    }

    /// For the user to choose from, at every voice. Not by voice, so nothing takes
    /// one of them together with the names.
    package var participants: [String] {
        if case let .names(_, participants) = state { participants } else { [] }
    }
}

extension SpeakerNamingSession {
    /// Keeps suggestions for a job that still waits for names, also while its
    /// speakers are detected again: a re-run that fails comes back to the same
    /// labels. Those for other labels than the job has now are dropped. Nil takes
    /// away what is there.
    func suggest(_ suggestions: SpeakerNameSuggestions?, jobID: UUID) {
        guard let suggestions else {
            nameSuggestions[jobID] = nil
            return
        }
        guard isWaitingForNames(jobID), speakerNamingDataByJob[jobID]?.revision == suggestions.revision else { return }
        nameSuggestions[jobID] = suggestions
    }

    func isWaitingForNames(_ jobID: UUID) -> Bool {
        let state = delegate?.job(withID: jobID)?.state
        return state == .speakerNamingPending || state == .diarizing
    }

    /// The job has its names, or is gone.
    func endSuggestions(jobID: UUID) {
        nameSuggestions[jobID] = nil
        onNamesSettled?(jobID)
    }
}

package extension PipelineQueue {
    /// A job began to wait for names, or waits again with the new labels of a
    /// re-run. Not for one that was waiting already when the app started.
    var onSpeakerNamesNeeded: ((UUID) -> Void)? {
        get { naming.onNamesNeeded }
        set { naming.onNamesNeeded = newValue }
    }

    /// Nobody waits for this job's names any more. Can come more than once.
    var onSpeakerNamesSettled: ((UUID) -> Void)? {
        get { naming.onNamesSettled }
        set { naming.onNamesSettled = newValue }
    }

    /// What can be said about the voices of a job that waits for names. Nil when it
    /// does not, or when there is nothing to go by.
    func speakersToName(ofJob jobID: UUID) -> SpeakersToName? {
        guard naming.isWaitingForNames(jobID), let job = job(withID: jobID), let data = speakerNamingDataByJob[jobID] else { return nil }
        return SpeakersToName(job: job, data: data)
    }

    func suggestSpeakerNames(_ suggestions: SpeakerNameSuggestions?, forJob jobID: UUID) {
        naming.suggest(suggestions, jobID: jobID)
    }

    /// Those that fit the labels the job has now.
    func speakerNameSuggestions(forJobID jobID: UUID) -> SpeakerNameSuggestions? {
        guard let suggestions = naming.nameSuggestions[jobID],
              suggestions.revision == speakerNamingDataByJob[jobID]?.revision else { return nil }
        return suggestions
    }
}
