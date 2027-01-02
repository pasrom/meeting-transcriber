#if !APPSTORE
    import Automation
    import Core
    import Foundation

    /// The words for a hook's events and for how it is doing.
    enum HookStatusText {
        static func label(_ event: HookPayload.Event) -> String {
            switch event {
            case .recordingFinished: "When a recording is finished"
            case .transcriptFinished: "When a transcript is finished"
            case .notesFinished: "When meeting notes are saved"
            }
        }

        /// The box for names, which is none of the events.
        static let namesLabel = "When speaker names are needed, to suggest them"

        /// What a failed question is called in the list of failures.
        static let namesFailure = "names.requested, the last one that failed"

        /// The line for that box. Nil when there is nothing to say.
        static func namesLine(
            _ hook: HookConfiguration, other: HookConfiguration?, failure: HookNameQuestions.Failure?,
            time: (Date) -> String = { $0.formatted(date: .omitted, time: .shortened) },
        ) -> String? {
            if let failure { return "Speaker names failed: \(failure.run.outcome.summary), \(time(failure.endedAt))." }
            guard hook.isEnabled, let other else { return nil }
            return hook.suggestsNames
                ? "Not asked for names: \(other.name) already suggests them."
                : "\(other.name) already suggests names."
        }

        /// Whether a hook is told where the notes file is, which then stays
        /// although Notion's "Skip local Markdown" is on.
        static func keepsNotesFile(_ hooks: [any HookSubscriber]) -> Bool {
            hooks.contains { $0.accepts(HookPayload.Event.notesFinished.rawValue) }
        }

        /// Which of the events still come while record-only mode is on, for the
        /// hooks that would be started. The files of a recording are the result
        /// there; transcripts and notes are made of what is imported, not of a new
        /// recording, and notes with no provider (`makesNotes`) of neither.
        static func inRecordOnlyMode(_ hooks: [any HookSubscriber], makesNotes: Bool) -> [String] {
            let sentences: [(event: HookPayload.Event, comes: Bool, text: String)] = [
                (.recordingFinished, true, "Hooks for finished recordings are still started."),
                (.transcriptFinished, true, "Hooks for transcripts are started for imported files, not for new recordings."),
                (.notesFinished, makesNotes, "Hooks for meeting notes are started for imported files, not for new recordings."),
            ]
            return sentences.filter { sentence in
                sentence.comes && hooks.contains { $0.accepts(sentence.event.rawValue) }
            }.map(\.text)
        }

        /// The line under a hook. Nil when there is nothing to say.
        static func line(
            _ hook: HookConfiguration, _ status: HookDispatcher.Status,
            time: (Date) -> String = { $0.formatted(date: .omitted, time: .shortened) },
        ) -> String? {
            let idle = hook.isEnabled && hook.events.isEmpty && !hook.suggestsNames ? ["Not started for anything yet: turn on an event"] : []
            return line(idle, status) { "\($0) failed, last: \($1.run.outcome.summary), \(time($1.endedAt))" }
        }

        /// The same for a ready-made hook, whose script says what went wrong.
        static func line(
            _ kind: BuiltInHookKind, _ status: HookDispatcher.Status,
            time: (Date) -> String = { $0.formatted(date: .omitted, time: .shortened) },
        ) -> String? {
            line([], status) { "\($0) failed. Last, \(time($1.endedAt)): \(HookFailureReason.text($1.run, of: kind))" }
        }

        /// What VoiceOver says for a button that every row has.
        static func spoken(_ button: String, _ hook: String) -> String {
            "\(button.trimmingCharacters(in: ["\u{2026}"])), \(hook)"
        }

        /// The question before events from before a change are run again.
        static func older(_ count: Int) -> String {
            count == 1 ? "Run 1 older event with the new settings?" : "Run \(count) older events with the new settings?"
        }

        /// Below that question.
        static func olderExplained(_ count: Int) -> String {
            let they = count == 1 ? "it" : "they"
            return "\(they.capitalized) failed before you changed this hook. "
                + "Now \(they) would go where the hook sends or writes today, with what is turned on today."
        }

        /// The answer that leaves those out.
        static func onlyNewer(_ count: Int) -> String {
            "Run Only the Newer \(count == 1 ? "One" : "Ones")"
        }

        /// After an answer that came too late.
        static let nothingRun = "Nothing was run again: the hook or its failed events have changed since you were asked."

        private static func line(
            _ before: [String], _ status: HookDispatcher.Status, failed: (Int, HookDispatcher.Failure) -> String,
        ) -> String? {
            var parts = before
            if status.isRunning { parts.append("Running") }
            if status.waiting > 0 { parts.append("\(status.waiting) waiting") }
            if let last = status.failures.last { parts.append(failed(status.failures.count, last)) }
            if status.notDelivered > 0 { parts.append("\(status.notDelivered) not delivered, too many were waiting") }
            return parts.isEmpty ? nil : parts.map(HookFailureReason.sentence).joined(separator: " ")
        }
    }
#endif
