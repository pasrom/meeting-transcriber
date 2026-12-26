@testable import Core
@testable import MeetingTranscriber
import ViewInspector
import XCTest

@MainActor
final class WatchFaceTimeTests: XCTestCase {
    /// One row for both: their calls run in the same daemon, so detection
    /// cannot tell them apart, and the label has to say what gets recorded.
    /// The stored key keeps its name, or an existing choice would be lost.
    func testTheRowNamesPhoneTooAndKeepsAStoredChoice() throws {
        let suite = "WatchFaceTimeTests.\(UUID().uuidString)"
        addTeardownBlock { DefaultsSuite.remove(suite) }
        let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
        defaults.set(true, forKey: "watchFaceTime")
        let settings = AppSettings(defaults: defaults)

        let picker = try MeetingsSettingsView(settings: settings, notificationVisibility: nil)
            .inspect()
            .find(ViewType.Picker.self) { picker in
                try picker.labelView().text().string() == "FaceTime and Phone"
            }
        XCTAssertEqual(
            try picker.selectedValue(WatchChoice.self), .automatic,
            "a choice stored before the rename, and as a switch, must still show",
        )
        try picker.select(value: WatchChoice.off)

        XCTAssertFalse(settings.watchFaceTime)
        XCTAssertEqual(defaults.object(forKey: "watchFaceTime") as? Bool, false)
    }
}
