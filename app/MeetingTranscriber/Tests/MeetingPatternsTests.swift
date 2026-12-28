@testable import Core
@testable import MeetingTranscriber
import XCTest

final class AppMeetingPatternTests: XCTestCase {
    // MARK: - forAppName Lookup

    func testForAppNameReturnsTeams() {
        let pattern = AppMeetingPattern.forAppName("Microsoft Teams")
        XCTAssertEqual(pattern?.appName, "Microsoft Teams")
    }

    func testForAppNameCaseInsensitive() {
        let pattern = AppMeetingPattern.forAppName("microsoft teams")
        XCTAssertEqual(pattern?.appName, "Microsoft Teams")
    }

    func testForAppNameReturnsNilForUnknown() {
        XCTAssertNil(AppMeetingPattern.forAppName("Unknown App"))
    }

    // MARK: - All Patterns

    /// By name, so a failure says which app came or went.
    func testAllPatternsAreTheKnownApps() {
        XCTAssertEqual(AppMeetingPattern.all.map(\.appName).sorted(), [
            "Browser Meetings", "Discord", "FaceTime", "MeetingSimulator", "Microsoft Teams", "Slack",
            "Tencent Meeting", "WeChat", "Webex", "WhatsApp", "Zoom",
        ])
    }

    // MARK: - Browser meetings category (issue #503)

    func testBrowserCategoryIsNotReachableByABrowserName() {
        // This used to assert that "Google Chrome" resolved to the browser
        // pattern. It deliberately no longer does: the category is keyed by a
        // token no process carries, so a real Chrome hit cannot resolve back to
        // a family-wide pattern and pick up another fork's owner names.
        XCTAssertNil(AppMeetingPattern.forAppName("Google Chrome"))
        XCTAssertEqual(
            AppMeetingPattern.forAppName("Browser Meetings")?.appName,
            AppMeetingPattern.browserMeetings.appName,
        )
    }

    func testBrowserCategoryRequiresRecordingConsent() {
        XCTAssertTrue(AppMeetingPattern.browserMeetings.requiresRecordingConsent)
    }

    func testNativePatternsDoNotRequireRecordingConsent() {
        // Native desktop meeting apps keep their auto-start behaviour; only
        // browser meetings gate behind a prompt.
        XCTAssertFalse(AppMeetingPattern.teams.requiresRecordingConsent)
        XCTAssertFalse(AppMeetingPattern.zoom.requiresRecordingConsent)
        XCTAssertFalse(AppMeetingPattern.webex.requiresRecordingConsent)
        XCTAssertFalse(AppMeetingPattern.simulator.requiresRecordingConsent)
    }

    // MARK: - Simulator Pattern

    func testSimulatorPattern() {
        let sim = AppMeetingPattern.simulator
        XCTAssertEqual(sim.appName, "MeetingSimulator")
        XCTAssertEqual(sim.minWindowWidth, 100)
        XCTAssertEqual(sim.minWindowHeight, 100)
    }

    // MARK: - Teams Pattern

    func testTeamsHasMeetingPatterns() {
        XCTAssertFalse(AppMeetingPattern.teams.meetingPatterns.isEmpty)
    }

    func testTeamsHasIdlePatterns() {
        XCTAssertFalse(AppMeetingPattern.teams.idlePatterns.isEmpty)
    }

    func testDefaultMinWindowDimensions() {
        XCTAssertEqual(AppMeetingPattern.teams.minWindowWidth, 200)
        XCTAssertEqual(AppMeetingPattern.teams.minWindowHeight, 200)
    }

    // MARK: - Zoom Pattern

    func testZoomOwnerNames() {
        XCTAssertTrue(AppMeetingPattern.zoom.ownerNames.contains("zoom.us"))
    }

    // MARK: - Webex Pattern

    func testWebexOwnerNames() {
        XCTAssertTrue(AppMeetingPattern.webex.ownerNames.contains("Webex"))
    }
}
