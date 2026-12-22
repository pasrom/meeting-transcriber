import Core
import UserNotifications

/// Whether a browser-meeting consent prompt can actually reach the user.
///
/// Browser meetings (issue #503) never auto-record: detection parks a prompt and
/// waits for an answer. That prompt is a `UNUserNotification`, which makes the
/// notification permission a hard dependency of the feature rather than a
/// nicety. With notifications denied the failure is silent and total: detection
/// fires, the prompt parks where nobody can see it, it times out as a decline
/// after `NotificationManager.consentPromptTimeout`, a cooldown starts, and the
/// cycle repeats forever while the toggle still reads as on.
///
/// Authorisation is not the whole question, and treating it as the whole
/// question is what let the original field report through (issue #543): that
/// user was `.authorized` throughout. `NotificationVisibility` carries the rest
/// of the settings that decide whether the prompt is actually seen.
///
/// Nothing else in the app notices. `NotificationManager.canDeliver` only checks
/// that an app bundle exists, `PermissionHealthCheck` covers microphone, screen
/// recording and accessibility, and warning the user with a notification would
/// be self-defeating. Hence a Settings-side warning, decided here so the rule is
/// testable without a notification centre.
package enum BrowserConsentReadiness: Equatable {
    /// Browser watching is off, so there is nothing to warn about even if
    /// notifications are denied.
    case disabled
    /// The prompt will be shown.
    case ready
    /// Notifications are denied. The prompt can never appear.
    case denied
    /// Not asked yet, so no prompt can be shown either.
    case undetermined
    /// Provisional authorisation: delivered quietly to Notification Center with
    /// no banner. A prompt that expires on a timer is effectively invisible.
    case quiet
    /// Authorised, but no banner is shown (alerts off, or alert style None).
    /// The prompt reaches Notification Center and expires there unanswered.
    case bannersOff
    /// Authorised and visible, but not allowed through Focus. The prompt shows
    /// on an idle Mac and is suppressed during any Focus mode, which is when
    /// meetings tend to happen. The only partial failure of the set.
    case timeSensitiveOff

    package static func evaluate(
        browserMeetingsEnabled: Bool,
        visibility: NotificationVisibility,
    ) -> Self {
        guard browserMeetingsEnabled else { return .disabled }
        return verdict(for: visibility)
    }

    /// Whether a recording prompt would be seen, whoever asks it: browser
    /// meetings, or a native app set to ask first.
    package static func verdict(for visibility: NotificationVisibility) -> Self {
        // Authorisation first: without permission to post, no presentation
        // setting can rescue the prompt, so reporting the subtler problem would
        // send the user to a switch that changes nothing. An unknown future
        // status falls in with `.quiet` rather than `.ready`: assuming a state
        // this build has never seen can show a banner would turn a new OS
        // behaviour into a silently dead feature, while the reverse only costs
        // a warning that turns out to be unnecessary.
        switch visibility.authorization {
        case .authorized: break
        case .denied: return .denied
        case .notDetermined: return .undetermined
        case .provisional: return .quiet
        @unknown default: return .quiet
        }

        if visibility.alert == .disabled || visibility.alertStyle == .none { return .bannersOff }
        // `.notSupported` means this build carries no time-sensitive
        // entitlement, not that the user switched something off. There is no
        // toggle to point them at, and the prompt still shows whenever no Focus
        // is active, so it is not a warning anyone could act on.
        if visibility.timeSensitive == .disabled { return .timeSensitiveOff }
        return .ready
    }

    /// Headline for the Settings warning, or nil when there is nothing to say.
    /// Only the states that stop every browser meeting claim that outright: an
    /// overstated warning is one users learn to scroll past.
    package var headline: String? {
        switch self {
        case .disabled, .ready: nil
        case .denied, .undetermined, .quiet, .bannersOff: "Browser meetings cannot be recorded."
        case .timeSensitiveOff: "Browser meetings can be missed."
        }
    }

    /// User-facing explanation, or nil when the prompt will be visible. Each
    /// case names the consequence (no recording) and not just the state,
    /// because "allow notifications" on its own reads as optional polish.
    package var warning: String? {
        switch self {
        case .disabled, .ready:
            nil

        case .denied:
            "Notifications are turned off for Meeting Transcriber, so the "
                + "\"record this meeting?\" prompt cannot appear and browser meetings "
                + "will never be recorded. Allow notifications in System Settings."

        case .undetermined:
            "Meeting Transcriber has not been allowed to send notifications yet. "
                + "Until it is, the \"record this meeting?\" prompt cannot appear and "
                + "browser meetings will never be recorded."

        case .quiet:
            "Notifications are delivered quietly, so the \"record this meeting?\" "
                + "prompt arrives without a banner and usually expires unanswered. "
                + "Browser meetings will rarely be recorded. Allow banners in System Settings."

        case .bannersOff:
            "Notifications are allowed but show no banner, so the \"record this meeting?\" "
                + "prompt goes straight to Notification Center and expires unanswered. "
                + "Browser meetings will rarely be recorded. Set the alert style to "
                + "Banners or Alerts in System Settings."

        case .timeSensitiveOff:
            "Time Sensitive notifications are turned off for Meeting Transcriber, so the "
                + "\"record this meeting?\" prompt is hidden while a Focus mode or Do Not "
                + "Disturb is on. Browser meetings started during Focus will not be "
                + "recorded. Allow Time Sensitive notifications in System Settings."
        }
    }
}
