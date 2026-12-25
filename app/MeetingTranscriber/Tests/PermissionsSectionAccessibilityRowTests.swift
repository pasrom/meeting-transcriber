@testable import Core
@testable import MeetingTranscriber
import ViewInspector
import XCTest

/// The Accessibility row in Settings → General follows the build's capability
/// (`PermissionHealthCheck.accessibilityApplies`). The test sets the value
/// both ways instead of relying on the build flag, so both answers are
/// covered in either variant of the suite. Split out of `SettingsViewTests`, which sits at the
/// 600-line cap.
@MainActor
final class PermissionsSectionAccessibilityRowTests: XCTestCase {
    func testAccessibilityRowFollowsTheBuildCapability() throws {
        let shown = try PermissionsSection(status: .constant(PermissionsStatus()), showsAccessibility: true).inspect()
        XCTAssertNoThrow(try shown.find(viewWithAccessibilityIdentifier: A11yID.accessibilityPermissionRow))

        let hidden = try PermissionsSection(status: .constant(PermissionsStatus()), showsAccessibility: false).inspect()
        XCTAssertThrowsError(try hidden.find(viewWithAccessibilityIdentifier: A11yID.accessibilityPermissionRow))
    }
}
