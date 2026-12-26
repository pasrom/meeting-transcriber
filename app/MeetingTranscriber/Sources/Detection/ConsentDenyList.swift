import Core
import Foundation

/// Apps the user answered "Never for this app" about, so the browser-meeting
/// consent prompt stops asking (issue #503 follow-up).
///
/// This is the durable half of the consent answer. Ignore is per call and
/// Record starts one recording; only Never has to outlive the prompt, because
/// only Never is an answer about the *app* rather than about this one call.
///
/// Deliberately one list, not a confirmed/denied pair. A positive list would
/// carry no behaviour: an app the user has approved still gets the per-meeting
/// prompt, exactly as a never-seen one does, because the WebRTC assertion is
/// not meeting-exclusive (Google Meet holds it on a page you cannot even join).
/// So "approved" and "unknown" are the same state as far as anything observable
/// goes, and storing them apart would be bookkeeping that can only drift.
///
/// Entries are process names exactly as the power assertion reports them, and
/// they are matched exactly: the detector matches process names that way, and a
/// looser rule here would silence an app the user was never asked about.
package struct ConsentDenyList: Equatable {
    /// Insertion-ordered, so the Settings rows do not reshuffle between renders.
    private(set) var denied: [String]

    init(denied: [String] = []) {
        self.denied = denied
    }

    func isDenied(_ app: String) -> Bool {
        denied.contains(app)
    }

    /// Idempotent: the prompt is re-posted for every detected call, so the same
    /// app can be answered Never more than once.
    func denying(_ app: String) -> Self {
        guard !denied.contains(app) else { return self }
        return Self(denied: denied + [app])
    }

    /// The Settings "Remove" action. A no-op for an app that is not listed, so a
    /// stale view cannot corrupt the list.
    func reverting(_ app: String) -> Self {
        Self(denied: denied.filter { $0 != app })
    }
}

/// The stored consent choices: read/write access to the deny list, and the apps
/// the user set to ask first. Injected into `WatchLoop` so its tests need no
/// defaults suite. `WatchingController` wires the persisting adapter.
///
/// Main-actor isolated: both readers are, the consent gate inside `WatchLoop`
/// and the Settings rows, so the list never needs to cross an actor boundary
/// and cannot race the poll loop's reads.
@MainActor
package protocol ConsentDenyListStoring: AnyObject {
    var denyList: ConsentDenyList { get set }
    /// Whether a native app's calls are asked about before they are recorded.
    func asksFirst(_ app: AppMeetingPattern) -> Bool
}

package extension ConsentDenyListStoring {
    func asksFirst(_: AppMeetingPattern) -> Bool {
        false
    }

    func isDenied(_ app: String) -> Bool {
        denyList.isDenied(app)
    }

    func deny(_ app: String) {
        denyList = denyList.denying(app)
    }

    func revert(_ app: String) {
        denyList = denyList.reverting(app)
    }
}

/// Default for tests and for any `WatchLoop` built without an explicit store.
package final class InMemoryConsentDenyListStore: ConsentDenyListStoring {
    package var denyList: ConsentDenyList

    package init(denyList: ConsentDenyList = ConsentDenyList()) {
        self.denyList = denyList
    }
}

/// The persisting store, backed by `AppSettings.consentDeniedApps`.
///
/// Everything that exercises the gate injects the in-memory store, so nothing
/// else would notice if this adapter forgot to write. `ConsentDenyListStore`
/// tests round-trip it against a real defaults suite for exactly that reason: a
/// Never that does not survive a relaunch is the failure the user would feel.
@MainActor
package final class ConsentDenyListStore: ConsentDenyListStoring {
    private let settings: AppSettings

    package init(settings: AppSettings) {
        self.settings = settings
    }

    package var denyList: ConsentDenyList {
        get { ConsentDenyList(denied: settings.consentDeniedApps) }
        set { settings.consentDeniedApps = newValue.denied }
    }

    package func asksFirst(_ app: AppMeetingPattern) -> Bool {
        settings.askBeforeRecordingApps.contains { app.isMeant(byAskFirstEntry: $0) }
    }
}

package extension AppMeetingPattern {
    /// Whether an entry of `AppSettings.askBeforeRecordingApps` is about this
    /// app. In doubt it is, because a miss records without asking: an entry also
    /// covers an app known by name that carries the added app's present name.
    func isMeant(byAskFirstEntry entry: String) -> Bool {
        if entry == identity || entry == appName { return true }
        return identity == appName && MicInputDetector.appDisplayName(bundleID: entry) == appName
    }
}
