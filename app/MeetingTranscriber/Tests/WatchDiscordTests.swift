@testable import Core
@testable import Detection
@testable import MeetingTranscriber
@testable import SpeechProcessing
import ViewInspector
import XCTest

@MainActor
final class WatchDiscordTests: XCTestCase {
    func testDiscordsRowOptsIntoMicDetectionAndTapsTheMainApp() throws {
        let settings = try makeIsolatedSettings()
        let view = MeetingsSettingsView(settings: settings, notificationVisibility: nil)
        XCTAssertFalse(settings.watchDiscord)
        XCTAssertFalse(settings.watchApps.contains("Discord"))

        try view.inspect()
            .find(viewWithAccessibilityIdentifier: A11yID.watchDiscordToggle)
            .find(ViewType.Picker.self)
            .select(value: WatchChoice.automatic)

        XCTAssertTrue(settings.watchDiscord)
        let detector = MicInputDetector(patterns: MicInputDetector.patterns(watching: settings.watchApps), confirmationCount: 1)
        detector.mainAppPIDProvider = { $0 == "com.hnc.Discord" ? 100 : nil }
        detector.windowListProvider = { [] }
        detector.processProvider = {
            [.init(bundleID: "com.hnc.Discord.helper.Renderer", pid: 200, isRunningInput: true)]
        }

        let meeting = try XCTUnwrap(detector.checkOnce())
        XCTAssertEqual(meeting.pattern.appName, "Discord")
        XCTAssertEqual(meeting.windowPID, 100)
        XCTAssertTrue(detector.isMeetingActive(meeting))
    }

    /// Only the stable build is supported. PTB and Canary have bundle IDs of
    /// their own that merely start with the stable one, and must match
    /// neither as the app nor as a helper; the tap's renderer opt-in makes the
    /// same cut (`DualSourceRecorderResolveTapPIDsTests`).
    func testDiscordPatternMatchesItsHelpersButNotOtherBuilds() throws {
        let discord = try XCTUnwrap(MicInputDetector.defaultPatterns.first { $0.appName == "Discord" })
        XCTAssertTrue(discord.matches(bundleID: "com.hnc.Discord"))
        XCTAssertTrue(discord.matches(bundleID: "com.hnc.Discord.helper.Renderer"))
        XCTAssertFalse(discord.matches(bundleID: "com.hnc.DiscordPTB"))
        XCTAssertFalse(discord.matches(bundleID: "com.hnc.DiscordCanary"))
        XCTAssertFalse(discord.matches(bundleID: "com.hnc.DiscordPTB.helper.Renderer"))
    }

    func testWatchDiscordSurvivesReloadingSettings() throws {
        let suite = "WatchDiscordTests.\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suite) }
        let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
        let settings = AppSettings(defaults: defaults)
        settings.watchDiscord = true
        XCTAssertTrue(AppSettings(defaults: defaults).watchDiscord)
    }

    /// `matches` is static and claims every `AppMeetingPattern.all` owner,
    /// whatever the toggles say, so no settings are involved: a WebRTC
    /// assertion held by the main process named `Discord` is claimed and
    /// does not match the browser pattern. An assertion on a Discord helper
    /// is not covered here.
    func testDiscordMainProcessCannotBypassOptInThroughBrowserDetection() throws {
        let browserPattern = try XCTUnwrap(PowerAssertionDetector.defaultPatterns.first(where: \.processNames.isEmpty))

        XCTAssertFalse(PowerAssertionDetector.matches(
            pattern: browserPattern, processName: "Discord",
            assertName: PowerAssertionFixture.webRTC, assertType: "NoIdleSleepAssertion",
        ))
        XCTAssertTrue(PowerAssertionDetector.matches(
            pattern: browserPattern, processName: "Google Chrome",
            assertName: PowerAssertionFixture.webRTC, assertType: "NoIdleSleepAssertion",
        ))
    }
}
