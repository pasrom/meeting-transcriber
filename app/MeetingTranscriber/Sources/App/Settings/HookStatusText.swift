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
        /// although Notion's "Skip local markdown" is on.
        static func keepsNotesFile(_ hooks: [HookConfiguration]) -> Bool {
            hooks.contains { $0.accepts(HookPayload.Event.notesFinished.rawValue) }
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
