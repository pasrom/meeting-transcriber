#if !APPSTORE
    import Automation
    import Core
    import Foundation

    /// The words for a hook's events and for how it is doing.
    enum HookStatusText {
        static func label(_ event: HookPayload.Event) -> String {
            switch event {
            case .recordingFinished: "When a recording is finished"
            case .notesFinished: "When meeting notes are saved"
            }
        }

        /// Whether a hook is told where the notes file is, which then stays
        /// although Notion's "Skip local Markdown" is on.
        static func keepsNotesFile(_ hooks: [any HookSubscriber]) -> Bool {
            hooks.contains { $0.accepts(HookPayload.Event.notesFinished.rawValue) }
        }

        /// Which of the events still come while record-only mode is on, for the
        /// hooks that would be started. The files of a recording are the result
        /// there; notes are made of what is imported, not of a new recording,
        /// and with no provider (`makesNotes`) of neither.
        static func inRecordOnlyMode(_ hooks: [any HookSubscriber], makesNotes: Bool) -> [String] {
            let sentences: [(event: HookPayload.Event, comes: Bool, text: String)] = [
                (.recordingFinished, true, "Hooks for finished recordings are still started."),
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
            var parts: [String] = []
            if hook.isEnabled, hook.events.isEmpty { parts.append("Not started for anything yet: turn on an event") }
            if status.isRunning { parts.append("Running") }
            if status.waiting > 0 { parts.append("\(status.waiting) waiting") }
            if let last = status.failures.last {
                parts.append("\(status.failures.count) failed, last: \(last.run.outcome.summary), \(time(last.endedAt))")
            }
            if status.notDelivered > 0 { parts.append("\(status.notDelivered) not delivered, too many were waiting") }
            return parts.isEmpty ? nil : parts.joined(separator: ". ") + "."
        }
    }
#endif
