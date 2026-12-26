import Core
import Detection

/// What the app does about a call in one of the Apps to Watch.
enum WatchChoice: CaseIterable {
    case off, askFirst, automatic

    var name: String {
        switch self {
        case .off: "Off"
        case .askFirst: "Ask first"
        case .automatic: "Record automatically"
        }
    }
}

/// An app added with Add App….
struct AddedCallApp {
    let bundleID: String
    /// The name of its file, or the bundle ID when it is not installed.
    let name: String
    let app: AppMeetingPattern
}

extension AddedCallApp {
    init(bundleID: String) {
        self.init(
            bundleID: bundleID, name: MicInputDetector.appDisplayName(bundleID: bundleID),
            app: MicInputDetector.meetingPattern(ofAddedApp: bundleID),
        )
    }
}

/// One row of Apps to Watch, which is one app to the user. It holds more than
/// one entry when an added app is a built-in one by bundle ID or by name.
struct WatchedAppRow: Identifiable {
    var builtIn: BuiltInCallApp?
    var added: [AddedCallApp] = []

    var id: String {
        builtIn?.app.identity ?? added.first?.bundleID ?? ""
    }

    var apps: [AppMeetingPattern] {
        (builtIn.map { [$0.app] } ?? []) + added.map(\.app)
    }

    static func rows(builtIn: [BuiltInCallApp], added: [AddedCallApp]) -> [Self] {
        added.reduce(into: builtIn.map { Self(builtIn: $0) }) { rows, app in
            if let row = rows.firstIndex(where: { $0.apps.contains(where: app.app.isSameApp(as:)) }) {
                rows[row].added.append(app)
            } else {
                rows.append(Self(added: [app]))
            }
        }
    }
}

/// The choice per app, as a view of what is stored: whether the app is watched,
/// and whether it is one of `askBeforeRecordingApps`.
extension AppSettings {
    /// The added apps, those switched off too. By name, so that a row stays
    /// where it is when its choice changes. Once each: an older version, which
    /// does not know the second list, can add an app that is on it again.
    var addedCallApps: [AddedCallApp] {
        Set(watchCustomApps + watchCustomAppsOff).map(AddedCallApp.init)
            .sorted { ($0.name.lowercased(), $0.bundleID) < ($1.name.lowercased(), $1.bundleID) }
    }

    var watchedAppRows: [WatchedAppRow] {
        WatchedAppRow.rows(builtIn: BuiltInCallApp.all, added: addedCallApps)
    }

    /// Goes by the apps of the row that are watched, and says "Ask first" only
    /// when all of those ask: shown so, none may record without a question.
    func watchChoice(for row: WatchedAppRow) -> WatchChoice {
        let watched = (row.builtIn.map { self[keyPath: $0.isWatched] ? [$0.app] : [] } ?? [])
            + row.added.filter { watchCustomApps.contains($0.bundleID) }.map(\.app)
        if watched.isEmpty { return .off }
        return watched.allSatisfy(asksFirst) ? .askFirst : .automatic
    }

    /// Applies to every app of the row. Off leaves an ask-first entry alone:
    /// when something that names no choice turns the app on again, a script or
    /// an older version used in between, this one asks instead of recording.
    func setWatchChoice(_ choice: WatchChoice, for row: WatchedAppRow) {
        // Before the app is watched, so it never is without its question.
        if choice != .off { setAsksFirst(choice == .askFirst, for: row.apps) }

        let isWatched = choice != .off
        if let builtIn = row.builtIn, self[keyPath: builtIn.isWatched] != isWatched {
            self[keyPath: builtIn.isWatched] = isWatched
        }
        for app in row.added where watchCustomApps.contains(app.bundleID) != isWatched {
            forgetAddedApp(app.bundleID)
            if isWatched {
                watchCustomApps.append(app.bundleID)
            } else {
                watchCustomAppsOff.append(app.bundleID)
            }
        }
    }

    /// Stores every app under its own identity. The name they share today is a
    /// file name for an added app, and renaming the file would leave that app
    /// without an entry.
    private func setAsksFirst(_ ask: Bool, for apps: [AppMeetingPattern]) {
        askBeforeRecordingApps.removeAll { entry in apps.contains { $0.isMeant(byAskFirstEntry: entry) } }
        guard ask else { return }

        for app in apps where !askBeforeRecordingApps.contains(app.identity) {
            askBeforeRecordingApps.append(app.identity)
        }
    }

    /// Watch an added app. One that asks already, by the name it shares with
    /// another app, gets its own entry, for the reason given above.
    func watchAddedApp(_ bundleID: String) {
        let app = MicInputDetector.meetingPattern(ofAddedApp: bundleID)
        if asksFirst(app), !askBeforeRecordingApps.contains(app.identity) {
            askBeforeRecordingApps.append(app.identity)
        }
        forgetAddedApp(bundleID)
        watchCustomApps.append(bundleID)
    }

    /// Take an added app off the list, and forget its choice with it, unless
    /// another app on the list shares it: the built-in it belongs to, or a second
    /// added one of the same built-in.
    func removeAddedApp(_ bundleID: String) {
        forgetAddedApp(bundleID)
        let identity = MicInputDetector.meetingPattern(ofAddedApp: bundleID).identity
        let isShared = watchedAppRows.flatMap(\.apps).contains { $0.identity == identity }
        if !isShared { askBeforeRecordingApps.removeAll { $0 == identity } }
    }

    private func forgetAddedApp(_ bundleID: String) {
        watchCustomApps.removeAll { $0 == bundleID }
        watchCustomAppsOff.removeAll { $0 == bundleID }
    }

    private func asksFirst(_ app: AppMeetingPattern) -> Bool {
        askBeforeRecordingApps.contains { app.isMeant(byAskFirstEntry: $0) }
    }
}
