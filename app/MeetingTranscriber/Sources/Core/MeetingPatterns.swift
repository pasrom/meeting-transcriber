import CoreGraphics
import Foundation

/// Pattern definition for detecting active meetings via window titles.
package struct AppMeetingPattern: Equatable {
    package let appName: String
    package let ownerNames: [String]
    package let meetingPatterns: [String]
    package let idlePatterns: [String]
    package let minWindowWidth: CGFloat
    package let minWindowHeight: CGFloat
    /// When true, a detected meeting for this app must be confirmed by the user
    /// before recording starts, instead of auto-recording. Browser meetings set
    /// this (issue #503): the WebRTC power assertion that detects them fires for
    /// any WebRTC use, not just meetings, so a prompt is the false-positive
    /// filter. Native desktop clients leave it false; whether one asks first is
    /// the user's choice (`AppSettings.askBeforeRecordingApps`), not the
    /// pattern's.
    package let requiresRecordingConsent: Bool
    /// What anything asking "is this the same app" goes by. The app name, except
    /// for an app the user added: that one's name is its file name, which can
    /// change, so it is known by its bundle ID.
    package let identity: String

    package init(
        appName: String,
        ownerNames: [String],
        meetingPatterns: [String],
        idlePatterns: [String] = [],
        minWindowWidth: CGFloat = 200,
        minWindowHeight: CGFloat = 200,
        requiresRecordingConsent: Bool = false,
        identity: String? = nil,
    ) {
        self.appName = appName
        self.ownerNames = ownerNames
        self.meetingPatterns = meetingPatterns
        self.idlePatterns = idlePatterns
        self.minWindowWidth = minWindowWidth
        self.minWindowHeight = minWindowHeight
        self.requiresRecordingConsent = requiresRecordingConsent
        self.identity = identity ?? appName
    }

    /// The app as Apps to Watch calls it, for anything the user reads.
    package var nameInSettings: String {
        identity == Self.faceTime.identity ? SettingID.watchFaceTime.name : appName
    }

    /// Whether the call is held by a process that goes by this app's name
    /// without being known as the app. Such a call is always asked about.
    package private(set) var isFromUnknownProcess = false

    package func fromUnknownProcess() -> Self {
        var copy = self
        copy.isFromUnknownProcess = true
        return copy
    }

    /// Whether every meeting of it is asked about, whatever the user chose for
    /// the app.
    package var alwaysAsks: Bool {
        requiresRecordingConsent || isFromUnknownProcess
    }

    /// How long a browser may give no sign of a call that goes on. A network
    /// drop of 45 s left Chrome without its connection for 39 s, on a real
    /// Jitsi page.
    private static let browserDropout: TimeInterval = 60

    /// How long a meeting of it has to be out of sight to have ended: for its
    /// recording as for what the user answered about it, so the two cannot
    /// disagree about which call it is.
    package func endGap(gracePeriod: TimeInterval) -> TimeInterval {
        requiresRecordingConsent ? max(gracePeriod, Self.browserDropout) : gracePeriod
    }

    /// Whether both stand for one app. Two added apps are one only by bundle
    /// ID; an added app and one known by name also count as one when they share
    /// the name, as Teams added by hand and Teams found by its power assertion do.
    package func isSameApp(as other: Self) -> Bool {
        if identity == other.identity { return true }
        return appName == other.appName && (identity == appName || other.identity == other.appName)
    }
}

