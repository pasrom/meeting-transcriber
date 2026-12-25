@testable import Core
@testable import MeetingTranscriber
import ViewInspector
import XCTest

@MainActor
final class WatchFaceTimeTests: XCTestCase {
    /// One switch for both: their calls run in the same daemon, so detection
    /// cannot tell them apart, and the label has to say what gets recorded.
    /// The stored key keeps its name, or an existing choice would be lost.
    func testTheSwitchNamesPhoneTooAndKeepsAStoredChoice() throws {
        let suite = "WatchFaceTimeTests.\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suite) }
        let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
        defaults.set(true, forKey: "watchFaceTime")
        let settings = AppSettings(defaults: defaults)

        let toggle = try MeetingsSettingsView(settings: settings, notificationVisibility: nil)
            .inspect()
            .find(ViewType.Toggle.self) { toggle in
                try toggle.labelView().text().string() == "FaceTime and Phone"
            }
        XCTAssertTrue(try toggle.isOn(), "a choice stored before the rename must still show")
        try toggle.tap()

        XCTAssertFalse(settings.watchFaceTime)
        XCTAssertEqual(defaults.object(forKey: "watchFaceTime") as? Bool, false)
    }
}
