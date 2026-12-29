@testable import AudioTapLib
import XCTest

/// The pane name is version-dependent (macOS 15 renamed "Screen Recording" to
/// "Screen & System Audio Recording") and shared by the tap-error hint, the
/// permission UI, and the channel-health notification, so it is worth pinning.
final class SystemSettingsPathsTests: XCTestCase {
    func testScreenRecordingPathUsesSequoiaPaneName() {
        XCTAssertEqual(
            SystemSettingsPaths.screenRecordingPath(sequoiaOrLater: true),
            "System Settings → Privacy & Security → Screen & System Audio Recording",
        )
    }

    func testScreenRecordingPathUsesLegacyPaneNameBeforeSequoia() {
        XCTAssertEqual(
            SystemSettingsPaths.screenRecordingPath(sequoiaOrLater: false),
            "System Settings → Privacy & Security → Screen Recording",
        )
    }

    func testScreenRecordingResolvesToAKnownPane() {
        // The OS-resolved value must match one of the two version branches.
        let resolved = SystemSettingsPaths.screenRecording
        XCTAssertTrue(
            resolved == SystemSettingsPaths.screenRecordingPath(sequoiaOrLater: true)
                || resolved == SystemSettingsPaths.screenRecordingPath(sequoiaOrLater: false),
        )
    }

    /// The page is titled "Device Control and Data Access" on macOS 27. A page
    /// called Accessibility is still there and is about something else.
    func testAccessibilityPathUsesTheNameOfMacOS27() {
        XCTAssertEqual(
            SystemSettingsPaths.accessibilityPath(macOS27OrLater: true),
            "System Settings → Privacy & Security → Device Control and Data Access",
        )
    }

    func testAccessibilityPathUsesTheOldNameBeforeMacOS27() {
        XCTAssertEqual(
            SystemSettingsPaths.accessibilityPath(macOS27OrLater: false),
            "System Settings → Privacy & Security → Accessibility",
        )
    }

    func testAccessibilityFollowsTheRunningMacOS() {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        XCTAssertEqual(SystemSettingsPaths.accessibility, SystemSettingsPaths.accessibilityPath(macOS27OrLater: major >= 27))
    }

    func testSoundOutputNamesThePaneThatChangesTheOutputDevice() {
        // Not version-dependent the way the recording pane is: Ventura through
        // macOS 26 all keep Output inside the Sound pane, and the app's floor is
        // macOS 14.2.
        XCTAssertEqual(SystemSettingsPaths.soundOutput, "System Settings → Sound → Output")
    }
}
