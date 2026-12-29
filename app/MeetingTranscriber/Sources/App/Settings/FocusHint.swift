import Core
import Detection
import SwiftUI

/// Says that a Focus can hide the question before a recording, and how to let
/// it through. A caption and no warning: the app cannot find out whether a Focus
/// hides anything (docs/architecture/detection.md), so nothing may be wrong.
struct FocusHint: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(
                "With a Focus such as Do Not Disturb, macOS may hide this question. "
                    + "Allow notifications from Meeting Transcriber in that Focus.",
            )
            .foregroundStyle(.secondary)
            .accessibilityIdentifier(A11yID.focusHint)
            if let url = URL(string: SystemSettingsPane.focus.url) {
                Link(SystemSettingsPane.focus.buttonTitle, destination: url)
                    .accessibilityIdentifier(A11yID.focusSettingsLink)
            }
        }
        .font(.caption)
    }

    /// The one section of the Meetings pane that shows the hint, or nil. Apps to
    /// Watch comes first, since both sections can ask.
    ///
    /// None while a `ConsentWarningBox` stands: it is about the same question,
    /// and a Focus only matters once notifications are shown at all.
    static func place(anAppAsksFirst: Bool, browserMeetings: Bool, visibility: NotificationVisibility?) -> SettingsSection? {
        if let visibility, BrowserConsentReadiness.verdict(for: visibility) != .ready { return nil }
        if anAppAsksFirst { return .appsToWatch }
        return browserMeetings ? .browserMeetings : nil
    }
}