package extension AppMeetingPattern {
    internal static let teams = AppMeetingPattern(
        appName: "Microsoft Teams",
        ownerNames: ["Microsoft Teams", "Microsoft Teams (work or school)"],
        meetingPatterns: [
            #".+\s+\|\s+Microsoft Teams"#,
        ],
        idlePatterns: [
            #"^Microsoft Teams$"#,
            #"^Microsoft Teams \(work or school\)$"#,
            // A hidden 1x1 window Teams keeps, listed before the main one
            // (read from the window list of Teams 26334).
            #"^Teams NRC$"#,
            // A tab as "Tab | Organisation | account", with or without
            // " | Microsoft Teams" behind it, or the bare tab name. Anchored at
            // both ends: "Calendar review" is a meeting.
            #"^(Chat|Activity|Calendar|Teams|Files|Assignments|Settings|Calls|People|Notifications)( \||$)"#,
            // The same tabs in German, French, Spanish, Italian, Dutch and
            // Portuguese. A tab title has at least three " | " segments
            // ("Tab | Organisation | account | Microsoft Teams") and a meeting
            // window two ("Subject | Microsoft Teams"), so only the longer form
            // and the bare name count: "Agenda | Microsoft Teams" stays a
            // meeting. A meeting window in the longer form whose subject is
            // exactly a tab word ("Agenda | Q3 | Microsoft Teams") is taken
            // for the tab and gets no prompt title; one titled with nothing but
            // that word no longer names the job and its files. Both fail closed,
            // the same trade-off as a meeting called "Files" against the English
            // list above.
            #"^(Aktivit\x{00E4}t|Kalender|Anrufe|Dateien|Aufgaben|Einstellungen|Personen|Benachrichtigungen"#
                + #"|Activit\x{00E9}|Conversation|\x{00C9}quipes|Calendrier|Appels|Fichiers|Devoirs|Param\x{00E8}tres"#
                + #"|Personnes|Actividad|Equipos|Calendario|Llamadas|Archivos|Tareas|Configuraci\x{00F3}n|Personas"#
                + #"|Notificaciones|Attivit\x{00E0}|Team|Chiamate|File|Compiti|Impostazioni|Persone|Notifiche"#
                + #"|Activiteit|Agenda|Oproepen|Bestanden|Opdrachten|Instellingen|Meldingen|Atividade|Conversa"#
                + #"|Equipes|Equipas|Calend\x{00E1}rio|Chamadas|Arquivos|Ficheiros|Tarefas|Configura\x{00E7}\x{00F5}es"#
                + #"|Defini\x{00E7}\x{00F5}es|Pessoas|Notifica\x{00E7}\x{00F5}es)( \| .+ \| |$)"#,
        ],
    )

    internal static let zoom = AppMeetingPattern(
        appName: "Zoom",
        ownerNames: ["zoom.us"],
        meetingPatterns: [
            #"^Zoom Meeting$"#,
            #"^Zoom Webinar$"#,
            #".+\s*-\s*Zoom$"#,
        ],
        idlePatterns: [
            #"^Zoom$"#,
            #"^Zoom Workplace$"#,
            #"^Home$"#,
        ],
    )

    internal static let webex = AppMeetingPattern(
        appName: "Webex",
        ownerNames: ["Webex", "Cisco Webex Meetings"],
        meetingPatterns: [
            #".+\s*-\s*Webex$"#,
            #"^Meeting \|"#,
            #".+'s Personal Room"#,
        ],
        idlePatterns: [
            #"^Webex$"#,
            #"^Cisco Webex Meetings$"#,
        ],
    )

    /// Debug simulator for testing the full pipeline without a real meeting app.
    /// Run: cd tools/meeting-simulator && swift run
    static let simulator = AppMeetingPattern(
        appName: "MeetingSimulator",
        ownerNames: ["meeting-simulator"],
        meetingPatterns: [
            #"Simulator Meeting"#,
        ],
        minWindowWidth: 100,
        minWindowHeight: 100,
    )

    /// Browser-based meetings (Google Meet, Whereby, web Zoom/Teams/Webex) run
    /// inside a Chromium browser, which the native-app patterns above miss
    /// (issue #503). Detection is by the WebRTC power assertion (see
    /// `PowerAssertionDetector`), not window titles — a browser's window title
    /// only reflects the active tab.
    ///
    /// This is a *category*, not an identity: a detected call is carried under
    /// the concrete browser process ("Brave Browser"), synthesised per hit by
    /// `PowerAssertionDetector.meetingIdentity`. The category exists so the
    /// master toggle has a token to append to `watchApps`, and so the
    /// `requiresRecordingConsent` policy has one home. `appName` is therefore a
    /// token no real process can carry, and `ownerNames` is empty: a shared
    /// owner list would let any fork's window title be picked for another
    /// fork's meeting. `meetingPatterns` is empty (no title-based detection).
    static let browserMeetings = AppMeetingPattern(
        appName: "Browser Meetings",
        ownerNames: [],
        meetingPatterns: [],
        requiresRecordingConsent: true,
    )

    // Call apps detected by mic input rather than assertions or window titles
    // (see `MicInputDetector`): their in-call assertions are unnamed or absent
    // and their call-window titles are localized/unstable, so `meetingPatterns`
    // stays empty and titles fall back to the "<App> Call" placeholder.

    internal static let wechat = AppMeetingPattern(
        appName: "WeChat",
        ownerNames: ["WeChat", "微信"],
        meetingPatterns: [],
    )

    internal static let tencentMeeting = AppMeetingPattern(
        appName: "Tencent Meeting",
        ownerNames: ["TencentMeeting", "腾讯会议", "WeMeet", "wemeetapp"],
        meetingPatterns: [],
    )

    internal static let faceTime = AppMeetingPattern(
        appName: "FaceTime",
        ownerNames: ["FaceTime"],
        meetingPatterns: [],
    )

    internal static let whatsApp = AppMeetingPattern(
        appName: "WhatsApp",
        ownerNames: ["WhatsApp"],
        meetingPatterns: [],
    )

    internal static let slack = AppMeetingPattern(
        appName: "Slack",
        ownerNames: ["Slack"],
        meetingPatterns: [],
    )

    static let discordBundleID = "com.hnc.Discord"

    static let discord = AppMeetingPattern(
        appName: "Discord",
        ownerNames: ["Discord"],
        meetingPatterns: [],
    )

    static let all: [AppMeetingPattern] = [
        teams, zoom, webex, simulator, browserMeetings, wechat, tencentMeeting, faceTime, whatsApp, slack, discord,
    ]

    internal static let byName: [String: AppMeetingPattern] = {
        var dict: [String: AppMeetingPattern] = [:]
        for p in all {
            dict[p.appName.lowercased()] = p
        }
        return dict
    }()

    /// Lookup pattern by app name (case-insensitive).
    static func forAppName(_ name: String) -> AppMeetingPattern? {
        byName[name.lowercased()]
    }
}
