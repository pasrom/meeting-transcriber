import Core

/// The words of the menu item that mirrors an open consent prompt: the ones the
/// notification uses for the same question.
struct PendingConsentMenuItem {
    let headline: String
    let recordTitle: String

    /// `call` is the native app asked about, nil for a browser meeting in `app`.
    init(app: String, call: AppMeetingPattern? = nil) {
        headline = call.map { "Call detected in \($0.nameInSettings)" } ?? "Meeting detected in \(app)"
        recordTitle = call == nil ? "Record This Meeting" : "Record This Call"
    }
}
