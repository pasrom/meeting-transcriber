@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import XCTest

final class MeetingTitleMatcherTests: XCTestCase {
    private let teams = MeetingTitleMatcher(pattern: .teams)

    func test_isIdleTitle_matchesTeamsIdleTabs() {
        XCTAssertTrue(teams.isIdleTitle("Calendar | Contoso | user@contoso.com | Microsoft Teams"))
        XCTAssertTrue(teams.isIdleTitle("Microsoft Teams"))
        XCTAssertTrue(teams.isIdleTitle("Chat | Contoso"))
        XCTAssertFalse(teams.isIdleTitle("Sprint Review | Microsoft Teams"))
        XCTAssertFalse(teams.isIdleTitle("Jane Doe | Microsoft Teams"))
    }

    /// The tab words the idle list knows, as Teams shows them without the
    /// " | " segments, in every language of the list.
    private static let bareTabNames = [
        "Chat", "Activity", "Calendar", "Teams", "Files", "Assignments", "Settings", "Calls", "People", "Notifications",
        "Aktivit\u{E4}t", "Kalender", "Anrufe", "Calendrier", "\u{C9}quipes", "Param\u{E8}tres", "Llamadas",
        "Configuraci\u{F3}n", "Impostazioni", "Attivit\u{E0}", "Agenda", "Instellingen", "Calend\u{E1}rio",
        "Defini\u{E7}\u{F5}es", "Notifica\u{E7}\u{F5}es",
    ]

    private func teamsWindows(_ titles: [String]) -> [[String: Any]] {
        titles.map { ["kCGWindowOwnerName": "Microsoft Teams", "kCGWindowName": $0] }
    }

    func test_selectWindowTitle_ignoresABareTeamsTabName() {
        for name in Self.bareTabNames {
            XCTAssertNil(teams.selectWindowTitle(from: teamsWindows([name])), name)
        }
    }

    /// The windows of a running Teams 26334 without a call, in list order, the
    /// names replaced: a hidden 1x1 window comes before the main one.
    func test_selectWindowTitle_ignoresTheHiddenTeamsWindow() {
        let windows = teamsWindows(["Microsoft Teams", "Teams NRC", "Chat | Speaker A | Contoso | user@contoso.com"])
        XCTAssertNil(teams.selectWindowTitle(from: windows))
    }

    /// Only the whole title is a tab: a subject that starts with a tab word
    /// still names the recording, with the Teams suffix and without it.
    func test_selectWindowTitle_keepsASubjectThatStartsWithATabWord() {
        for subject in ["Calendar review", "Teams NRC sync", "Chat with Speaker A", "Kalender Planung", "Agenda Q3", "Team"] {
            let title = "\(subject) | Microsoft Teams"
            XCTAssertEqual(
                teams.selectWindowTitle(from: teamsWindows(["Teams NRC", title])), MeetingTitle(text: title, origin: .meeting),
            )
        }
        XCTAssertEqual(
            teams.selectWindowTitle(from: teamsWindows(["Teams NRC", "Calendar review"])),
            MeetingTitle(text: "Calendar review", origin: .placeholder),
        )
    }

    func test_isMeetingTitle_matchesRealMeetingWindows() {
        XCTAssertTrue(teams.isMeetingTitle("Sprint Review | Microsoft Teams"))
        // The Calendar-tab title ALSO matches the meeting regex — this is exactly
        // why idle titles must be excluded *before* meeting classification.
        XCTAssertTrue(teams.isMeetingTitle("Calendar | Contoso | Microsoft Teams"))
        XCTAssertTrue(MeetingTitleMatcher(pattern: .zoom).isMeetingTitle("Zoom Meeting"))
        XCTAssertFalse(teams.isMeetingTitle("Home"))
        XCTAssertFalse(teams.isMeetingTitle(""))
    }

    func test_invalidRegexIsDroppedNotCrashed() {
        let bad = AppMeetingPattern(
            appName: "X", ownerNames: ["X"],
            meetingPatterns: ["[unterminated"], idlePatterns: ["(also bad"],
        )
        let matcher = MeetingTitleMatcher(pattern: bad)
        XCTAssertFalse(matcher.isMeetingTitle("anything"))
        XCTAssertFalse(matcher.isIdleTitle("anything"))
    }
}
