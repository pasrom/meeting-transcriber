@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import XCTest

#if APPSTORE
    /// The App Store build cannot resolve responsibility, so Safari can never
    /// be detected there: the browser toggle must not watch WebKit's GPU
    /// process, and Settings must not promise Safari.
    final class MicInputDetectorSafariAppStoreTests: XCTestCase {
        func testBrowserToggleAddsNoSafariPatterns() {
            let watched = MicInputDetector.patterns(watching: [AppMeetingPattern.browserMeetings.appName])
            XCTAssertFalse(watched.contains { $0.matches(bundleID: "com.apple.WebKit.GPU") })
        }

        func testCaptionDoesNotPromiseSafari() {
            XCTAssertFalse(MeetingsSettingsView.browserMeetingsCaption.contains("Safari"))
        }
    }
#endif
