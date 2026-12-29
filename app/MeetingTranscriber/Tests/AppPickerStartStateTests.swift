@testable import MeetingTranscriber
import XCTest

/// The picker's start decision, exercised as a value so the view test can stay a
/// single wiring assertion.
final class AppPickerStartStateTests: XCTestCase {
    func testReadyOnlyWithASelectionAndNoRecording() {
        XCTAssertEqual(
            AppPickerStartState.resolve(hasSelection: true, startWouldBeRefused: false, selectedAppUnavailable: false),
            .ready,
        )
    }

    func testNoSelectionBlocks() {
        XCTAssertEqual(
            AppPickerStartState.resolve(hasSelection: false, startWouldBeRefused: false, selectedAppUnavailable: false),
            .noSelection,
        )
    }

    func testUnavailableSelectionBlocksWithItsOwnState() {
        XCTAssertEqual(
            AppPickerStartState.resolve(hasSelection: false, startWouldBeRefused: false, selectedAppUnavailable: true),
            .selectedAppUnavailable,
        )
    }

    func testPickingAnotherAppClearsTheUnavailableState() {
        XCTAssertEqual(
            AppPickerStartState.resolve(hasSelection: true, startWouldBeRefused: false, selectedAppUnavailable: true),
            .ready,
        )
    }

    /// True for both halves of the controller's predicate: a start still in
    /// flight and a loop already recording. Both are reachable, because the menu
    /// gates opening this window, not its persistence.
    func testARefusedStartBlocks() {
        XCTAssertEqual(
            AppPickerStartState.resolve(hasSelection: true, startWouldBeRefused: true, selectedAppUnavailable: false),
            .manualRecordingActive,
        )
    }

    /// Precedence, not an accident: with both blockers present, telling the user
    /// to pick an app would send them the wrong way, since picking one changes
    /// nothing while a recording owns the loop.
    func testARefusedStartOutranksAMissingOrUnavailableSelection() {
        XCTAssertEqual(
            AppPickerStartState.resolve(hasSelection: false, startWouldBeRefused: true, selectedAppUnavailable: false),
            .manualRecordingActive,
        )
        XCTAssertEqual(
            AppPickerStartState.resolve(hasSelection: false, startWouldBeRefused: true, selectedAppUnavailable: true),
            .manualRecordingActive,
        )
    }

    func testOnlyReadyAllowsStart() {
        XCTAssertTrue(AppPickerStartState.ready.allowsStart)
        XCTAssertFalse(AppPickerStartState.noSelection.allowsStart)
        XCTAssertFalse(AppPickerStartState.selectedAppUnavailable.allowsStart)
        XCTAssertFalse(AppPickerStartState.manualRecordingActive.allowsStart)
    }

    /// A missing selection is visible on screen; a recording running behind the
    /// picker or a selection that vanished right as Start was pressed is not,
    /// so those two cases get words.
    func testExplanationsCoverRefusedAndUnavailableStatesOnly() {
        XCTAssertNil(AppPickerStartState.ready.explanation)
        XCTAssertNil(AppPickerStartState.noSelection.explanation)
        XCTAssertEqual(
            AppPickerStartState.selectedAppUnavailable.explanation,
            "That app is no longer available. Choose another one.",
        )
        XCTAssertNotNil(AppPickerStartState.manualRecordingActive.explanation)
    }
}
