import Core
import Foundation

/// One question the user is asked before a recording. Two in a row can be about
/// the same app, or one takes the other's place, so whoever shows a question and
/// passes the answer on names it by `id`.
package struct ConsentQuestion: Equatable, Identifiable {
    package let id = UUID()
    package let app: String
    /// The native app whose call it is about, nil for a browser meeting.
    package let call: AppMeetingPattern?

    package init(app: String, call: AppMeetingPattern? = nil) {
        self.app = app
        self.call = call
    }
}
