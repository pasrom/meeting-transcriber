import Core
import Detection

/// Which watched native apps ask before recording, and what adding or removing
/// one does to that choice.
extension AppSettings {
    /// The watched native apps, one row per app. A row holds more than one entry
    /// when two of them stand for one app, as an added app does that carries a
    /// built-in's name. Browser meetings always ask, so they are not listed.
    var askFirstRows: [[AppMeetingPattern]] {
        let builtIn = watchApps
            .filter { $0 != AppMeetingPattern.browserMeetings.appName }
            .compactMap(AppMeetingPattern.forAppName)
        return Self.askFirstRows(of: builtIn + watchCustomApps.map(MicInputDetector.meetingPattern(ofAddedApp:)))
    }

    static func askFirstRows(of apps: [AppMeetingPattern]) -> [[AppMeetingPattern]] {
        apps.reduce(into: []) { rows, app in
            if let row = rows.firstIndex(where: { $0.contains(where: app.isSameApp(as:)) }) {
                rows[row].append(app)
            } else {
                rows.append([app])
            }
        }
    }

    /// On only when every app of the row asks: shown as on, none may record
    /// without a question.
    func asksFirst(_ row: [AppMeetingPattern]) -> Bool {
        row.allSatisfy(asksFirst)
    }

    /// Stores every app of the row under its own identity. The name they share
    /// today is a file name for an added app, and renaming the file would leave
    /// that app without an entry.
    func setAsksFirst(_ ask: Bool, for row: [AppMeetingPattern]) {
        askBeforeRecordingApps.removeAll { entry in row.contains { $0.isMeant(byAskFirstEntry: entry) } }
        guard ask else { return }

        for app in row where !askBeforeRecordingApps.contains(app.identity) {
            askBeforeRecordingApps.append(app.identity)
        }
    }

    /// Watch an added app. One that asks already, by the name it shares with
    /// another app, gets its own entry, for the reason given above.
    func watchAddedApp(_ bundleID: String) {
        watchCustomApps.append(bundleID)
        let app = MicInputDetector.meetingPattern(ofAddedApp: bundleID)
        if asksFirst(app), !askBeforeRecordingApps.contains(app.identity) {
            askBeforeRecordingApps.append(app.identity)
        }
    }

    /// Stop watching an added app, and forget its choice with it, unless another
    /// watched app shares it: the built-in it belongs to, or a second added one
    /// of the same built-in.
    func unwatchAddedApp(_ bundleID: String) {
        watchCustomApps.removeAll { $0 == bundleID }
        let identity = MicInputDetector.meetingPattern(ofAddedApp: bundleID).identity
        let isShared = askFirstRows.joined().contains { $0.identity == identity }
        if !isShared { askBeforeRecordingApps.removeAll { $0 == identity } }
    }

    private func asksFirst(_ app: AppMeetingPattern) -> Bool {
        askBeforeRecordingApps.contains { app.isMeant(byAskFirstEntry: $0) }
    }
}
