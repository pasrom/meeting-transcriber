import AudioTapLib
@testable import MeetingTranscriber
import SwiftUI
import ViewInspector
import XCTest

@MainActor
final class MicPriorityControlsTests: XCTestCase {
    func testReorderAndRemoveDisconnectedMicrophone() throws {
        var priority = ["usb", "disconnected"]
        let view = MicPriorityControls(
            priority: Binding(get: { priority }, set: { priority = $0 }),
            devices: [RankedMicDevice(uid: "usb", name: "USB microphone")],
        ) {}
        try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.micPriorityDown(0))
            .find(ViewType.Button.self).tap()
        XCTAssertEqual(priority, ["disconnected", "usb"])

        // Rebuild the value-type view with the updated binding, as SwiftUI does.
        let updated = MicPriorityControls(
            priority: Binding(get: { priority }, set: { priority = $0 }),
            devices: [RankedMicDevice(uid: "usb", name: "USB microphone")],
        ) {}
        try updated.inspect().find(viewWithAccessibilityIdentifier: A11yID.micPriorityRemove(0))
            .find(ViewType.Button.self).tap()
        XCTAssertEqual(priority, ["usb"])
    }

    func testOldRowActionDoesNotRemoveAnotherMicrophone() throws {
        var priority = ["usb", "built-in"]
        let view = MicPriorityControls(
            priority: Binding(get: { priority }, set: { priority = $0 }),
            devices: [],
        ) {}
        let oldRemove = try view.inspect().find(viewWithAccessibilityIdentifier: A11yID.micPriorityRemove(0))
            .find(ViewType.Button.self)
        priority.removeFirst()
        try oldRemove.tap()
        XCTAssertEqual(priority, ["built-in"])
    }
}
