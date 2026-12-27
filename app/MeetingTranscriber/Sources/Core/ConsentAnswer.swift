import Foundation

/// How a browser-meeting consent prompt ended (issue #503).
///
/// Three outcomes, not two, because "no" and "nobody answered" are different
/// facts about the user and deserve different re-prompt behaviour (issue #543).
/// Collapsing them into a `Bool` meant an unanswered prompt — the normal case
/// for anyone who stepped away, and the *only* case before the prompt could
/// break through Focus — was recorded as a deliberate refusal.
///
/// Only `.granted` starts a recording. The distinction decides how long the
/// same call is not asked about again: longer after a real refusal than after
/// silence, and never past the end of the call.
package enum ConsentAnswer: Equatable {
    /// The user tapped Record.
    case granted
    /// The user said no: the Ignore action or the menu-bar "Don't Record". A
    /// click on the notification body is not a no (it leaves the prompt
    /// parked; see `NotificationManager.consentAnswer(for:)`). Also what a
    /// notifier with no prompt reports, since "we could not ask" must never
    /// record.
    case declined
    /// Nobody answered before `NotificationManager.consentPromptTimeout`.
    case expired
    /// The user said no *about this app*, not about this call: the "Never for
    /// this app" action. Distinct from `.declined` because a decline ends
    /// with its call and this does not — it goes on `ConsentDenyList`
    /// and is only undone in Settings. Mapping it onto `.declined` would
    /// ask about the next call, which is the thing the user just said no to.
    case never

    /// Whether a recording may start.
    package var isGranted: Bool {
        self == .granted
    }
}
