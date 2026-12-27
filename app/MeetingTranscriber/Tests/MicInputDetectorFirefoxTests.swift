@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import XCTest

/// Firefox browser meetings, in both build variants: unlike Safari's, the
/// pattern needs no private symbol. That Firefox's main process holds the
/// microphone was measured in a call (docs/architecture/detection.md); these
/// tests pin what the app does with that process.
final class MicInputDetectorFirefoxTests: XCTestCase {
    private let firefoxBundle = "org.mozilla.firefox"
    private let firefoxPID: pid_t = 5150

    private func holdingTheMic(_ bundleID: String) -> [MicInputDetector.AudioProcessSnapshot] {
        [MicInputDetector.AudioProcessSnapshot(bundleID: bundleID, pid: firefoxPID, isRunningInput: true)]
    }

    private func makeDetector(
        watching apps: [String] = [AppMeetingPattern.browserMeetings.appName],
        customBundleIDs: [String] = [],
        holding bundleID: String = "org.mozilla.firefox",
    ) -> MicInputDetector {
        let detector = MicInputDetector(
            patterns: MicInputDetector.patterns(watching: apps, customBundleIDs: customBundleIDs),
            confirmationCount: 1,
        )
        detector.windowListProvider = { [] }
        detector.processProvider = { [self] in holdingTheMic(bundleID) }
        return detector
    }

    /// The names are those of the apps, which are also what their windows carry
    /// as owner. The ESR and the beta share the release's bundle ID.
    func testEachFirefoxHoldingTheMicIsAMeetingThatAsksFirst() throws {
        let editions = [
            "org.mozilla.firefox": "Firefox",
            "org.mozilla.firefoxdeveloperedition": "Firefox Developer Edition",
            "org.mozilla.nightly": "Firefox Nightly",
        ]
        for (bundleID, name) in editions {
            let meeting = try XCTUnwrap(makeDetector(holding: bundleID).checkOnce(), bundleID)
            XCTAssertEqual(meeting.pattern.appName, name)
            XCTAssertEqual(meeting.pattern.ownerNames, [name])
            XCTAssertEqual(meeting.windowTitle, "\(name) Call")
            XCTAssertEqual(meeting.windowPID, firefoxPID, "the recorder starts from Firefox's main process")
            XCTAssertTrue(meeting.pattern.requiresRecordingConsent, "\(name) must never record without a yes")
        }
    }

    /// `org.mozilla.firefox.helper` is made up: it is the one shape that
    /// `matchesHelpers` would let through, so it pins the exact match.
    func testOtherMozillaProcessesAreNotAMeeting() {
        for bundleID in [
            "org.mozilla.plugincontainer", "org.mozilla.firefox-gpu-helper", "org.mozilla.thunderbird",
            "org.mozilla.firefox.helper",
        ] {
            XCTAssertNil(makeDetector(holding: bundleID).checkOnce(), bundleID)
        }
    }

    func testFirefoxIsLeftAloneWithBrowserMeetingsOff() {
        XCTAssertNil(makeDetector(watching: ["WhatsApp"]).checkOnce())
    }

    func testFirefoxWindowSuppliesTheTitle() {
        let detector = makeDetector()
        detector.windowListProvider = {
            [
                ["kCGWindowOwnerName": "Firefox Nightly", "kCGWindowName": "Other tab"],
                ["kCGWindowOwnerName": "Firefox", "kCGWindowName": "Meet – abc-defg-hij"],
            ]
        }
        XCTAssertEqual(detector.checkOnce()?.windowTitle, "Meet – abc-defg-hij")
    }

    func testMeetingEndsWhenFirefoxStopsCapturing() throws {
        let detector = makeDetector()
        let meeting = try XCTUnwrap(detector.checkOnce())
        XCTAssertTrue(detector.isMeetingActive(meeting))
        detector.processProvider = { [] }
        XCTAssertFalse(detector.isMeetingActive(meeting))
    }

    // MARK: - An added app

    /// Settings refuses a browser under Apps to Watch, so such an entry was
    /// written by hand. An added app records without asking; the browser switch
    /// promises to ask, and the promise wins.
    func testBrowserMeetingsAskEvenWithFirefoxAddedAsAnApp() throws {
        let detector = makeDetector(customBundleIDs: [firefoxBundle])
        XCTAssertTrue(try XCTUnwrap(detector.checkOnce()).pattern.requiresRecordingConsent)
    }

    func testFirefoxAddedAsAnAppStillCountsWithBrowserMeetingsOff() throws {
        let detector = makeDetector(watching: [], customBundleIDs: [firefoxBundle])
        XCTAssertFalse(try XCTUnwrap(detector.checkOnce()).pattern.requiresRecordingConsent)
    }

    // MARK: - One meeting, one name

    /// The assertion channel names a process after its executable, "firefox" for
    /// every edition. Were it to take one, the same call would be asked about
    /// under two names, and "Never for this app" would end only one of them.
    func testTheAssertionChannelLeavesFirefoxToTheMicChannel() throws {
        XCTAssertFalse(try PowerAssertionDetector.matches(
            pattern: PowerAssertionFixture.browserPattern(),
            processName: "firefox",
            assertName: PowerAssertionFixture.webRTC,
            assertType: "NoIdleSleepAssertion",
        ))
    }

    // MARK: - Settings

    func testSettingsNamesFirefox() {
        XCTAssertTrue(MeetingsSettingsView.browserMeetingsCaption.contains("Firefox"))
        XCTAssertTrue(SettingID.watchBrowserMeetings.searchWords.contains("Firefox"))
    }
}
