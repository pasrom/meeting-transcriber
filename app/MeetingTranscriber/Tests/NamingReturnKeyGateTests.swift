@testable import Pipeline
import XCTest

/// Which plain Return confirms the naming dialog.
final class NamingReturnKeyGateTests: XCTestCase {
    func testWithoutAClickReturnNeverConfirms() {
        var gate = NamingReturnKeyGate()
        XCTAssertFalse(gate.showsHint)
        for press in 1 ... 3 {
            XCTAssertFalse(gate.returnPressed(locked: false), "press \(press)")
            XCTAssertTrue(gate.showsHint)
        }
    }

    func testAClickLetsReturnConfirmAndTakesTheHintAway() {
        var gate = NamingReturnKeyGate()
        _ = gate.returnPressed(locked: false)
        gate.clicked()
        XCTAssertFalse(gate.showsHint)
        XCTAssertTrue(gate.returnPressed(locked: false))
        XCTAssertFalse(gate.showsHint)
    }

    /// Nothing confirms while the buttons are locked, and the user is told how to.
    func testNothingConfirmsDuringTheLock() {
        var gate = NamingReturnKeyGate()
        gate.clicked()
        XCTAssertFalse(gate.returnPressed(locked: true))
        XCTAssertTrue(gate.showsHint)
        XCTAssertTrue(gate.returnPressed(locked: false), "the lock took the click back")
    }

    func testLosingTheFocusForgetsTheClickAndTheHint() {
        var gate = NamingReturnKeyGate()
        gate.clicked()
        _ = gate.returnPressed(locked: true)
        gate.focusLost()
        XCTAssertFalse(gate.showsHint)
        XCTAssertFalse(gate.returnPressed(locked: false))
    }

    /// A click does not stand in for the name there.
    func testAWindowTheUserOpenedNeedsANameAndNoClick() {
        var gate = NamingReturnKeyGate()
        gate.clicked()
        XCTAssertFalse(gate.returnPressedInOwnWindow(hasName: false))
        XCTAssertTrue(gate.showsHint)
        gate.focusLost()
        XCTAssertTrue(gate.returnPressedInOwnWindow(hasName: true))
    }

    /// Names were put into several fields, some of them perhaps out of sight.
    func testFilledNamesNeedAClickOrAKeyBeforeReturnConfirms() {
        let inputs: [(String, (inout NamingReturnKeyGate) -> Void)] = [("click", { $0.clicked() }), ("key", { $0.typed() })]
        for (name, input) in inputs {
            var gate = NamingReturnKeyGate()
            gate.clicked()
            gate.filled()
            for press in 1 ... 2 {
                XCTAssertFalse(gate.returnPressed(locked: false), "\(name), press \(press)")
                XCTAssertFalse(gate.returnPressedInOwnWindow(hasName: true), "\(name), press \(press)")
                XCTAssertTrue(gate.showsHint)
            }
            input(&gate)
            XCTAssertTrue(gate.returnPressed(locked: false), name)
            XCTAssertTrue(gate.returnPressedInOwnWindow(hasName: true), name)
        }
    }

    func testAKeyIsNoClick() {
        var gate = NamingReturnKeyGate()
        gate.typed()
        XCTAssertFalse(gate.returnPressed(locked: false))
    }

    func testFilledNamesAreNotSeenByComingBack() {
        var gate = NamingReturnKeyGate()
        gate.filled()
        gate.focusLost()
        XCTAssertFalse(gate.returnPressedInOwnWindow(hasName: true))
    }
}
