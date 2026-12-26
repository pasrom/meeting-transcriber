import Core
import Pipeline

/// The words of the menu item that mirrors an open consent prompt: the ones the
/// notification uses for the same question.
struct PendingConsentMenuItem {
    /// The question shown, which is the one an answer is for.
    let question: ConsentQuestion.ID
    let headline: String
    let recordTitle: String

    init(_ question: ConsentQuestion) {
        self.question = question.id
        headline = question.call.map { "Call detected in \($0.nameInSettings)" } ?? "Meeting detected in \(question.app)"
        recordTitle = question.call == nil ? "Record This Meeting" : "Record This Call"
    }
}
